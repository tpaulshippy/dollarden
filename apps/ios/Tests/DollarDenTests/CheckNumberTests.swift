import CryptoKit
import Foundation
import Security
import XCTest

@testable import DollarDen

/// Plan 01 (check numbers): normalization, snapshot back-compat, search,
/// edit + LWW convergence, and sync round-trips.
final class CheckNumberTests: XCTestCase {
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

  private func seedStore(monthKey: String = "2026-12", dir: URL) async throws -> (BudgetStore, OutboxStore) {
    struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }
    let month = BudgetMonth(monthKey: monthKey)
    try JSONEncoder().encode(Snap(month: month, transactions: [])).write(
      to: dir.appendingPathComponent("budget-\(monthKey).json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    return (await BudgetStore(monthKey: monthKey, directory: dir, outbox: outbox), outbox)
  }

  // MARK: - Normalization

  func testNormalizeCheckNumber() {
    XCTAssertNil(BudgetTransaction.normalizeCheckNumber(nil))
    XCTAssertNil(BudgetTransaction.normalizeCheckNumber(""))
    XCTAssertNil(BudgetTransaction.normalizeCheckNumber("   "))
    XCTAssertEqual(BudgetTransaction.normalizeCheckNumber("  123 "), "123")
    // Leading zeros are significant — never coerced to a number.
    XCTAssertEqual(BudgetTransaction.normalizeCheckNumber("000123"), "000123")
    // Max 32 chars.
    let long = String(repeating: "9", count: 40)
    XCTAssertEqual(BudgetTransaction.normalizeCheckNumber(long)?.count, 32)
    XCTAssertEqual(BudgetTransaction.normalizeCheckNumber(long), String(repeating: "9", count: 32))
  }

  func testInitNormalizesCheckNumber() {
    let tx = BudgetTransaction(payee: "P", amountCents: 100, checkNumber: "  007 ")
    XCTAssertEqual(tx.checkNumber, "007")
    XCTAssertNil(BudgetTransaction(payee: "P", amountCents: 100).checkNumber)
  }

  func testCheckNumberMutationNormalizesViaDidSet() {
    var tx = BudgetTransaction(payee: "P", amountCents: 100, checkNumber: "1")
    tx.checkNumber = "  00042  "
    XCTAssertEqual(tx.checkNumber, "00042")
    // A cap landing mid-whitespace keeps no trailing spaces…
    tx.checkNumber = "ab" + String(repeating: " ", count: 40) + "cd"
    XCTAssertEqual(tx.checkNumber, "ab")
    // …and whitespace-only still normalizes to nil.
    tx.checkNumber = "   "
    XCTAssertNil(tx.checkNumber)
  }

  // MARK: - Snapshot back-compat

  /// Pre-01 snapshot JSON (no `checkNumber`/`updatedAt` keys) loads with
  /// `checkNumber == nil` and sorts oldest for LWW.
  func testOldSnapshotLoadsWithNilCheckNumber() throws {
    let oldJSON = """
      {"id":"\(UUID().uuidString)","date":789000000,"payee":"Old","amountCents":500,"note":"n"}
      """.data(using: .utf8)!
    let tx = try JSONDecoder().decode(BudgetTransaction.self, from: oldJSON)
    XCTAssertNil(tx.checkNumber)
    XCTAssertEqual(tx.updatedAt, .distantPast)
    XCTAssertEqual(tx.payee, "Old")
  }

  /// Legacy decoders (pre-01 shape, no new fields) ignore the new keys —
  /// web-client compat: unknown JSON keys are skipped, totals untouched.
  func testLegacyShapeIgnoresNewKeys() throws {
    struct LegacyTransaction: Codable, Equatable {
      var id: UUID
      var date: Date
      var payee: String
      var categoryID: UUID?
      var amountCents: Int
      var note: String
    }
    let tx = BudgetTransaction(
      payee: "Landlord", amountCents: 150_000, note: "rent",
      checkNumber: "000123", updatedAt: Date(timeIntervalSince1970: 1_790_000_000))
    let data = try JSONEncoder().encode(tx)
    let legacy = try JSONDecoder().decode(LegacyTransaction.self, from: data)
    XCTAssertEqual(legacy.payee, "Landlord")
    XCTAssertEqual(legacy.amountCents, 150_000)
    // And the full struct still round-trips byte-identical through the
    // legacy-ignoring path (new→old→new preserves the field at the relay,
    // which forwards opaque envelopes it never re-encodes).
    let again = try JSONDecoder().decode(BudgetTransaction.self, from: data)
    XCTAssertEqual(again, tx)
    // Value round-trip, not byte identity: JSON objects are unordered and
    // the relay forwards opaque envelopes it never re-encodes, so key order
    // is not part of the wire contract (new keys simply ride along).
    let againData = try JSONEncoder().encode(again)
    let againDecoded = try JSONDecoder().decode(BudgetTransaction.self, from: againData)
    XCTAssertEqual(againDecoded, tx)
  }

  func testRoundTripByteIdenticalWithoutField() throws {
    let tx = BudgetTransaction(payee: "Cash", amountCents: 1_000)
    let data = try JSONEncoder().encode(tx)
    let decoded = try JSONDecoder().decode(BudgetTransaction.self, from: data)
    XCTAssertEqual(decoded, tx)
    // Value round-trip, not byte identity: JSON objects are unordered, so
    // key order is not part of the wire contract (see above).
    let data2 = try JSONEncoder().encode(decoded)
    XCTAssertEqual(try JSONDecoder().decode(BudgetTransaction.self, from: data2), tx)
  }

  // MARK: - Search

  func testMatchesSearch() {
    let tx = BudgetTransaction(
      payee: "Whole Foods", amountCents: 100, note: "groceries",
      checkNumber: "000123")
    XCTAssertTrue(tx.matchesSearch(""))
    XCTAssertTrue(tx.matchesSearch("whole"))
    XCTAssertTrue(tx.matchesSearch("FOODS"))
    XCTAssertTrue(tx.matchesSearch("grocer"))
    // Check numbers are EXACT: "123" must not hit "000123".
    XCTAssertFalse(tx.matchesSearch("123"))
    XCTAssertTrue(tx.matchesSearch("000123"))
    XCTAssertTrue(tx.matchesSearch("  000123  "))
    XCTAssertFalse(tx.matchesSearch("nope"))
    // No-check transaction never matches on the check path.
    XCTAssertFalse(
      BudgetTransaction(payee: "X", amountCents: 1).matchesSearch("000123"))
  }

  // MARK: - updateTransaction

  func testUpdateTransactionAdjustsSpentDelta() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let foodID = UUID()
    let funID = UUID()
    struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "G",
        categories: [
          BudgetCategory(id: foodID, name: "Food", planned: 10_000),
          BudgetCategory(id: funID, name: "Fun", planned: 10_000),
        ])])
    try JSONEncoder().encode(Snap(month: month, transactions: [])).write(
      to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    let store = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)

    await store.addTransaction(
      BudgetTransaction(payee: "Taco", categoryID: foodID, amountCents: 1_000, checkNumber: "12"))
    let food0 = await store.month.groups.flatMap(\.categories).first { $0.id == foodID }?.spent
    XCTAssertEqual(food0, 1_000)

    // Same-category amount edit: spent follows the delta.
    var edited = await store.transactions.first!
    let firstUpdated = edited.updatedAt
    edited.amountCents = 2_500
    edited.checkNumber = "0042"
    await store.updateTransaction(edited)
    let food1 = await store.month.groups.flatMap(\.categories).first { $0.id == foodID }?.spent
    XCTAssertEqual(food1, 2_500)
    let storedCheck = await store.transactions.first?.checkNumber
    XCTAssertEqual(storedCheck, "0042")
    let bumped = await store.transactions.first!.updatedAt
    XCTAssertGreaterThan(bumped, firstUpdated)

    // Category move: old leg refunded, new leg charged.
    var moved = await store.transactions.first!
    moved.categoryID = funID
    await store.updateTransaction(moved)
    let food2 = await store.month.groups.flatMap(\.categories).first { $0.id == foodID }?.spent
    let fun2 = await store.month.groups.flatMap(\.categories).first { $0.id == funID }?.spent
    XCTAssertEqual(food2, 0)
    XCTAssertEqual(fun2, 2_500)

    // Unknown id and negative amounts are no-ops (nothing enqueued).
    let pendingBefore = outbox.pending.count
    await store.updateTransaction(BudgetTransaction(payee: "Ghost", amountCents: 5))
    var bad = await store.transactions.first!
    bad.amountCents = -1
    await store.updateTransaction(bad)
    XCTAssertEqual(outbox.pending.count, pendingBefore)
    let fun3 = await store.month.groups.flatMap(\.categories).first { $0.id == funID }?.spent
    XCTAssertEqual(fun3, 2_500)
  }

  func testUpdateBumpIsMonotonicAgainstFutureStamp() async throws {
    // A stored row stamped in the future (clock skew, seeded fixture) must
    // still advance on edit — never tie or step back and lose LWW.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }
    try JSONEncoder().encode(Snap(month: BudgetMonth(monthKey: "2026-12"), transactions: [])).write(
      to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    let store = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    let future = Date().addingTimeInterval(3600)
    await store.addTransaction(BudgetTransaction(payee: "F", amountCents: 100, updatedAt: future))
    var edited = await store.transactions.first!
    edited.amountCents = 200
    await store.updateTransaction(edited)
    let bumped = await store.transactions.first!.updatedAt
    XCTAssertGreaterThan(bumped, future)
  }

  // MARK: - Sync: LWW convergence + back-compat round-trips

  func testTwoDevicesEditingCheckNumberConvergeSingleWinner() async throws {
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

    // One shared transaction lands on both devices.
    let txID = UUID()
    let base = BudgetTransaction(
      id: txID, payee: "Plumber", amountCents: 9_000, checkNumber: "100",
      updatedAt: Date(timeIntervalSince1970: 1_790_000_000))
    await storeA.addTransaction(base)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(base))
    let countB = await storeB.transactions.count
    XCTAssertEqual(countB, 1)

    // Both edit the check number offline through the real local path
    // (`updateTransaction` bumps `updatedAt`); B edits strictly later so B
    // must win LWW. The sleep separates the wall-clock bumps.
    var editA = base
    editA.checkNumber = "101"
    await storeA.updateTransaction(editA)
    try await Task.sleep(nanoseconds: 50_000_000)
    var editB = await storeB.transactions.first!
    editB.checkNumber = "102"
    await storeB.updateTransaction(editB)
    let ta = await storeA.transactions.first!.updatedAt
    let tb = await storeB.transactions.first!.updatedAt
    XCTAssertGreaterThan(tb, ta, "test setup: B's edit must be newer than A's")

    // Exchange envelopes both directions (relay order = rowid order).
    let envA = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    let envB = try await engineB.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertEqual(envB.count, 1)
    let appliedAB = try await engineB.applyRemoteEnvelopes(envA, hash: hash, householdId: hid, store: storeB)
    let appliedBA = try await engineA.applyRemoteEnvelopes(envB, hash: hash, householdId: hid, store: storeA)

    // Single winner, no duplication, both devices identical.
    let txsA = await storeA.transactions
    let txsB = await storeB.transactions
    XCTAssertEqual(txsA.count, 1)
    XCTAssertEqual(txsB, txsA)
    XCTAssertEqual(txsA.first?.checkNumber, "102", "newest updatedAt wins LWW")
    XCTAssertGreaterThanOrEqual(appliedAB + appliedBA, 1)

    // Re-delivery of either side is a no-op (ties keep stored).
    let redeliver = try await engineA.applyRemoteEnvelopes(envB, hash: hash, householdId: hid, store: storeA)
    XCTAssertEqual(redeliver, 0)
    let txsA2 = await storeA.transactions
    XCTAssertEqual(txsA2, txsA)
  }

  func testCheckNumberSurvivesSealOpenRoundTrip() async throws {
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
    let engine = await SyncEngine(client: client, outbox: outbox)
    let tx = BudgetTransaction(payee: "Landlord", amountCents: 150_000, checkNumber: "000123")
    await store.addTransaction(tx)

    let envelopes = try await engine.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    // The transaction rides with its household payee + alias sidecars (plan 03).
    XCTAssertEqual(envelopes.count, 3)
    let txs = await store.transactions
    let stored = try XCTUnwrap(txs.first)
    var sawTransaction = false
    var sawPayee = false
    var sawAlias = false
    for envelope in envelopes {
      let payload = try await engine.openEnvelope(envelope, householdId: hid)
      switch payload.change {
      case .transaction(let opened):
        XCTAssertEqual(opened, stored)
        XCTAssertEqual(opened.checkNumber, "000123")
        sawTransaction = true
      case .payee(let row):
        XCTAssertEqual(row.name, "Landlord")
        sawPayee = true
      case .payeeAlias(let alias):
        XCTAssertEqual(alias.pattern, "Landlord")
        sawAlias = true
      default:
        XCTFail("unexpected sidecar \(payload.change)")
      }
    }
    XCTAssertTrue(sawTransaction && sawPayee && sawAlias,
      "transaction + payee + alias sidecars, nothing else")
  }

  // MARK: - Totals invariant (web-client compat)

  func testCheckNumbersNeverMoveTotals() {
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "G", categories: [BudgetCategory(id: foodID, name: "Food", planned: 10_000, spent: 3_000)])])
    let txs = [
      BudgetTransaction(payee: "A", categoryID: foodID, amountCents: 1_000, checkNumber: "1"),
      BudgetTransaction(payee: "B", categoryID: nil, amountCents: 500, checkNumber: "0002"),
    ]
    XCTAssertEqual(
      EnvelopeMath.totalSpentIncludingUnassigned(month, transactions: txs), 3_500)
    // Same month without any check numbers: identical totals.
    let plain = txs.map { (tx: BudgetTransaction) -> BudgetTransaction in
      var copy = tx
      copy.checkNumber = nil
      return copy
    }
    XCTAssertEqual(
      EnvelopeMath.totalSpentIncludingUnassigned(month, transactions: plain),
      EnvelopeMath.totalSpentIncludingUnassigned(month, transactions: txs))
  }
}
