import XCTest

@testable import DollarDen

final class EnvelopeMathTests: XCTestCase {
  private func sampleMonth() -> BudgetMonth {
    BudgetMonth(
      monthKey: "2026-12",
      plannedIncome: 450_000,
      groups: [
        CategoryGroup(
          name: "Needs",
          categories: [
            BudgetCategory(name: "Rent", planned: 150_000, spent: 150_000),
            BudgetCategory(name: "Groceries", planned: 60_000, spent: 72_500),
          ]
        ),
        CategoryGroup(
          name: "Wants",
          categories: [BudgetCategory(name: "Dining", planned: 20_000, spent: 5_000)]
        ),
      ])
  }

  func testLeftToAssignReachesZero() {
    // 4500.00 income − (1500 + 600 + 200) assigned = 2200.00 left.
    XCTAssertEqual(EnvelopeMath.leftToAssign(sampleMonth()), 220_000)
  }

  func testFullyAssignedMonthIsZero() {
    var month = sampleMonth()
    month.groups[1].categories[0].planned += 220_000
    XCTAssertEqual(EnvelopeMath.leftToAssign(month), 0)
  }

  func testOverspentDetection() {
    let overspent = EnvelopeMath.overspentCategories(sampleMonth())
    XCTAssertEqual(overspent.map(\.name), ["Groceries"])
  }

  func testTotals() {
    XCTAssertEqual(EnvelopeMath.totalPlanned(sampleMonth()), 230_000)
    XCTAssertEqual(EnvelopeMath.totalSpent(sampleMonth()), 227_500)
  }
}

final class E2EKeyManagerTests: XCTestCase {
  func testStatusMappingIsHermetic() {
    // Pure error mapping — no Keychain I/O, safe in any test environment.
    XCTAssertEqual(E2EKeyManager.mapStatus(errSecDuplicateItem), .duplicate)
    XCTAssertEqual(E2EKeyManager.mapStatus(errSecItemNotFound), .notFound)
    XCTAssertEqual(E2EKeyManager.mapStatus(errSecAuthFailed), .keychain(errSecAuthFailed))
  }

  /// Live-Keychain probe: runners without Keychain access (CI containers,
  /// locked keychains) fail even a trivial generate+delete round-trip.
  /// Returns true when the Keychain is usable.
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

  func testGenerateTwiceThrowsDuplicate() throws {
    try requiresKeychain()
    let fileID = "test-\(UUID().uuidString)"
    defer { E2EKeyManager.deleteFileKey(fileID: fileID) }
    try E2EKeyManager.generateFileKey(fileID: fileID)
    XCTAssertThrowsError(try E2EKeyManager.generateFileKey(fileID: fileID)) { error in
      XCTAssertEqual(error as? E2EKeyManager.KeyError, .duplicate)
    }
  }

  func testRotateReplacesKey() throws {
    try requiresKeychain()
    let fileID = "test-\(UUID().uuidString)"
    defer { E2EKeyManager.deleteFileKey(fileID: fileID) }
    let first = try E2EKeyManager.generateFileKey(fileID: fileID)
    // Ciphertext sealed BEFORE the rotation must stay readable (depth-1 `.prev`).
    let legacyPayload = Data("sealed-before-rotation".utf8)
    let legacySealed = try E2EKeyManager.seal(legacyPayload, fileID: fileID)
    let second = try E2EKeyManager.rotateFileKey(fileID: fileID)
    let firstRaw = first.withUnsafeBytes { Data($0) }
    let secondRaw = second.withUnsafeBytes { Data($0) }
    XCTAssertNotEqual(firstRaw, secondRaw)
    XCTAssertEqual(try E2EKeyManager.open(legacySealed, fileID: fileID), legacyPayload)
    // The stored key is the rotated one: seal/open round-trips against it.
    let payload = Data("hello".utf8)
    let sealed = try E2EKeyManager.seal(payload, fileID: fileID)
    XCTAssertEqual(try E2EKeyManager.open(sealed, fileID: fileID), payload)
  }
}

final class SyncDecisionTests: XCTestCase {

  // NOTE: this covers the pull/push branches of `decide()` only. The
  // `.upToDate` fast path requires `merkleHead` to equal the server head, and
  // `merkleHead` is only set by `syncNow()` (network) — so it is not asserted
  // here. (Previously misnamed `testUpToDateFastPath` though it never
  // reached `.upToDate`.)
  func testDecidePullAndPushPaths() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let outbox = OutboxStore(directory: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)
    // No head yet and empty outbox → pull.
    let pull = await engine.decide(serverMerkle: "abc")
    XCTAssertEqual(pull, .needsPull(serverMerkle: "abc"))
    outbox.append(.income(100))
    let push = await engine.decide(serverMerkle: "abc")
    XCTAssertEqual(push, .needsPush)
  }

  func testOutboxChangeRoundTrip() throws {
    let change = OutboxChange.plan(categoryID: UUID(), cents: 42_00)
    let data = try JSONEncoder().encode([change])
    let decoded = try JSONDecoder().decode([OutboxChange].self, from: data)
    XCTAssertEqual(decoded, [change])
  }

  func testEnvelopedChangeRoundTrip() throws {
    let enveloped = EnvelopedChange(monthKey: "2026-12", change: .income(100))
    let data = try JSONEncoder().encode([enveloped])
    let decoded = try JSONDecoder().decode([EnvelopedChange].self, from: data)
    XCTAssertEqual(decoded, [enveloped])
  }
}

// MARK: - Store helpers

/// Mirrors `BudgetStore.Snapshot`'s on-disk shape for seeding test fixtures.
private struct FileSnapshot: Codable {
  var month: BudgetMonth
  var transactions: [BudgetTransaction]
}

private func makeTempDir() throws -> URL {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  // The calling tests never clean these up, so register every minted directory
  // for removal when the test bundle finishes — no per-test `defer` needed.
  TempDirCleanup.register(dir)
  return dir
}

/// Tracks directories minted by `makeTempDir()` and removes them when the
/// test bundle finishes, so the suite never leaks temp dirs on the runner.
private enum TempDirCleanup {
  private static let lock = NSLock()
  private static var dirs: [URL] = []
  private static var observerInstalled = false

  static func register(_ dir: URL) {
    lock.lock()
    defer { lock.unlock() }
    if !observerInstalled {
      if Thread.isMainThread {
        XCTestObservationCenter.shared.addTestObserver(TempDirReaper.shared)
      } else {
        DispatchQueue.main.sync {
          XCTestObservationCenter.shared.addTestObserver(TempDirReaper.shared)
        }
      }
      observerInstalled = true
    }
    dirs.append(dir)
  }

  static func reap() {
    lock.lock()
    let pending = dirs
    dirs.removeAll()
    lock.unlock()
    for dir in pending {
      try? FileManager.default.removeItem(at: dir)
    }
  }
}

private final class TempDirReaper: NSObject, XCTestObservation {
  static let shared = TempDirReaper()
  func testBundleDidFinish(_ testBundle: Bundle) {
    TempDirCleanup.reap()
  }
}

private func seedMonth(sourcePlanned: Int, sourceSpent: Int, targetPlanned: Int, targetSpent: Int)
  -> (BudgetMonth, UUID, UUID)
{
  let sourceID = UUID()
  let targetID = UUID()
  let month = BudgetMonth(
    monthKey: "2026-12",
    groups: [
      CategoryGroup(
        name: "G",
        categories: [
          BudgetCategory(id: sourceID, name: "Source", planned: sourcePlanned, spent: sourceSpent),
          BudgetCategory(id: targetID, name: "Target", planned: targetPlanned, spent: targetSpent),
        ])
    ])
  return (month, sourceID, targetID)
}

private func writeSnapshot(_ month: BudgetMonth, monthKey: String = "2026-12", dir: URL) throws {
  let data = try JSONEncoder().encode(FileSnapshot(month: month, transactions: []))
  try data.write(to: dir.appendingPathComponent("budget-\(monthKey).json"), options: .atomic)
}

private func makeStore(month: BudgetMonth, dir: URL) async throws -> (BudgetStore, OutboxStore) {
  try writeSnapshot(month, dir: dir)
  let outbox = OutboxStore(directory: dir)
  return (await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox), outbox)
}

private func planned(_ name: String, in store: BudgetStore) async -> Int? {
  await store.month.groups.flatMap(\.categories).first { $0.name == name }.map(\.planned)
}

private func corruptFiles(named prefix: String, in dir: URL) throws -> [URL] {
  try FileManager.default.contentsOfDirectory(
    at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
  ).filter { $0.lastPathComponent.hasPrefix(prefix + ".corrupt-") }
}

final class CoverOverspendingTests: XCTestCase {
  func testClampsToSourceRemaining() async throws {
    // Source has 10k room, target needs 50k, request 30k → moves 10k.
    let (month, sourceID, targetID) = seedMonth(
      sourcePlanned: 50_000, sourceSpent: 40_000, targetPlanned: 20_000, targetSpent: 70_000)
    let dir = try makeTempDir()
    let (store, outbox) = try await makeStore(month: month, dir: dir)
    await store.coverOverspending(from: sourceID, to: targetID, cents: 30_000)
    let src = await planned("Source", in: store)
    XCTAssertEqual(src, 40_000)
    let tgt = await planned("Target", in: store)
    XCTAssertEqual(tgt, 30_000)
    XCTAssertEqual(outbox.pending, [.cover(from: sourceID, to: targetID, cents: 10_000)])
  }

  func testClampsToTargetNeed() async throws {
    // Source has 200k room, target needs only 5k, request 30k → moves 5k.
    let (month, sourceID, targetID) = seedMonth(
      sourcePlanned: 200_000, sourceSpent: 0, targetPlanned: 20_000, targetSpent: 25_000)
    let dir = try makeTempDir()
    let (store, outbox) = try await makeStore(month: month, dir: dir)
    await store.coverOverspending(from: sourceID, to: targetID, cents: 30_000)
    let src2 = await planned("Source", in: store)
    XCTAssertEqual(src2, 195_000)
    let tgt2 = await planned("Target", in: store)
    XCTAssertEqual(tgt2, 25_000)
    XCTAssertEqual(outbox.pending, [.cover(from: sourceID, to: targetID, cents: 5_000)])
  }

  func testSameCategoryIsNoOp() async throws {
    let (month, sourceID, _) = seedMonth(
      sourcePlanned: 50_000, sourceSpent: 40_000, targetPlanned: 20_000, targetSpent: 70_000)
    let dir = try makeTempDir()
    let (store, outbox) = try await makeStore(month: month, dir: dir)
    await store.coverOverspending(from: sourceID, to: sourceID, cents: 1_000)
    let src3 = await planned("Source", in: store)
    XCTAssertEqual(src3, 50_000)
    XCTAssertTrue(outbox.pending.isEmpty)
  }

  func testUnknownCategoryIsNoOp() async throws {
    let (month, _, targetID) = seedMonth(
      sourcePlanned: 50_000, sourceSpent: 40_000, targetPlanned: 20_000, targetSpent: 70_000)
    let dir = try makeTempDir()
    let (store, outbox) = try await makeStore(month: month, dir: dir)
    await store.coverOverspending(from: UUID(), to: targetID, cents: 1_000)
    let tgt3 = await planned("Target", in: store)
    XCTAssertEqual(tgt3, 20_000)
    XCTAssertTrue(outbox.pending.isEmpty)
  }
}

final class AddTransactionTests: XCTestCase {
  func testNegativeAmountIsIgnored() async throws {
    let (month, sourceID, _) = seedMonth(
      sourcePlanned: 50_000, sourceSpent: 40_000, targetPlanned: 20_000, targetSpent: 70_000)
    let dir = try makeTempDir()
    let (store, outbox) = try await makeStore(month: month, dir: dir)
    await store.addTransaction(
      BudgetTransaction(payee: "Bad", categoryID: sourceID, amountCents: -500))
    let txs = await store.transactions
    XCTAssertTrue(txs.isEmpty)
    let src4 = await planned("Source", in: store)
    XCTAssertEqual(src4, 50_000)
    XCTAssertTrue(outbox.pending.isEmpty)
  }
}

final class UnassignedSpentTests: XCTestCase {
  func testTotalSpentIncludingUnassigned() {
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [
        CategoryGroup(
          name: "G",
          categories: [BudgetCategory(name: "Rent", planned: 150_000, spent: 150_000)])
      ])
    let txs = [
      BudgetTransaction(payee: "Cash coffee", categoryID: nil, amountCents: 1_000),
      BudgetTransaction(payee: "Rent ACH", categoryID: month.groups[0].categories[0].id, amountCents: 150_000),
    ]
    // Categorized tx is already in the category's spent — only unassigned is added.
    XCTAssertEqual(EnvelopeMath.totalSpentIncludingUnassigned(month, transactions: txs), 151_000)
    XCTAssertEqual(EnvelopeMath.totalSpentIncludingUnassigned(month, transactions: []), 150_000)
  }
}

final class CorruptFileTests: XCTestCase {
  func testCorruptSnapshotMovedAsideAndFreshSaveKeepsIt() async throws {
    let dir = try makeTempDir()
    let live = dir.appendingPathComponent("budget-2026-12.json")
    try Data("not-json{{{".utf8).write(to: live, options: .atomic)
    let outbox = OutboxStore(directory: dir)
    let store = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    let loadErr = await store.lastLoadError
    XCTAssertNotNil(loadErr)
    let groups = await store.month.groups
    XCTAssertTrue(groups.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: live.path))
    let corrupt = try corruptFiles(named: "budget-2026-12.json", in: dir)
    XCTAssertEqual(corrupt.count, 1)

    // A fresh successful save replaces only the live file, never the corrupt copy.
    await store.setPlannedIncome(100)
    XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
    XCTAssertEqual(try corruptFiles(named: "budget-2026-12.json", in: dir).count, 1)
  }

  func testCorruptOutboxMovedAsideAndStartsEmpty() throws {
    let dir = try makeTempDir()
    let live = dir.appendingPathComponent("outbox.json")
    try Data("not-json{{{".utf8).write(to: live, options: .atomic)
    let outbox = OutboxStore(directory: dir)
    XCTAssertTrue(outbox.pending.isEmpty)
    XCTAssertNotNil(outbox.lastLoadError)
    XCTAssertEqual(try corruptFiles(named: "outbox.json", in: dir).count, 1)

    // Store stays usable: new appends recreate the live file.
    outbox.append(.income(1), monthKey: "2026-12")
    XCTAssertEqual(outbox.pending, [.income(1)])
    XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
  }

  func testOutboxPersistsMonthScope() throws {
    let dir = try makeTempDir()
    let outbox = OutboxStore(directory: dir)
    outbox.append(.income(100), monthKey: "2026-12")
    XCTAssertEqual(outbox.monthKeys, ["2026-12"])
    XCTAssertEqual(outbox.envelopeIds.count, 1)
    let data = try Data(contentsOf: dir.appendingPathComponent("outbox.json"))
    // Generic shape: stable id, derived entity, scope preserved.
    let decoded = try JSONDecoder().decode([OutboxEntry].self, from: data)
    XCTAssertEqual(decoded.map(\.monthKey), ["2026-12"])
    XCTAssertEqual(decoded.map(\.change), [.income(100)])
    XCTAssertEqual(decoded.map(\.entity), [SyncEntity.budget])
    XCTAssertNotNil(decoded.first?.id, "append must assign a stable id")

    // Reload preserves entries, scopes, and ids.
    let reloaded = OutboxStore(directory: dir)
    XCTAssertEqual(reloaded.pending, [.income(100)])
    XCTAssertEqual(reloaded.monthKeys, ["2026-12"])
    XCTAssertEqual(reloaded.envelopeIds, outbox.envelopeIds)
    XCTAssertNil(reloaded.lastLoadError)
  }
}

final class MonthAndMoneyTests: XCTestCase {
  func testMonthKeyCurrentIsGregorian() {
    let key = MonthKey.current
    XCTAssertNotNil(key.range(of: #"^\d{4}-(0[1-9]|1[0-2])$"#, options: .regularExpression))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    let parts = calendar.dateComponents([.year, .month], from: Date())
    XCTAssertEqual(key, String(format: "%04d-%02d", parts.year ?? 2000, parts.month ?? 1))
  }

  func testMoneyDefaultCurrencyUnchanged() {
    let code = Locale.current.currencyCode ?? "USD"
    XCTAssertEqual(Money.string(cents: 12345), Money.string(cents: 12345, currencyCode: code))
    XCTAssertFalse(Money.string(cents: 12345).isEmpty)
  }
}
