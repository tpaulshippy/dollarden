import CryptoKit
import Foundation
import Security
import XCTest

@testable import DollarDen

/// Plan 02 (pending + trash): migration, lifecycle, filtered views, totals
/// invariance, tombstones, and clear/delete/restore convergence.
final class PendingTrashTests: XCTestCase {
  // MARK: - Harness

  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func keychainAvailable() -> Bool {
    let probeID = "probe-\(UUID().uuidString)"
    do {
      try E2EKeyManager.generateFileKey(fileID: probeID)
      E2EKeyManager.deleteFileKey(fileID: probeID)
      return true
    } catch {
      E2EKeyManager.deleteFileKey(fileID: probeID)
      return false
    }
  }

  private func requiresKeychain() throws {
    guard keychainAvailable() else {
      throw XCTSkip("Keychain unavailable on this runner — skipping live-Keychain test.")
    }
  }

  private func randomBytes(_ count: Int) throws -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw E2EKeyManager.KeyError.generationFailed
    }
    return Data(bytes)
  }

  private func makeHousehold() throws -> (id: String, code: Data, hash: String, kid: String, saved: String?) {
    let saved = UserDefaults.standard.string(forKey: HouseholdIdentity.householdIDKey)
    let householdId = UUID().uuidString
    let code = try randomBytes(32)
    try E2EKeyManager.storeRawKey(code, fileID: HouseholdIdentity.accountName(for: householdId))
    try E2EKeyManager.storeRawKey(code, fileID: householdId)
    UserDefaults.standard.set(householdId, forKey: HouseholdIdentity.householdIDKey)
    let hash = HouseholdIdentity.householdHash(syncCode: code, householdId: householdId)
    let kid = HouseholdIdentity.kid(for: code)
    return (householdId, code, hash, kid, saved)
  }

  private func cleanupHousehold(id: String, hash: String, saved: String?, dir: URL?) {
    E2EKeyManager.deleteFileKey(fileID: id)
    E2EKeyManager.deleteFileKey(fileID: HouseholdIdentity.accountName(for: id))
    UserDefaults.standard.removeObject(forKey: SyncEngine.v2SinceKey(for: hash))
    UserDefaults.standard.removeObject(forKey: SyncEngine.v2SeqKey(for: hash))
    UserDefaults.standard.removeObject(forKey: SyncEngine.v2AppliedKey(for: hash))
    if let saved {
      UserDefaults.standard.set(saved, forKey: HouseholdIdentity.householdIDKey)
    } else {
      UserDefaults.standard.removeObject(forKey: HouseholdIdentity.householdIDKey)
    }
    if let dir { try? FileManager.default.removeItem(at: dir) }
  }

  private func stashDevice() -> (String?, Data?) {
    (UserDefaults.standard.string(forKey: DeviceAuth.deviceIDKey), DeviceAuth.loadPrivateSeed())
  }

  private func restoreDevice(id: String?, seed: Data?) {
    if let id {
      UserDefaults.standard.set(id, forKey: DeviceAuth.deviceIDKey)
    } else {
      UserDefaults.standard.removeObject(forKey: DeviceAuth.deviceIDKey)
    }
    if let seed {
      try? DeviceAuth.storePrivateSeed(seed)
    } else {
      DeviceAuth.deletePrivateSeed()
    }
  }

  private struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }

  private func seedStore(
    month: BudgetMonth? = nil, txs: [BudgetTransaction] = [], dir: URL
  ) async throws -> (BudgetStore, OutboxStore) {
    let m = month ?? BudgetMonth(monthKey: "2026-12")
    try JSONEncoder().encode(Snap(month: m, transactions: txs)).write(
      to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    return (await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox), outbox)
  }

  // MARK: - Migration + defaults

  func testOldSnapshotLoadsCleared() throws {
    // Pre-02 JSON: no cleared/deletedAt/updatedAt keys at all.
    let oldJSON = """
      {"id":"\(UUID().uuidString)","date":789000000,"payee":"Old","amountCents":500,"note":"n","checkNumber":"12"}
      """.data(using: .utf8)!
    let tx = try JSONDecoder().decode(BudgetTransaction.self, from: oldJSON)
    XCTAssertTrue(tx.cleared, "pre-02 rows were never pending-tracked: no history rewrite")
    XCTAssertNil(tx.deletedAt)
    XCTAssertEqual(tx.checkNumber, "12")
  }

  func testNewTransactionsArrivePending() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    await store.addTransaction(BudgetTransaction(payee: "New", amountCents: 100))
    let tx = await store.transactions.first!
    XCTAssertFalse(tx.cleared, "manual transactions arrive uncleared (pending)")
    XCTAssertTrue(tx.isPending)
    XCTAssertTrue(tx.isAlive)
  }

  func testLegacyShapeIgnoresPlan02Keys() throws {
    struct LegacyTransaction: Codable, Equatable {
      var id: UUID
      var date: Date
      var payee: String
      var categoryID: UUID?
      var amountCents: Int
      var note: String
      var checkNumber: String?
    }
    let tx = BudgetTransaction(
      payee: "P", amountCents: 250, note: "n", checkNumber: "7",
      cleared: false, deletedAt: Date(timeIntervalSince1970: 1_700_000_000))
    let data = try JSONEncoder().encode(tx)
    let legacy = try JSONDecoder().decode(LegacyTransaction.self, from: data)
    XCTAssertEqual(legacy.payee, "P")
    XCTAssertEqual(legacy.checkNumber, "7")
    // Unknown keys ignored → totals readable upstream without changes.
    XCTAssertEqual(legacy.amountCents, 250)
  }

  // MARK: - Lifecycle

  func testClearTrashRestoreFlows() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir)
    await store.addTransaction(BudgetTransaction(payee: "A", amountCents: 1_000))
    await store.addTransaction(BudgetTransaction(payee: "B", amountCents: 2_000))
    let ids = await store.transactions.map(\.id)
    let base = outbox.pending.count
    // Two adds: each enqueues a month-scoped transaction write plus
    // household-scoped payee + alias sidecars (plan 03).
    XCTAssertEqual(base, 6)

    await store.setCleared(id: ids[0], cleared: true)
    let cleared0 = await store.transactions.first { $0.id == ids[0] }?.cleared
    XCTAssertEqual(cleared0, true)
    // No-op when already in that state (nothing enqueued).
    await store.setCleared(id: ids[0], cleared: true)
    await store.setCleared(id: UUID(), cleared: true)
    XCTAssertEqual(outbox.pending.count, base + 1)

    // Trash hides from alive/pending views, shows in trash.
    await store.trashTransaction(id: ids[1])
    let alive = await store.aliveTransactions.map(\.id)
    XCTAssertEqual(alive, [ids[0]])
    let trashed = await store.trashedTransactions.map(\.id)
    XCTAssertEqual(trashed, [ids[1]])
    let pending = await store.pendingTransactions.map(\.id)
    XCTAssertTrue(pending.isEmpty, "A is cleared, B is trashed → no pending")
    // Double-trash is a no-op.
    await store.trashTransaction(id: ids[1])
    await store.trashTransaction(id: UUID())

    // Restore returns the row; alive rows and unknown ids are no-ops.
    await store.restoreTransaction(id: ids[1])
    let alive2 = await store.aliveTransactions.map(\.id).sorted(by: { $0.uuidString < $1.uuidString })
    XCTAssertEqual(alive2, ids.sorted(by: { $0.uuidString < $1.uuidString }))
    await store.restoreTransaction(id: ids[0])
    await store.restoreTransaction(id: UUID())

    // Totals: cleared 1000, pending 2000 (alive only).
    let ct = await store.clearedTotal
    let ut = await store.unclearedTotal
    XCTAssertEqual(ct, 1_000)
    XCTAssertEqual(ut, 2_000)
  }

  func testEmptyTrashTombstonesAndKeepsSpent() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "G", categories: [BudgetCategory(id: foodID, name: "Food", planned: 10_000)])])
    let (store, outbox) = try await seedStore(month: month, dir: dir)
    await store.addTransaction(BudgetTransaction(payee: "A", categoryID: foodID, amountCents: 1_000))
    let id = await store.transactions.first!.id
    await store.trashTransaction(id: id)

    let spentBefore = await store.month.groups.flatMap(\.categories).first?.spent
    XCTAssertEqual(spentBefore, 1_000)
    let pendingBefore = outbox.pending.count

    await store.emptyTrash()
    let remaining = await store.transactions.count
    XCTAssertEqual(remaining, 0)
    let spentAfter = await store.month.groups.flatMap(\.categories).first?.spent
    XCTAssertEqual(spentAfter, 1_000, "spent is historical: emptying trash never refunds")
    // One tombstone write enqueued; empty trash again is a no-op.
    XCTAssertEqual(outbox.pending.count, pendingBefore + 1)
    if case .deleteTransaction(let tombID, _) = outbox.pending.last {
      XCTAssertEqual(tombID, id)
    } else {
      XCTFail("expected deleteTransaction tombstone, got \(String(describing: outbox.pending.last))")
    }
    let pendingStill = outbox.pending.count
    await store.emptyTrash()
    XCTAssertEqual(outbox.pending.count, pendingStill)

    // Reload: tombstone persists, row stays gone.
    let outbox2 = OutboxStore(directory: dir)
    let store2 = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox2)
    let txs2 = await store2.transactions
    XCTAssertTrue(txs2.isEmpty)
  }

  // MARK: - Totals invariant (fuzz flags)

  func testFlagsNeverMoveTotals() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 50_000,
      groups: [CategoryGroup(
        name: "G",
        categories: [
          BudgetCategory(id: foodID, name: "Food", planned: 20_000),
          BudgetCategory(name: "Fun", planned: 10_000),
        ])])
    let (store, _) = try await seedStore(month: month, dir: dir)
    await store.addTransaction(BudgetTransaction(payee: "A", categoryID: foodID, amountCents: 3_000))
    await store.addTransaction(BudgetTransaction(payee: "B", categoryID: nil, amountCents: 700))
    await store.addTransaction(BudgetTransaction(payee: "C", categoryID: foodID, amountCents: 500))

    func totals() async -> (spent: Int, left: Int) {
      let m = await store.month
      let txs = await store.transactions
      let ledger = await store.expungedUnassignedCents
      return (
        EnvelopeMath.totalSpentIncludingUnassigned(m, transactions: txs) + ledger,
        EnvelopeMath.leftToAssign(m))
    }
    func checkTotals(_ label: String, spent: Int, left: Int) async {
      let t = await totals()
      XCTAssertEqual(t.spent, spent, label)
      XCTAssertEqual(t.left, left, label)
    }
    let baseline = await totals()
    XCTAssertEqual(baseline.spent, 4_200)

    // Fuzz cleared/deletedAt across the month: totals must not move.
    let ids = await store.transactions.map(\.id)
    await store.setCleared(id: ids[0], cleared: true)
    await checkTotals("clear", spent: baseline.spent, left: baseline.left)
    await store.trashTransaction(id: ids[1])
    await checkTotals("trash", spent: baseline.spent, left: baseline.left)
    await store.setCleared(id: ids[2], cleared: true)
    await store.trashTransaction(id: ids[2])
    await checkTotals("clear+trash", spent: baseline.spent, left: baseline.left)
    await store.restoreTransaction(id: ids[1])
    await checkTotals("restore", spent: baseline.spent, left: baseline.left)
    await store.emptyTrash()
    await checkTotals("emptyTrash", spent: baseline.spent, left: baseline.left)
  }

  // MARK: - Review regressions (cubic PR #8)

  func testStaleDeleteDoesNotClobberNewerRow() async throws {
    // An incoming delete older than the stored live row is ignored WITHOUT
    // recording a tombstone — a delayed delete must never erase a newer
    // edit or restore.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let newer = BudgetTransaction(
      payee: "New", amountCents: 100,
      updatedAt: Date(timeIntervalSince1970: 1_700_000_100))
    await store.applyRemoteChange(monthKey: "2026-12", change: .transaction(newer))
    await store.applyRemoteChange(
      monthKey: "2026-12",
      change: .deleteTransaction(id: newer.id, at: Date(timeIntervalSince1970: 1_700_000_000)))
    let txs = await store.transactions
    XCTAssertEqual(txs.count, 1)
    XCTAssertEqual(txs.first?.payee, "New")
    let tombs = await store.tombstones
    XCTAssertTrue(tombs.isEmpty, "stale delete records nothing")
  }

  func testOrdinarySavePreservesTombstones() async throws {
    // Regression: ordinary local saves used a partial snapshot encode that
    // discarded tombstones, letting old transactions resurrect after
    // restart. Save (set income) after emptying trash, reload, and prove a
    // stale live version is still suppressed.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir)
    let tx = BudgetTransaction(
      payee: "Gone", amountCents: 50,
      updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    await store.addTransaction(tx)
    await store.trashTransaction(id: tx.id)
    await store.emptyTrash()
    await store.setPlannedIncome(123)

    let store2 = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    let tombs = await store2.tombstones
    XCTAssertEqual(tombs.count, 1)
    var stale = tx
    stale.updatedAt = Date(timeIntervalSince1970: 1_700_000_050)
    await store2.applyRemoteChange(monthKey: "2026-12", change: .transaction(stale))
    let txs = await store2.transactions
    XCTAssertTrue(txs.isEmpty, "tombstone survived the save/reload round-trip")
  }

  func testEmptyTrashPreservesUnassignedSpend() async throws {
    // Expunging an uncategorized row must not refund the Budget summary:
    // its only source was the row, so the amount moves to the ledger.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "G", categories: [BudgetCategory(id: foodID, name: "Food", planned: 10_000)])])
    let (store, _) = try await seedStore(month: month, dir: dir)
    await store.addTransaction(BudgetTransaction(payee: "Cash", categoryID: nil, amountCents: 700))
    await store.addTransaction(
      BudgetTransaction(payee: "Food", categoryID: foodID, amountCents: 1_000))
    func summary() async -> Int {
      let m = await store.month
      let txs = await store.transactions
      let ledger = await store.expungedUnassignedCents
      return EnvelopeMath.totalSpentIncludingUnassigned(m, transactions: txs) + ledger
    }
    let before = await summary()
    XCTAssertEqual(before, 1_700)

    let cashID = await store.transactions.first { $0.payee == "Cash" }!.id
    await store.trashTransaction(id: cashID)
    await store.emptyTrash()
    let ledger = await store.expungedUnassignedCents
    XCTAssertEqual(ledger, 700)
    let after = await summary()
    XCTAssertEqual(after, before, "expunge preserves unassigned historical spend")

    // Reload persists the ledger.
    let outbox2 = OutboxStore(directory: dir)
    let store2 = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox2)
    let ledger2 = await store2.expungedUnassignedCents
    XCTAssertEqual(ledger2, 700)

    // Remote tombstones credit the ledger identically.
    let dirB = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dirB) }
    let (storeB, _) = try await seedStore(month: month, dir: dirB)
    let stray = BudgetTransaction(
      payee: "Stray", categoryID: nil, amountCents: 250,
      updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(stray))
    await storeB.applyRemoteChange(
      monthKey: "2026-12",
      change: .deleteTransaction(id: stray.id, at: Date(timeIntervalSince1970: 1_700_000_100)))
    let txsB = await storeB.transactions
    XCTAssertTrue(txsB.isEmpty)
    let ledgerB = await storeB.expungedUnassignedCents
    XCTAssertEqual(ledgerB, 250)
  }

  // MARK: - Sync convergence (live Keychain)

  func testClearVsTrashConvergesAndRestorable() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let (storeA, outboxA) = try await seedStore(dir: dirA)
    let (storeB, outboxB) = try await seedStore(dir: dirB)
    let engineA = await SyncEngine(client: client, outbox: outboxA)
    let engineB = await SyncEngine(client: client, outbox: outboxB)

    // Shared transaction, cleared on A before the split.
    let base = BudgetTransaction(
      payee: "Shared", amountCents: 900,
      cleared: true, updatedAt: Date(timeIntervalSince1970: 1_790_000_000))
    await storeA.addTransaction(base)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(base))

    // Offline split: A trashes, B un-clears (B strictly later → B wins LWW).
    await storeA.trashTransaction(id: base.id)
    try await Task.sleep(nanoseconds: 50_000_000)
    await storeB.setCleared(id: base.id, cleared: false)

    let envA = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    let envB = try await engineB.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    _ = try await engineB.applyRemoteEnvelopes(envA, hash: hash, householdId: hid, store: storeB)
    _ = try await engineA.applyRemoteEnvelopes(envB, hash: hash, householdId: hid, store: storeA)

    // Deterministic convergence: identical stores, single row, no dupes.
    let txsA = await storeA.transactions
    let txsB = await storeB.transactions
    XCTAssertEqual(txsA.count, 1)
    XCTAssertEqual(txsB, txsA)
    XCTAssertEqual(txsA.first?.cleared, false, "newest version wins LWW")
    XCTAssertNil(txsA.first?.deletedAt, "B never trashed → alive on both")

    // Now A trashes again (newest) → both converge to trash, restorable.
    try await Task.sleep(nanoseconds: 50_000_000)
    await storeA.trashTransaction(id: base.id)
    let envA2 = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertFalse(envA2.isEmpty)
    _ = try await engineB.applyRemoteEnvelopes(envA2, hash: hash, householdId: hid, store: storeB)
    let txsA2 = await storeA.transactions
    let txsB2 = await storeB.transactions
    XCTAssertEqual(txsB2, txsA2)
    XCTAssertNotNil(txsA2.first?.deletedAt)
    let aliveA = await storeA.aliveTransactions
    XCTAssertTrue(aliveA.isEmpty)

    // Trash restorable afterwards on either device.
    await storeB.restoreTransaction(id: base.id)
    let aliveB = await storeB.aliveTransactions
    XCTAssertEqual(aliveB.count, 1)
  }

  func testDeleteStaleEditRestoreConverges() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let (storeA, outboxA) = try await seedStore(dir: dirA)
    let (storeB, outboxB) = try await seedStore(dir: dirB)
    let engineA = await SyncEngine(client: client, outbox: outboxA)
    let engineB = await SyncEngine(client: client, outbox: outboxB)

    let base = BudgetTransaction(
      payee: "Doomed", amountCents: 100,
      updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    await storeA.addTransaction(base)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(base))

    // A trashes + empties (tombstone at T1).
    await storeA.trashTransaction(id: base.id)
    await storeA.emptyTrash()
    let tombCountA = await storeA.transactions.count
    XCTAssertEqual(tombCountA, 0)

    // B (stale, never saw the trash) edits the row, then syncs the edit.
    // Fixed past stamps (Nov 2023): unambiguously older than the tombstone
    // `Date()` below regardless of run date.
    var staleEdit = base
    staleEdit.payee = "Doomed edited"
    staleEdit.updatedAt = Date(timeIntervalSince1970: 1_700_000_050)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(staleEdit))

    // Exchange: A's tombstone must beat B's stale edit on both devices.
    let envA = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    var sawDelete = false
    for env in envA {
      let payload = try await engineA.openEnvelope(env, householdId: hid)
      if case .deleteTransaction = payload.change { sawDelete = true }
    }
    XCTAssertTrue(sawDelete, "A sealed its tombstone write")
    _ = try await engineB.applyRemoteEnvelopes(envA, hash: hash, householdId: hid, store: storeB)
    let txsB = await storeB.transactions
    XCTAssertTrue(txsB.isEmpty, "tombstone beats the stale edit → row gone on B")

    // Re-delivered deletes never resurrect: B's stale edit re-applied is a no-op.
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(staleEdit))
    let txsB2 = await storeB.transactions
    XCTAssertTrue(txsB2.isEmpty)

    // But a genuinely NEWER live version (restore-after-delete) wins.
    var restored = base
    restored.payee = "Doomed returns"
    restored.updatedAt = Date()
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(restored))
    let txsB3 = await storeB.transactions
    XCTAssertEqual(txsB3.count, 1)
    XCTAssertEqual(txsB3.first?.payee, "Doomed returns")
  }

  func testTombstoneRoundTripsBlindSync() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let (storeA, outboxA) = try await seedStore(dir: dirA)
    let (_, outboxB) = try await seedStore(dir: dirB)
    let engineA = await SyncEngine(client: client, outbox: outboxA)
    // Receiver store must share dirB's files for deferred routing.
    let storeB = await BudgetStore(
      monthKey: "2026-12", directory: dirB, outbox: outboxB)

    await storeA.addTransaction(BudgetTransaction(payee: "Gone", amountCents: 50))
    let id = await storeA.transactions.first!.id
    // B learns the row first (separate add flow through the relay).
    let envAdd = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    let engineB = await SyncEngine(client: client, outbox: outboxB)
    _ = try await engineB.applyRemoteEnvelopes(envAdd, hash: hash, householdId: hid, store: storeB)
    let countB = await storeB.transactions.count
    XCTAssertEqual(countB, 1)

    // A trashes + empties; the tombstone relays to B and drops the row.
    await storeA.trashTransaction(id: id)
    await storeA.emptyTrash()
    let envDel = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertFalse(envDel.isEmpty)
    let applied = try await engineB.applyRemoteEnvelopes(
      envDel, hash: hash, householdId: hid, store: storeB)
    XCTAssertGreaterThanOrEqual(applied, 1)
    let txsB = await storeB.transactions
    XCTAssertTrue(txsB.isEmpty)
    let outboxEmpty = outboxB.pending
    XCTAssertTrue(outboxEmpty.isEmpty, "remote tombstone must not re-enqueue")
  }
}
