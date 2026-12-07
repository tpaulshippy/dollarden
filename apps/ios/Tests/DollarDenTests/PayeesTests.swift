import CryptoKit
import Foundation
import Security
import XCTest

@testable import DollarDen

/// Plan 03 phases 1–3: canonical payees + aliases, autocomplete, merge,
/// household sync envelopes, and convergence.
final class PayeesTests: XCTestCase {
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

  private func restoreDevice(id: String?, seed: Data?, file: StaticString = #filePath, line: UInt = #line) {
    if let id {
      UserDefaults.standard.set(id, forKey: DeviceAuth.deviceIDKey)
    } else {
      UserDefaults.standard.removeObject(forKey: DeviceAuth.deviceIDKey)
    }
    if let seed {
      // Surface a failed seed restore instead of silently replacing the
      // device's identity (cubic PR #10).
      do {
        try DeviceAuth.storePrivateSeed(seed)
      } catch {
        XCTFail("Could not restore device seed: \(error)", file: file, line: line)
      }
    } else {
      DeviceAuth.deletePrivateSeed()
    }
  }

  private struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }

  private func seedStore(
    monthKey: String = "2026-12", dir: URL, month: BudgetMonth? = nil,
    transactions: [BudgetTransaction] = []
  ) async throws -> (BudgetStore, OutboxStore) {
    try JSONEncoder().encode(
      Snap(month: month ?? BudgetMonth(monthKey: monthKey), transactions: transactions)
    ).write(
      to: dir.appendingPathComponent("budget-\(monthKey).json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    return (await BudgetStore(monthKey: monthKey, directory: dir, outbox: outbox), outbox)
  }

  // MARK: - Deterministic ids

  func testDeterministicIDsConvergeWithoutSync() {
    let a = DeterministicID.uuid(domain: "payee", key: "target")
    let b = DeterministicID.uuid(domain: "payee", key: "target")
    XCTAssertEqual(a, b, "same raw name mints the same id on every device")
    XCTAssertNotEqual(a, DeterministicID.uuid(domain: "payee", key: "other"))
    XCTAssertNotEqual(a, DeterministicID.uuid(domain: "payee-alias", key: "target"))
  }

  // MARK: - Snapshot back-compat

  func testPre03TransactionDecodesWithNilLink() throws {
    let oldJSON = """
      {"id":"\(UUID().uuidString)","date":789000000,"payee":"Old","amountCents":500,"note":""}
      """.data(using: .utf8)!
    let tx = try JSONDecoder().decode(BudgetTransaction.self, from: oldJSON)
    XCTAssertNil(tx.payeeID)
    XCTAssertNil(tx.importedName)
  }

  func testPayeeLinkRoundTrips() throws {
    let tx = BudgetTransaction(
      payee: "Target", amountCents: 100, payeeID: UUID(), importedName: "TARGET DEBIT CRD")
    let decoded = try JSONDecoder().decode(
      BudgetTransaction.self, from: try JSONEncoder().encode(tx))
    XCTAssertEqual(decoded, tx)
  }

  // MARK: - Resolution order + case-insensitivity

  func testExactBeatsContainsAndMatchingIgnoresCase() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)

    // Canonical rows first: entry creates the exact alias for the typed text.
    await store.addTransaction(BudgetTransaction(payee: "Target", amountCents: 10))
    let targetOpt = await store.matchPayee(raw: "TARGET")
    let target = try XCTUnwrap(targetOpt)
    let depot = Payee(name: "Home Depot", updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    await store.applyRemoteChange(monthKey: "2026-12", change: .payee(depot))
    let contains = PayeeAlias(
      payeeID: depot.id, pattern: "Depot", match: .contains, position: 0,
      updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    try await store.applyPayeeAliasBatch([(nil, .payeeAlias(contains))])

    // Exact (case-insensitive) wins over any contains rule.
    let exactHit = await store.matchPayee(raw: "TARGET")
    XCTAssertEqual(exactHit?.id, target.id)
    let containsHit = await store.matchPayee(raw: "home depot #123")
    XCTAssertEqual(containsHit?.id, depot.id, "contains alias resolves the raw bank string")
    let miss = await store.matchPayee(raw: " nowhere ")
    XCTAssertNil(miss)
    let blank = await store.matchPayee(raw: "   ")
    XCTAssertNil(blank)
  }

  func testContainsPositionOrderIsDeterministic() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let first = Payee(name: "First", updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    let second = Payee(name: "Second", updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    await store.applyRemoteChange(monthKey: "2026-12", change: .payee(first))
    await store.applyRemoteChange(monthKey: "2026-12", change: .payee(second))
    // Both patterns match "market 42"; lower position wins regardless of
    // insertion order (insert second first to prove order-independence).
    let late = PayeeAlias(
      payeeID: second.id, pattern: "market", match: .contains, position: 9,
      updatedAt: Date(timeIntervalSince1970: 1_700_000_001))
    let early = PayeeAlias(
      payeeID: first.id, pattern: "Market", match: .contains, position: 1,
      updatedAt: Date(timeIntervalSince1970: 1_700_000_002))
    try await store.applyPayeeAliasBatch([(nil, .payeeAlias(late)), (nil, .payeeAlias(early))])
    let hit = await store.matchPayee(raw: "MARKET 42")
    XCTAssertEqual(hit?.id, first.id)
  }

  // MARK: - Entry: link + default-category fill

  func testAddTransactionLinksPayeeAndFillsDefaultCategory() async throws {
    let foodID = UUID()
    let funID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "G",
        categories: [
          BudgetCategory(id: foodID, name: "Food", planned: 10_000),
          BudgetCategory(id: funID, name: "Fun", planned: 5_000),
        ])])
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: month)

    await store.addTransaction(BudgetTransaction(payee: "Trader Joes", amountCents: 100))
    let created = await store.payees
    XCTAssertEqual(created.count, 1, "entry creates the canonical row + exact alias")
    let row = try XCTUnwrap(created.first)
    XCTAssertEqual(row.name, "Trader Joes")
    let txs = await store.transactions
    XCTAssertEqual(txs.first?.payeeID, row.id)
    XCTAssertEqual(txs.first?.importedName, "Trader Joes")

    // Point a default category at the payee, then enter uncategorized: filled.
    await store.setPayeeDefaultCategory(id: row.id, categoryID: foodID)
    await store.addTransaction(BudgetTransaction(payee: "trader joes", amountCents: 50))
    let txs2 = await store.transactions
    XCTAssertEqual(txs2.count, 2)
    XCTAssertEqual(txs2.last?.payeeID, row.id, "case-insensitive re-entry reuses the row")
    XCTAssertEqual(txs2.last?.categoryID, foodID)
    let payeeCount = await store.payees.count
    XCTAssertEqual(payeeCount, 1, "re-importing the same raw name creates no duplicate")

    // Explicit categories are never overridden by the default fill.
    await store.addTransaction(
      BudgetTransaction(payee: "Trader Joes", categoryID: funID, amountCents: 25))
    let lastCategory = await store.transactions.last?.categoryID
    XCTAssertEqual(lastCategory, funID)
    let entities = outbox.entries.map(\.entity)
    XCTAssertTrue(entities.contains(SyncEntity.payee))
    XCTAssertTrue(entities.contains(SyncEntity.payeeAlias))
    XCTAssertTrue(entities.contains(SyncEntity.transaction))
    // Payee sidecars are household-scoped; the transaction stays month-scoped.
    let payeeScopes = outbox.entries.filter { $0.entity == SyncEntity.payee }
    XCTAssertTrue(payeeScopes.allSatisfy { $0.monthKey == nil })
    let aliasScopes = outbox.entries.filter { $0.entity == SyncEntity.payeeAlias }
    XCTAssertTrue(aliasScopes.allSatisfy { $0.monthKey == nil })
    let txScopes = outbox.entries.filter { $0.entity == SyncEntity.transaction }
    XCTAssertTrue(txScopes.allSatisfy { $0.monthKey == "2026-12" })
  }

  // MARK: - Autocomplete ordering

  func testAutocompleteFavoritesFirstThenRecency() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    await store.addTransaction(BudgetTransaction(
      date: Date(timeIntervalSince1970: 1_700_000_000), payee: "Zebra", amountCents: 10))
    await store.addTransaction(BudgetTransaction(
      date: Date(timeIntervalSince1970: 1_700_000_100), payee: "Apple", amountCents: 10))
    await store.addTransaction(BudgetTransaction(
      date: Date(timeIntervalSince1970: 1_700_000_050), payee: "Mango", amountCents: 10))
    let mangoOpt = await store.matchPayee(raw: "mango")
    let mango = try XCTUnwrap(mangoOpt)
    await store.setPayeeFavorite(id: mango.id, favorite: true)

    let names = await store.autocompletePayees("").map(\.name)
    XCTAssertEqual(names, ["Mango", "Apple", "Zebra"],
      "favorites first, then most-recently-used, then name")
    let filtered = await store.autocompletePayees("app").map(\.name)
    XCTAssertEqual(filtered, ["Apple"])
    // Tombstoned rows never suggest.
    let zebraOpt = await store.matchPayee(raw: "zebra")
    let zebra = try XCTUnwrap(zebraOpt)
    await store.mergePayees(winnerID: mango.id, loserID: zebra.id)
    let afterMerge = await store.autocompletePayees("").map(\.name)
    XCTAssertFalse(afterMerge.contains("Zebra"))
  }

  // MARK: - Legacy synthesis

  func testLegacyStringsSynthesizeDeterministicRows() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let legacy = [
      BudgetTransaction(payee: "Target Debit Crd", amountCents: 10),
      BudgetTransaction(payee: "TARGET", amountCents: 20),
      BudgetTransaction(payee: "  target  ", amountCents: 30),
      BudgetTransaction(payee: "Shell", amountCents: 40),
    ]
    let (_, _) = try await seedStore(dir: dir, transactions: legacy)
    // Seed bypasses addTransaction (no links yet) — synthesis runs on load.
    let store = await BudgetStore(
      monthKey: "2026-12", directory: dir, outbox: OutboxStore(directory: dir))
    let payees = await store.payees
    // Case-insensitive first-seen-wins per distinct string: "Target Debit
    // Crd" ≠ "TARGET" (different raw names, both kept), while "  target  "
    // folds into "TARGET".
    XCTAssertEqual(payees.count, 3)
    let targetHit = await store.matchPayee(raw: "target")
    XCTAssertEqual(targetHit?.name, "TARGET")
    let fullHit = await store.matchPayee(raw: "Target Debit Crd")
    XCTAssertEqual(fullHit?.name, "Target Debit Crd")
    let txs = await store.transactions
    XCTAssertTrue(txs.allSatisfy { $0.payeeID != nil })
    XCTAssertNotEqual(txs[0].payeeID, txs[1].payeeID)
    XCTAssertEqual(txs[1].payeeID, txs[2].payeeID, "case variants share one canonical id")
    let shellHit = await store.matchPayee(raw: "shell")
    XCTAssertEqual(txs.last?.payeeID, shellHit?.id)

    // Reload: idempotent, no duplicates, links stick.
    let reloaded = await BudgetStore(
      monthKey: "2026-12", directory: dir, outbox: OutboxStore(directory: dir))
    let reloadedPayees = await reloaded.payees
    XCTAssertEqual(reloadedPayees.count, 3)
    let reloadedLinks = await reloaded.transactions.map(\.payeeID)
    XCTAssertEqual(reloadedLinks, txs.map(\.payeeID))
  }

  // MARK: - Merge + undo

  func testMergeReassignsTombstonesRepointsAndRestores() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir)
    await store.addTransaction(BudgetTransaction(payee: "Target", amountCents: 10))
    await store.addTransaction(BudgetTransaction(payee: "Target Debit Crd", amountCents: 20))
    let winnerOpt = await store.matchPayee(raw: "target")
    let winner = try XCTUnwrap(winnerOpt)
    let loserOpt = await store.matchPayee(raw: "target debit crd")
    let loser = try XCTUnwrap(loserOpt)
    XCTAssertNotEqual(winner.id, loser.id)

    let groupsBefore = await store.month.groups
    let plannedBefore = groupsBefore.flatMap(\.categories).reduce(0) { $0 + $1.planned }
    let spentBefore = groupsBefore.flatMap(\.categories).reduce(0) { $0 + $1.spent }
    await store.mergePayees(winnerID: winner.id, loserID: loser.id)

    let mergedTxs = await store.transactions
    XCTAssertTrue(mergedTxs.allSatisfy { $0.payeeID == winner.id })
    XCTAssertTrue(mergedTxs.allSatisfy { $0.payee == winner.name })
    let forwarded = await store.payee(id: loser.id)
    XCTAssertEqual(forwarded?.id, winner.id,
      "tombstoned loser forwards to the winner through mergedInto")
    let loserRows = await store.payees.filter { $0.id == loser.id }
    XCTAssertEqual(loserRows.first?.tombstone, true)
    let repoints = await store.aliases.filter { $0.payeeID == winner.id }
    XCTAssertGreaterThanOrEqual(repoints.count, 2, "winner keeps its alias + the repointed one")
    let groupsAfter = await store.month.groups
    XCTAssertEqual(groupsAfter.flatMap(\.categories).reduce(0) { $0 + $1.planned }, plannedBefore)
    XCTAssertEqual(groupsAfter.flatMap(\.categories).reduce(0) { $0 + $1.spent }, spentBefore)
    XCTAssertFalse(outbox.pending.isEmpty)

    // Undo: the loser returns; reassigned history stays intact.
    await store.restorePayee(id: loser.id)
    let restored = await store.payee(id: loser.id)
    XCTAssertNotNil(restored)
    let afterRestore = await store.transactions
    XCTAssertTrue(afterRestore.allSatisfy { $0.payeeID == winner.id })
  }

  func testMergeIsIdempotentAndConvergesAcrossDevices() async throws {
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let seedTxs = [
      BudgetTransaction(payee: "Alpha", amountCents: 10),
      BudgetTransaction(payee: "ALPHA INC", amountCents: 20),
    ]
    let (storeA, outboxA) = try await seedStore(dir: dirA, transactions: seedTxs)
    let (storeB, _) = try await seedStore(dir: dirB, transactions: seedTxs)
    // Deterministic synthesis converges with zero traffic.
    let idsA = await storeA.payees.map(\.id).sorted()
    let idsB = await storeB.payees.map(\.id).sorted()
    XCTAssertEqual(idsA, idsB)

    let winnerAOpt = await storeA.matchPayee(raw: "alpha")
    let winnerA = try XCTUnwrap(winnerAOpt)
    let loserAOpt = await storeA.matchPayee(raw: "alpha inc")
    let loserA = try XCTUnwrap(loserAOpt)
    await storeA.mergePayees(winnerID: winnerA.id, loserID: loserA.id)
    // Same merge twice: the second pass changes NOTHING — no new outbox
    // traffic, no payee/alias/tombstone churn (cubic PR #10).
    let pendingBefore = await storeA.transactions.count
    let outboxBefore = outboxA.entries
    let payeesBefore = await storeA.payees
    let aliasesBefore = await storeA.aliases
    await storeA.mergePayees(winnerID: winnerA.id, loserID: loserA.id)
    let pendingAfter = await storeA.transactions.count
    XCTAssertEqual(pendingAfter, pendingBefore)
    XCTAssertEqual(outboxA.entries, outboxBefore)
    let payeesAfter = await storeA.payees
    let aliasesAfter = await storeA.aliases
    XCTAssertEqual(payeesAfter, payeesBefore)
    XCTAssertEqual(aliasesAfter, aliasesBefore)

    let winnerBOpt = await storeB.matchPayee(raw: "alpha")
    let winnerB = try XCTUnwrap(winnerBOpt)
    let loserBOpt = await storeB.matchPayee(raw: "alpha inc")
    let loserB = try XCTUnwrap(loserBOpt)
    await storeB.mergePayees(winnerID: winnerB.id, loserID: loserB.id)
    let linksA = await storeA.transactions.map(\.payeeID)
    let linksB = await storeB.transactions.map(\.payeeID)
    XCTAssertEqual(linksA, linksB)
    let flagsA = await storeA.payees.map { "\($0.id.uuidString):\($0.tombstone)" }.sorted()
    let flagsB = await storeB.payees.map { "\($0.id.uuidString):\($0.tombstone)" }.sorted()
    XCTAssertEqual(flagsA, flagsB)
  }

  // MARK: - Sync: envelopes, synthesis, races

  func testPayeeEnvelopesRoundTripThroughRegistry() async throws {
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
    await storeB.registerSyncEntities(on: engineB)

    await storeA.addTransaction(BudgetTransaction(payee: "Target", amountCents: 100))
    let rowAOpt = await storeA.matchPayee(raw: "target")
    let rowA = try XCTUnwrap(rowAOpt)
    await storeA.setPayeeFavorite(id: rowA.id, favorite: true)

    let sealed = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertFalse(sealed.isEmpty)
    let applied = try await engineB.applyRemoteEnvelopes(
      sealed, hash: hash, householdId: hid, store: storeB)
    XCTAssertGreaterThanOrEqual(applied, 3, "payee + alias + transaction (+ favorite edit)")
    let rowB = await storeB.matchPayee(raw: "TARGET")
    XCTAssertEqual(rowB?.id, rowA.id)
    XCTAssertEqual(rowB?.favorite, true)
    let txsB = await storeB.transactions
    XCTAssertEqual(txsB.first?.payeeID, rowA.id, "transaction link rides the transaction envelope")

    // Redelivery is a no-op.
    let again = try await engineB.applyRemoteEnvelopes(
      sealed, hash: hash, householdId: hid, store: storeB)
    XCTAssertEqual(again, 0)
  }

  func testHouseholdScopePreservedWithoutApplier() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store, outbox) = try await seedStore(dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    // NOTE: no registerSyncEntities — the household payload must be preserved.
    let engine = await SyncEngine(client: client, outbox: outbox)
    outbox.append(.payee(Payee(name: "Ghost", updatedAt: Date())), monthKey: "")
    let sealed = try await engine.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertEqual(sealed.count, 1)
    let applied = try await engine.applyRemoteEnvelopes(
      sealed, hash: hash, householdId: hid, store: store)
    XCTAssertEqual(applied, 1, "preserved + counted")
    let payees = await store.payees
    XCTAssertTrue(payees.isEmpty, "unregistered household entities never apply")
  }

  func testOldStringTransactionSynthesizesOnApply() async throws {
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (storeA, _) = try await seedStore(dir: dirA)
    let (storeB, _) = try await seedStore(dir: dirB)
    // A legacy row: display string only, no link. Apply it to B raw.
    let legacy = BudgetTransaction(payee: "Shell", amountCents: 40)
    XCTAssertNil(legacy.payeeID)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(legacy))
    let txsB = await storeB.transactions
    XCTAssertEqual(txsB.count, 1)
    XCTAssertNotNil(txsB.first?.payeeID)
    let shellHit = await storeB.matchPayee(raw: "shell")
    XCTAssertNotNil(shellHit)
    // A already resolved the same string deterministically: ids agree.
    await storeA.addTransaction(BudgetTransaction(payee: "shell", amountCents: 40))
    let linkA = await storeA.transactions.first?.payeeID
    let linkB = await storeB.transactions.first?.payeeID
    XCTAssertEqual(linkA, linkB)
  }

  func testConcurrentFavoriteEditsConvergeLastWriterWins() async throws {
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
    await storeA.registerSyncEntities(on: engineA)
    await storeB.registerSyncEntities(on: engineB)

    await storeA.addTransaction(BudgetTransaction(payee: "Target", amountCents: 5))
    let seed = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    _ = try await engineB.applyRemoteEnvelopes(seed, hash: hash, householdId: hid, store: storeB)
    let rowAOpt = await storeA.matchPayee(raw: "target")
    let rowA = try XCTUnwrap(rowAOpt)

    // Concurrent offline edits: A unfavorites (older), B favorites (newer).
    await storeA.setPayeeFavorite(id: rowA.id, favorite: true)
    await storeA.setPayeeFavorite(id: rowA.id, favorite: false)
    try await Task.sleep(nanoseconds: 50_000_000)
    await storeB.setPayeeFavorite(id: rowA.id, favorite: true)

    let envA = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    let envB = try await engineB.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    _ = try await engineA.applyRemoteEnvelopes(envB, hash: hash, householdId: hid, store: storeA)
    _ = try await engineB.applyRemoteEnvelopes(envA, hash: hash, householdId: hid, store: storeB)
    let favA = await storeA.matchPayee(raw: "target")
    XCTAssertEqual(favA?.favorite, true)
    let flagsA = await storeA.payees.map { "\($0.id.uuidString):\($0.favorite)" }.sorted()
    let flagsB = await storeB.payees.map { "\($0.id.uuidString):\($0.favorite)" }.sorted()
    XCTAssertEqual(flagsA, flagsB)
  }

  // MARK: - Merge races

  func testOverlappingMergesConvergeFullState() async throws {
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let txs = [
      BudgetTransaction(payee: "Alpha", amountCents: 10),
      BudgetTransaction(payee: "Beta", amountCents: 20),
      BudgetTransaction(payee: "Gamma", amountCents: 30),
    ]
    let (_, _) = try await seedStore(dir: dirA, transactions: txs)
    let (_, _) = try await seedStore(dir: dirB, transactions: txs)
    // Reload so synthesis runs identically on both sides.
    let storeA2 = await BudgetStore(
      monthKey: "2026-12", directory: dirA, outbox: OutboxStore(directory: dirA))
    let storeB2 = await BudgetStore(
      monthKey: "2026-12", directory: dirB, outbox: OutboxStore(directory: dirB))

    // Overlapping offline merges: A folds Beta→Alpha, B folds Beta→Gamma.
    // Full-state exchange (payees + aliases + transaction reassignments):
    // alias repoints are idempotent, transaction links converge per-row LWW,
    // and the newer tombstone wins — both sides must agree on everything.
    let betaAOpt = await storeA2.matchPayee(raw: "beta")
    let betaA = try XCTUnwrap(betaAOpt)
    let alphaAOpt = await storeA2.matchPayee(raw: "alpha")
    let alphaA = try XCTUnwrap(alphaAOpt)
    await storeA2.mergePayees(winnerID: alphaA.id, loserID: betaA.id)
    let betaBOpt = await storeB2.matchPayee(raw: "beta")
    let betaB = try XCTUnwrap(betaBOpt)
    let gammaBOpt = await storeB2.matchPayee(raw: "gamma")
    let gammaB = try XCTUnwrap(gammaBOpt)
    await storeB2.mergePayees(winnerID: gammaB.id, loserID: betaB.id)

    let txsA = await storeA2.transactions
    let payeesListA = await storeA2.payees
    let aliasesListA = await storeA2.aliases
    let txsB = await storeB2.transactions
    let payeesListB = await storeB2.payees
    let aliasesListB = await storeB2.aliases
    let changesA = txsA.map { OutboxChange.transaction($0) }
      + payeesListA.map { OutboxChange.payee($0) }
      + aliasesListA.map { OutboxChange.payeeAlias($0) }
    let changesB = txsB.map { OutboxChange.transaction($0) }
      + payeesListB.map { OutboxChange.payee($0) }
      + aliasesListB.map { OutboxChange.payeeAlias($0) }
    for change in changesB {
      await storeA2.applyRemoteChange(monthKey: "2026-12", change: change)
    }
    for change in changesA {
      await storeB2.applyRemoteChange(monthKey: "2026-12", change: change)
    }
    let linksA = await storeA2.transactions.map(\.payeeID)
    let linksB = await storeB2.transactions.map(\.payeeID)
    XCTAssertEqual(linksA, linksB)
    let payeesA = await storeA2.payees
    let payeesB = await storeB2.payees
    XCTAssertEqual(payeesA, payeesB)
    let aliasesA = await storeA2.aliases
    let aliasesB = await storeB2.aliases
    XCTAssertEqual(aliasesA, aliasesB)
  }

  // MARK: - Review regressions (cubic PR #10)

  func testSynthesizedTieBreakConvergesSpelling() async throws {
    // Two devices synthesize different first-seen casings for the same
    // name: same deterministic id, both `.distantPast`. Exchange must pick
    // ONE spelling deterministically (lexicographically smaller wins).
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (storeA, _) = try await seedStore(dir: dirA, transactions: [
      BudgetTransaction(payee: "TARGET", amountCents: 10),
    ])
    let (storeB, _) = try await seedStore(dir: dirB, transactions: [
      BudgetTransaction(payee: "Target", amountCents: 10),
    ])
    let payeesA = await storeA.payees
    let payeesB = await storeB.payees
    XCTAssertEqual(payeesA.map(\.id), payeesB.map(\.id), "same deterministic id")
    XCTAssertNotEqual(payeesA.first?.name, payeesB.first?.name)

    let rowAOpt = await storeA.matchPayee(raw: "target")
    let rowA = try XCTUnwrap(rowAOpt)
    let rowBOpt = await storeB.matchPayee(raw: "target")
    let rowB = try XCTUnwrap(rowBOpt)
    await storeA.applyRemoteChange(monthKey: "2026-12", change: .payee(rowB))
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .payee(rowA))
    let nameA = await storeA.payees.first?.name
    let nameB = await storeB.payees.first?.name
    XCTAssertEqual(nameA, nameB)
    XCTAssertEqual(nameA, min(rowA.name, rowB.name))
  }

  func testMergeForwardsOtherMonthRows() async throws {
    // Merge rewrites only the open month's rows; other-month files keep the
    // loser's id. `payee(id:)` forwarding resolves them to the winner
    // through the shared ledger (cubic PR #10).
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store12, _) = try await seedStore(
      dir: dir,
      transactions: [BudgetTransaction(payee: "Beta", amountCents: 20)])
    let (store11seed, _) = try await seedStore(
      monthKey: "2026-11", dir: dir,
      transactions: [BudgetTransaction(payee: "Beta", amountCents: 5)])
    _ = store11seed
    await store12.addTransaction(BudgetTransaction(payee: "Alpha", amountCents: 10))
    let alphaOpt = await store12.matchPayee(raw: "alpha")
    let alpha = try XCTUnwrap(alphaOpt)
    let betaOpt = await store12.matchPayee(raw: "beta")
    let beta = try XCTUnwrap(betaOpt)
    await store12.mergePayees(winnerID: alpha.id, loserID: beta.id)

    // A fresh store for the other month reads the merged ledger.
    let store11 = await BudgetStore(
      monthKey: "2026-11", directory: dir, outbox: OutboxStore(directory: dir))
    let forwarded = await store11.payee(id: beta.id)
    XCTAssertEqual(forwarded?.id, alpha.id)
    let otherTx = await store11.transactions.first
    XCTAssertEqual(otherTx?.payeeID, beta.id, "history rows keep the loser id byte-wise")
    XCTAssertEqual(otherTx?.payee, "Beta", "display cache still renders")
    // Undo clears forwarding: the id resolves to itself again.
    await store12.restorePayee(id: beta.id)
    let store11b = await BudgetStore(
      monthKey: "2026-11", directory: dir, outbox: OutboxStore(directory: dir))
    let unforwarded = await store11b.payee(id: beta.id)
    XCTAssertEqual(unforwarded?.id, beta.id)
  }

  func testLedgerWritesMergeAcrossInstances() async throws {
    // Two live month stores share one ledger file: a write from a stale
    // in-memory copy must union (LWW per id), never clobber (cubic PR #10).
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (storeA, _) = try await seedStore(dir: dir)
    let (storeB, _) = try await seedStore(dir: dir)
    await storeA.addTransaction(BudgetTransaction(payee: "Xray", amountCents: 1))
    await storeB.addTransaction(BudgetTransaction(payee: "Yankee", amountCents: 2))
    await storeA.addTransaction(BudgetTransaction(payee: "Zulu", amountCents: 3))
    let storeC = await BudgetStore(
      monthKey: "2026-12", directory: dir, outbox: OutboxStore(directory: dir))
    let names = await storeC.payees.map(\.name).sorted()
    XCTAssertEqual(names, ["Xray", "Yankee", "Zulu"])
  }

  func testPayeeMutationsAdvanceClockMonotonically() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir)
    await store.addTransaction(BudgetTransaction(payee: "Target", amountCents: 5))
    let rowOpt = await store.matchPayee(raw: "target")
    let row = try XCTUnwrap(rowOpt)
    // Rapid successive edits: every mutation stamps strictly past the last,
    // so peers never discard one on a tied or stepped-back clock.
    await store.setPayeeFavorite(id: row.id, favorite: true)
    await store.setPayeeFavorite(id: row.id, favorite: false)
    await store.setPayeeFavorite(id: row.id, favorite: true)
    let clocks = outbox.entries.compactMap { entry -> Date? in
      if case .payee(let r) = entry.change { return r.updatedAt }
      return nil
    }
    XCTAssertGreaterThanOrEqual(clocks.count, 3)
    XCTAssertTrue(zip(clocks, clocks.dropFirst()).allSatisfy { $0 < $1 },
      "payee clocks advance strictly monotonically")
  }

  func testStaleLegacyPayloadLeavesNoPhantomPayee() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let base = BudgetTransaction(
      payee: "Real", amountCents: 10,
      updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    await store.addTransaction(base)
    await store.trashTransaction(id: base.id)
    await store.emptyTrash()
    let tombstoned = await store.transactions
    XCTAssertTrue(tombstoned.isEmpty)

    // A stale legacy version (older than the tombstone) is rejected BEFORE
    // synthesis — no phantom payee row escapes into autocomplete.
    let stale = BudgetTransaction(
      id: base.id, payee: "Phantom Shop", amountCents: 99,
      updatedAt: Date(timeIntervalSince1970: 1_600_000_000))
    XCTAssertNil(stale.payeeID)
    await store.applyRemoteChange(monthKey: "2026-12", change: .transaction(stale))
    let afterTxs = await store.transactions
    XCTAssertTrue(afterTxs.isEmpty)
    let afterPayees = await store.payees
    XCTAssertFalse(afterPayees.contains(where: { $0.name == "Phantom Shop" }))
  }

  func testResolvedCategoryIDPrefersExplicitThenPayeeThenFirst() {
    let picked = UUID()
    let payeeDefault = UUID()
    let first = UUID()
    XCTAssertEqual(
      resolvedCategoryID(picked: picked, payeeDefault: payeeDefault, first: first), picked)
    XCTAssertEqual(
      resolvedCategoryID(picked: nil, payeeDefault: payeeDefault, first: first), payeeDefault)
    XCTAssertEqual(
      resolvedCategoryID(picked: nil, payeeDefault: nil, first: first), first)
    XCTAssertNil(resolvedCategoryID(picked: nil, payeeDefault: nil, first: nil))
  }
}
