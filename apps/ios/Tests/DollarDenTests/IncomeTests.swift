import CryptoKit
import Foundation
import Security
import XCTest

@testable import DollarDen

/// Plan 05 phases 1–3: expected paychecks, derived received/remaining,
/// hold math, legacy-month migration, and blind sync.
final class IncomeTests: XCTestCase {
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

  private func sealPayload(
    engine: SyncEngine, payload: SyncEngine.V2Payload, id: UUID,
    updatedAt: String, hash: String, householdId: String, kid: String
  ) async throws -> SyncClient.E2EEnvelope {
    let key = try await engine.v2FileKey(householdId: householdId)
    let plaintext = try JSONEncoder().encode(payload)
    let (nonceB64, ctB64) = try SyncEngine.sealOnePlaintext(plaintext, key: key)
    return SyncClient.E2EEnvelope(
      kid: kid, householdHash: hash, id: id.uuidString,
      updatedAt: updatedAt, deviceId: UUID().uuidString,
      nonce: nonceB64, ciphertext: ctB64)
  }

  private func iso(_ interval: TimeInterval) -> String {
    SyncEngine.v2ISO.string(from: Date(timeIntervalSince1970: interval))
  }

  private func incomeMonth(plannedIncome: Int = 0) -> (BudgetMonth, UUID, UUID) {
    let payID = UUID()
    let spendID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: plannedIncome,
      groups: [
        CategoryGroup(
          name: "Income",
          categories: [BudgetCategory(id: payID, name: "Paycheck", planned: 0)]),
        CategoryGroup(
          name: "Everyday",
          categories: [BudgetCategory(id: spendID, name: "Groceries", planned: 50_000)]),
      ])
    return (month, payID, spendID)
  }

  // MARK: - Legacy migration

  func testLegacyScalarMigratesToOnePaycheckUnchanged() async throws {
    let (month, _, _) = incomeMonth(plannedIncome: 450_000)
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let beforeLeft = EnvelopeMath.leftToAssign(month)
    let (store, _) = try await seedStore(dir: dir, month: month)
    let live = await store.liveExpectations
    XCTAssertEqual(live.count, 1)
    let rowOpt = live.first
    let row = try XCTUnwrap(rowOpt)
    XCTAssertEqual(row.name, "Paycheck")
    XCTAssertEqual(row.expectedAmount, 450_000)
    XCTAssertEqual(row.monthKey, "2026-12")
    // Math unchanged: derived income equals the legacy scalar.
    let effective = await store.effectivePlannedIncome
    XCTAssertEqual(effective, 450_000)
    let afterLeft = await store.leftToBudget
    XCTAssertEqual(afterLeft, beforeLeft)
    let scalar = await store.month.plannedIncome
    XCTAssertEqual(scalar, 450_000)

    // Reload: idempotent, no duplicate rows.
    let store2 = await BudgetStore(
      monthKey: "2026-12", directory: dir, outbox: OutboxStore(directory: dir))
    let live2 = await store2.liveExpectations
    XCTAssertEqual(live2.count, 1)
    let ids = await store2.expectations.map(\.id)
    let ids1 = await store.expectations.map(\.id)
    XCTAssertEqual(ids, ids1)
  }

  func testZeroScalarMigratesNothingAndDeleteDoesNotResurrect() async throws {
    let (month, payID, _) = incomeMonth(plannedIncome: 0)
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let live = await store.liveExpectations
    XCTAssertTrue(live.isEmpty)

    // A first scalar becomes the synthesized paycheck in-session.
    await store.setPlannedIncome(100_000)
    let live2 = await store.liveExpectations
    XCTAssertEqual(live2.count, 1)
    let effective = await store.effectivePlannedIncome
    XCTAssertEqual(effective, 100_000)

    // Deleting the only row tombstones it — no re-synthesis (row present).
    let rowOpt = await store.liveExpectations.first
    let row = try XCTUnwrap(rowOpt)
    await store.deleteIncomeExpectation(id: row.id)
    let live3 = await store.liveExpectations
    XCTAssertTrue(live3.isEmpty)
    let store2 = await BudgetStore(
      monthKey: "2026-12", directory: dir, outbox: OutboxStore(directory: dir))
    let live4 = await store2.liveExpectations
    XCTAssertTrue(live4.isEmpty, "tombstone suppresses re-synthesis, not just the live view")
    _ = payID
  }

  // MARK: - Derived sums + hold

  func testReceivedRemainingAndHoldMath() async throws {
    let (month, payID, spendID) = incomeMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let idOpt = await store.addIncomeExpectation(
      name: "Paycheck", incomeCategoryID: payID, expectedAmount: 1_000_000,
      expectedDate: Date(timeIntervalSince1970: 1_767_225_600))
    let id = try XCTUnwrap(idOpt)

    await store.addTransaction(BudgetTransaction(
      payee: "Work", categoryID: payID, amountCents: 900_000))
    await store.addTransaction(BudgetTransaction(
      payee: "Groceries", categoryID: spendID, amountCents: 50_000))
    let rows = await store.liveExpectations
    let row = try XCTUnwrap(rows.first(where: { $0.id == id }))
    let received = await store.receivedAmount(for: row)
    XCTAssertEqual(received, 900_000, "only the linked category counts")
    let remaining = await store.remainingAmount(for: row)
    XCTAssertEqual(remaining, 100_000)
    let effective = await store.effectivePlannedIncome
    XCTAssertEqual(effective, 1_000_000)
    let left = await store.leftToBudget
    XCTAssertEqual(left, 1_000_000 - 50_000)
    // Scalar tracks derived (web projection stays correct).
    let scalar = await store.month.plannedIncome
    XCTAssertEqual(scalar, 1_000_000)

    // Hold: excluded from this month's derived income.
    await store.setHeldForNextMonth(id: id, held: true)
    let heldEffective = await store.effectivePlannedIncome
    XCTAssertEqual(heldEffective, 0)
    let heldLeft = await store.leftToBudget
    XCTAssertEqual(heldLeft, 0 - 50_000)
    // Unearned detail still shows received/remaining (missing is visible).
    let heldRows = await store.liveExpectations
    let heldRow = try XCTUnwrap(heldRows.first)
    let heldRemaining = await store.remainingAmount(for: heldRow)
    XCTAssertEqual(heldRemaining, 100_000)
    // Unhold restores.
    await store.setHeldForNextMonth(id: id, held: false)
    let restored = await store.effectivePlannedIncome
    XCTAssertEqual(restored, 1_000_000)
  }

  func testTrashedIncomeDoesNotCountAsReceived() async throws {
    let (month, payID, _) = incomeMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let idOpt = await store.addIncomeExpectation(
      name: "Paycheck", incomeCategoryID: payID, expectedAmount: 500_000)
    let id = try XCTUnwrap(idOpt)
    await store.addTransaction(BudgetTransaction(payee: "Work", categoryID: payID, amountCents: 500_000))
    let txIDOpt = await store.transactions.first?.id
    let txID = try XCTUnwrap(txIDOpt)
    await store.trashTransaction(id: txID)
    let rows = await store.liveExpectations
    let row = try XCTUnwrap(rows.first(where: { $0.id == id }))
    let received = await store.receivedAmount(for: row)
    XCTAssertEqual(received, 0)
    let remaining = await store.remainingAmount(for: row)
    XCTAssertEqual(remaining, 500_000)
  }

  // MARK: - CRUD validation

  func testIncomeCRUDValidation() async throws {
    let (month, payID, _) = incomeMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: month)
    let blank = await store.addIncomeExpectation(
      name: "  ", incomeCategoryID: payID, expectedAmount: 100)
    XCTAssertNil(blank)
    let zero = await store.addIncomeExpectation(
      name: "X", incomeCategoryID: payID, expectedAmount: 0)
    XCTAssertNil(zero)
    let unknown = await store.addIncomeExpectation(
      name: "X", incomeCategoryID: UUID(), expectedAmount: 100)
    XCTAssertNil(unknown)
    let live = await store.liveExpectations
    XCTAssertTrue(live.isEmpty)
    XCTAssertTrue(outbox.pending.isEmpty)

    let idOpt = await store.addIncomeExpectation(
      name: "  Paycheck  ", incomeCategoryID: payID, expectedAmount: 100_000)
    let id = try XCTUnwrap(idOpt)
    // Invalid updates are a no-op (row + outbox untouched).
    let before = await store.liveExpectations
    var bad = try XCTUnwrap(before.first(where: { $0.id == id }))
    bad.expectedAmount = 0
    await store.updateIncomeExpectation(bad)
    let liveForName = await store.liveExpectations
    var badName = try XCTUnwrap(liveForName.first(where: { $0.id == id }))
    badName.name = " "
    await store.updateIncomeExpectation(badName)
    let liveForCat = await store.liveExpectations
    var badCat = try XCTUnwrap(liveForCat.first(where: { $0.id == id }))
    badCat.incomeCategoryID = UUID()
    await store.updateIncomeExpectation(badCat)
    let afterRows = await store.liveExpectations
    XCTAssertEqual(afterRows, before)
    let pending = outbox.pending
    XCTAssertEqual(pending.count, 1, "only the create enqueued")

    // Unknown ids are a no-op everywhere.
    await store.updateIncomeExpectation(IncomeExpectation(
      incomeCategoryID: payID, monthKey: "2026-12", name: "Ghost", expectedAmount: 1))
    await store.deleteIncomeExpectation(id: UUID())
    await store.setHeldForNextMonth(id: UUID(), held: true)
    let afterRows2 = await store.liveExpectations
    XCTAssertEqual(afterRows2.count, 1)
  }

  // MARK: - Convergence

  func testConcurrentEditsConvergeLastWriterWins() async throws {
    let (month, payID, _) = incomeMonth()
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (storeA, _) = try await seedStore(dir: dirA, month: month)
    let (storeB, _) = try await seedStore(dir: dirB, month: month)
    let idOpt = await storeA.addIncomeExpectation(
      name: "Paycheck", incomeCategoryID: payID, expectedAmount: 100_000)
    let id = try XCTUnwrap(idOpt)
    let rowAOpt = await storeA.liveExpectations.first(where: { $0.id == id })
    let rowA = try XCTUnwrap(rowAOpt)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .incomeExpectation(rowA))

    // Concurrent offline edits: A sets 110k (older), B sets 120k (newer).
    var editA = rowA
    editA.expectedAmount = 110_000
    await storeA.updateIncomeExpectation(editA)
    try await Task.sleep(nanoseconds: 50_000_000)
    let rowBOpt = await storeB.liveExpectations.first(where: { $0.id == id })
    var editB = try XCTUnwrap(rowBOpt)
    editB.expectedAmount = 120_000
    await storeB.updateIncomeExpectation(editB)

    // Exchange both directions: newest wins everywhere, scalar follows.
    let rowsA = await storeA.liveExpectations
    let rowsB = await storeB.liveExpectations
    for row in rowsB {
      await storeA.applyRemoteChange(monthKey: "2026-12", change: .incomeExpectation(row))
    }
    for row in rowsA {
      await storeB.applyRemoteChange(monthKey: "2026-12", change: .incomeExpectation(row))
    }
    let finalAOpt = await storeA.liveExpectations.first(where: { $0.id == id })
    let finalA = try XCTUnwrap(finalAOpt)
    let finalBOpt = await storeB.liveExpectations.first(where: { $0.id == id })
    let finalB = try XCTUnwrap(finalBOpt)
    XCTAssertEqual(finalA.expectedAmount, 120_000)
    XCTAssertEqual(finalB, finalA)
    let scalarA = await storeA.month.plannedIncome
    let scalarB = await storeB.month.plannedIncome
    XCTAssertEqual(scalarA, 120_000)
    XCTAssertEqual(scalarB, 120_000)
  }

  func testDeleteVsEditConverges() async throws {
    let (month, payID, _) = incomeMonth()
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (storeA, _) = try await seedStore(dir: dirA, month: month)
    let (storeB, _) = try await seedStore(dir: dirB, month: month)
    let idOpt = await storeA.addIncomeExpectation(
      name: "Paycheck", incomeCategoryID: payID, expectedAmount: 100_000)
    let id = try XCTUnwrap(idOpt)
    let rowAOpt = await storeA.liveExpectations.first(where: { $0.id == id })
    let rowA = try XCTUnwrap(rowAOpt)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .incomeExpectation(rowA))

    // A deletes; B's concurrent edit is NEWER → resurrect wins both sides.
    await storeA.deleteIncomeExpectation(id: id)
    try await Task.sleep(nanoseconds: 50_000_000)
    let rowBOpt = await storeB.liveExpectations.first(where: { $0.id == id })
    var editB = try XCTUnwrap(rowBOpt)
    editB.expectedAmount = 130_000
    await storeB.updateIncomeExpectation(editB)

    let deletedRowsA = await storeA.expectations
    let deletedA = try XCTUnwrap(deletedRowsA.first(where: { $0.id == id }))
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .incomeExpectation(deletedA))
    let liveB = await storeB.liveExpectations
    // B already holds the newer edit: tie-or-newer keeps the stored row.
    XCTAssertEqual(liveB.count, 1)

    let rowsB = await storeB.liveExpectations
    for row in rowsB {
      await storeA.applyRemoteChange(monthKey: "2026-12", change: .incomeExpectation(row))
    }
    let finalAOpt = await storeA.liveExpectations.first(where: { $0.id == id })
    let finalA = try XCTUnwrap(finalAOpt)
    XCTAssertEqual(finalA.expectedAmount, 130_000, "newer edit resurrects over the older delete")
  }

  // MARK: - Sync round-trip + cross-month deferral

  func testIncomeEnvelopesRoundTrip() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let (month, payID, _) = incomeMonth()
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let (storeA, outboxA) = try await seedStore(dir: dirA, month: month)
    let (storeB, outboxB) = try await seedStore(dir: dirB, month: month)
    let engineA = await SyncEngine(client: client, outbox: outboxA)
    let engineB = await SyncEngine(client: client, outbox: outboxB)

    let idOpt = await storeA.addIncomeExpectation(
      name: "Paycheck", incomeCategoryID: payID, expectedAmount: 450_000)
    let id = try XCTUnwrap(idOpt)
    await storeA.addTransaction(BudgetTransaction(
      payee: "Work", categoryID: payID, amountCents: 450_000))

    let sealed = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertFalse(sealed.isEmpty)
    let applied = try await engineB.applyRemoteEnvelopes(
      sealed, hash: hash, householdId: hid, store: storeB)
    XCTAssertGreaterThanOrEqual(applied, 2)
    let rowB = await storeB.liveExpectations.first(where: { $0.id == id })
    XCTAssertNotNil(rowB)
    let receivedB = await storeB.receivedAmount(for: rowB!)
    XCTAssertEqual(receivedB, 450_000)
    let effectiveB = await storeB.effectivePlannedIncome
    XCTAssertEqual(effectiveB, 450_000)

    let again = try await engineB.applyRemoteEnvelopes(
      sealed, hash: hash, householdId: hid, store: storeB)
    XCTAssertEqual(again, 0)
    _ = outboxB
  }

  func testOffMonthExpectationDefersAndReplays() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let (month, payID, _) = incomeMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store, outbox) = try await seedStore(dir: dir, month: month)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    let row = IncomeExpectation(
      incomeCategoryID: payID, monthKey: "2026-11", name: "November",
      expectedAmount: 300_000,
      updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    let env = try await sealPayload(
      engine: engine,
      payload: SyncEngine.V2Payload(
        monthKey: "2026-11", change: .incomeExpectation(row),
        entity: SyncEntity.incomeExpectation),
      id: UUID(), updatedAt: iso(1_700_000_100),
      hash: hash, householdId: hid, kid: kid)
    let applied = try await engine.applyRemoteEnvelopes(
      [env], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(applied, 0, "off-month rows stage with zero activity toward the routing store (P2-1)")
    let live = await store.liveExpectations
    XCTAssertTrue(live.isEmpty, "off-month rows defer, never apply to the open month")
    let queued = try await MainActor.run {
      try engine.loadDeferredPayloads(monthKey: "2026-11", directory: dir)
    }
    XCTAssertEqual(queued.count, 1)

    let store11 = await BudgetStore(monthKey: "2026-11", directory: dir, outbox: outbox)
    let replayed = try await engine.replayDeferred(monthKey: "2026-11", store: store11)
    XCTAssertEqual(replayed, 1)
    let live11 = await store11.liveExpectations
    XCTAssertEqual(live11.count, 1)
    XCTAssertEqual(live11.first?.name, "November")
  }

  func testDivergentScalarsConvergeThroughMigrationRows() async throws {
    // Two devices set different scalars offline: each migrates the SAME
    // deterministic row id with its own amount/clock and enqueues both the
    // scalar and the row. Full exchange converges last-writer-wins on the
    // row; scalars follow the derived sum on both sides. One shared fixture
    // (same category UUIDs) so convergence holds with a shared category.
    let (monthA, _, _) = incomeMonth()
    let monthB = monthA
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (storeA, outboxA) = try await seedStore(dir: dirA, month: monthA)
    let (storeB, outboxB) = try await seedStore(dir: dirB, month: monthB)
    await storeA.setPlannedIncome(100_000)
    try await Task.sleep(nanoseconds: 50_000_000)
    await storeB.setPlannedIncome(200_000)

    let pendingA = outboxA.pending
    let pendingB = outboxB.pending
    XCTAssertTrue(pendingA.contains(where: {
      if case .incomeExpectation = $0 { return true }
      return false
    }), "migration enqueues its row (the convergence announcement)")
    for change in pendingB {
      await storeA.applyRemoteChange(monthKey: "2026-12", change: change)
    }
    for change in pendingA {
      await storeB.applyRemoteChange(monthKey: "2026-12", change: change)
    }
    let rowsA = await storeA.liveExpectations
    let rowsB = await storeB.liveExpectations
    XCTAssertEqual(rowsA.count, 1)
    XCTAssertEqual(rowsB, rowsA, "same deterministic row id, single LWW winner")
    XCTAssertEqual(rowsA.first?.expectedAmount, 200_000, "newer synthesis wins")
    let scalarA = await storeA.month.plannedIncome
    let scalarB = await storeB.month.plannedIncome
    XCTAssertEqual(scalarA, 200_000)
    XCTAssertEqual(scalarB, 200_000)
  }

  // MARK: - Category ensure + totals parity

  func testEnsureIncomeCategoryReusesAndCreates() async throws {
    let month = BudgetMonth(monthKey: "2026-12")
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)

    // No groups at all: creates the Income group + category.
    let first = await store.ensureIncomeCategory(named: "Paycheck")
    let firstID = try XCTUnwrap(first)
    let groups = await store.month.groups
    XCTAssertEqual(groups.first?.name, "Income")

    // Same name (any case/whitespace) reuses — idempotent.
    let again = await store.ensureIncomeCategory(named: "  paycheck ")
    XCTAssertEqual(again, firstID)
    let groupsAfter = await store.month.groups
    XCTAssertEqual(groupsAfter.flatMap(\.categories).count, 1)

    // Blank names refuse.
    let blank = await store.ensureIncomeCategory(named: "   ")
    XCTAssertNil(blank)

    // A second name adds a sibling in the same group.
    let second = await store.ensureIncomeCategory(named: "Side gig")
    XCTAssertNotNil(second)
    XCTAssertNotEqual(second, firstID)
    let cats = await store.month.groups.first?.categories.map(\.name)
    XCTAssertEqual(cats?.sorted(), ["Paycheck", "Side gig"])
  }

  func testIncomeCrudNeverMovesPlannedOrSpent() async throws {
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 0,
      groups: [CategoryGroup(
        name: "G", categories: [BudgetCategory(id: foodID, name: "Food", planned: 10_000)])])
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let catID = await store.ensureIncomeCategory(named: "Paycheck")
    let payID = try XCTUnwrap(catID)
    let before = await store.month
    let beforeTotals = (
      EnvelopeMath.totalPlanned(before),
      EnvelopeMath.totalSpentIncludingUnassigned(before, transactions: []))

    let idOpt = await store.addIncomeExpectation(
      name: "Paycheck", incomeCategoryID: payID, expectedAmount: 100_000,
      expectedDate: Date(timeIntervalSince1970: 1_767_225_600))
    let id = try XCTUnwrap(idOpt)
    await store.setHeldForNextMonth(id: id, held: true)
    await store.setHeldForNextMonth(id: id, held: false)
    await store.deleteIncomeExpectation(id: id)

    let after = await store.month
    let afterTotals = (
      EnvelopeMath.totalPlanned(after),
      EnvelopeMath.totalSpentIncludingUnassigned(after, transactions: await store.transactions))
    // Expectation CRUD only moves the derived income scalar (back to zero
    // after the delete); assigned planned + historical spent are untouched.
    XCTAssertEqual(afterTotals.0, beforeTotals.0)
    XCTAssertEqual(afterTotals.1, beforeTotals.1)
    XCTAssertEqual(after.plannedIncome, 0)
  }

  func testIncomeGroupActivityIsNotSpending() async throws {    // "Income" (any case) marks the group: received money never inflates
    // Spent and never trips the overspent/cover warning.
    XCTAssertTrue(CategoryGroup(name: "Income").isIncomeGroup)
    XCTAssertTrue(CategoryGroup(name: "  income ").isIncomeGroup)
    XCTAssertFalse(CategoryGroup(name: "Everyday").isIncomeGroup)

    let payID = UUID()
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 0,
      groups: [
        CategoryGroup(
          name: "Income", categories: [BudgetCategory(id: payID, name: "Paycheck")]),
        CategoryGroup(
          name: "Everyday",
          categories: [BudgetCategory(id: foodID, name: "Groceries", planned: 50_000)]),
      ])
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    await store.addTransaction(BudgetTransaction(
      payee: "Work", categoryID: payID, amountCents: 900_000))
    await store.addTransaction(BudgetTransaction(
      payee: "Store", categoryID: foodID, amountCents: 5_000))

    let current = await store.month
    XCTAssertEqual(EnvelopeMath.totalSpent(current), 5_000)
    XCTAssertTrue(EnvelopeMath.overspentCategories(current).isEmpty)
    let summary = EnvelopeMath.totalSpentIncludingUnassigned(
      current, transactions: await store.transactions)
    XCTAssertEqual(summary, 5_000)
    // The paycheck category still shows its received activity for the
    // income lens (excluded from totals, visible in UI).
    let paycheckSpent = current.groups.flatMap(\.categories)
      .first(where: { $0.id == payID })?.spent
    XCTAssertEqual(paycheckSpent, 900_000)
  }

  // MARK: - Cubic PR #12 regressions

  func testExpenseCategoryCannotBackAnExpectation() async throws {
    // incomeMonth's Groceries category is in "Everyday", not "Income".
    let (month, payID, spendID) = incomeMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: month)

    // Expense categories refuse (store-level, not just the sheet).
    let bad = await store.addIncomeExpectation(
      name: "Groceries", incomeCategoryID: spendID, expectedAmount: 100)
    XCTAssertNil(bad)
    let good = await store.addIncomeExpectation(
      name: "Paycheck", incomeCategoryID: payID, expectedAmount: 100_000)
    XCTAssertNotNil(good)
    // Updates cannot move a row onto an expense category either.
    var rows = await store.liveExpectations
    var moved = try XCTUnwrap(rows.first)
    moved.incomeCategoryID = spendID
    await store.updateIncomeExpectation(moved)
    rows = await store.liveExpectations
    XCTAssertEqual(rows.first?.incomeCategoryID, payID)
    XCTAssertEqual(outbox.pending.count, 1, "only the create enqueued")
  }

  func testMigrationSkipsExpenseFallback() async throws {
    // A legacy scalar month with NO income group migrates nothing (cubic
    // PR #12: no arbitrary expense fallback) and keeps the scalar path.
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 75_000,
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [BudgetCategory(id: foodID, name: "Groceries", planned: 50_000)])])
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: month)
    let emptyLive = await store.liveExpectations
    XCTAssertTrue(emptyLive.isEmpty)
    let effective = await store.effectivePlannedIncome
    XCTAssertEqual(effective, 0, "no rows: scalar path untouched")
    let scalar = await store.month.plannedIncome
    XCTAssertEqual(scalar, 75_000)
    XCTAssertTrue(outbox.pending.isEmpty, "silent migration enqueues nothing")
  }

  func testFirstRowPreservesLegacyScalar() async throws {
    // Legacy scalar + no income category at load: nothing migrates. Once an
    // income category exists, the first line item migrates the scalar to
    // the canonical row (different amount / different category).
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 500_000,
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [BudgetCategory(id: foodID, name: "Groceries", planned: 50_000)])])
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: month)
    let preLive = await store.liveExpectations
    XCTAssertTrue(preLive.isEmpty)
    // Two income categories: the new row takes Bonus, the canonical
    // migration takes Paycheck — both visible, nothing discarded.
    let payOpt = await store.ensureIncomeCategory(named: "Paycheck")
    let pay = try XCTUnwrap(payOpt)
    let bonusOpt = await store.ensureIncomeCategory(named: "Bonus")
    let bonus = try XCTUnwrap(bonusOpt)
    _ = pay

    let first = await store.addIncomeExpectation(
      name: "Bonus", incomeCategoryID: bonus, expectedAmount: 100_000)
    XCTAssertNotNil(first)
    let live = await store.liveExpectations
    XCTAssertEqual(live.count, 2, "canonical legacy row + the new line item")
    let canonical = live.first(where: { $0.expectedAmount == 500_000 })
    XCTAssertNotNil(canonical, "legacy scalar migrated, not discarded")
    XCTAssertEqual(canonical?.incomeCategoryID, pay)
    let effective = await store.effectivePlannedIncome
    XCTAssertEqual(effective, 600_000)
    XCTAssertTrue(outbox.pending.contains(where: {
      if case .incomeExpectation = $0 { return true }
      return false
    }))
  }

  func testFirstRowAbsorbsMatchingScalar() async throws {
    // Same amount as the legacy scalar: the new row IS the scalar (no
    // duplicate canonical row).
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 100_000,
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [BudgetCategory(id: foodID, name: "Groceries", planned: 50_000)])])
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let payOpt = await store.ensureIncomeCategory(named: "Paycheck")
    let pay = try XCTUnwrap(payOpt)
    let first = await store.addIncomeExpectation(
      name: "My Paycheck", incomeCategoryID: pay, expectedAmount: 100_000)
    XCTAssertNotNil(first)
    let live = await store.liveExpectations
    XCTAssertEqual(live.count, 1)
    XCTAssertEqual(live.first?.name, "My Paycheck")
    let effective = await store.effectivePlannedIncome
    XCTAssertEqual(effective, 100_000)
  }

  func testSharedCategoryRejected() async throws {
    // One category backs one live row: a second row on the same category
    // refuses, and updates cannot steal an occupied link.
    let (month, payID, _) = incomeMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: month)
    let bonusID = await store.ensureIncomeCategory(named: "Bonus")
    let bonus = try XCTUnwrap(bonusID)
    let first = await store.addIncomeExpectation(
      name: "Paycheck", incomeCategoryID: payID, expectedAmount: 100_000)
    XCTAssertNotNil(first)
    let dupe = await store.addIncomeExpectation(
      name: "Second", incomeCategoryID: payID, expectedAmount: 50_000)
    XCTAssertNil(dupe, "occupied category refuses")
    let second = await store.addIncomeExpectation(
      name: "Bonus", incomeCategoryID: bonus, expectedAmount: 50_000)
    XCTAssertNotNil(second)
    var rows = await store.liveExpectations
    var steal = try XCTUnwrap(rows.first(where: { $0.id == second }))
    steal.incomeCategoryID = payID
    await store.updateIncomeExpectation(steal)
    rows = await store.liveExpectations
    XCTAssertEqual(
      rows.first(where: { $0.id == second })?.incomeCategoryID, bonus)
    // Two creates enqueued, plus the structure write from
    // `ensureIncomeCategory` (plan 11 announces new categories so the
    // linked expectation resolves on peers); refused ops added nothing.
    XCTAssertEqual(outbox.pending.count, 3)
  }

  func testRemoteMalformedRowsAreSkipped() async throws {
    let (month, payID, _) = incomeMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    var blank = IncomeExpectation(
      incomeCategoryID: payID, monthKey: "2026-12", name: "  ",
      expectedAmount: 100)
    await store.applyRemoteChange(monthKey: "2026-12", change: .incomeExpectation(blank))
    blank.expectedAmount = 0
    blank.name = "Zero"
    await store.applyRemoteChange(monthKey: "2026-12", change: .incomeExpectation(blank))
    let skippedLive = await store.liveExpectations
    XCTAssertTrue(skippedLive.isEmpty)
    let scalar = await store.month.plannedIncome
    XCTAssertEqual(scalar, 0, "skipped rows never touch derived income")
  }

  func testOutOfMonthDatesClampToNil() async throws {
    let (month, payID, _) = incomeMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    // 2026-11-11 on a 2026-12 row degrades to any-time-this-month.
    let outOfMonth = Date(timeIntervalSince1970: 1_794_355_200)
    let idOpt = await store.addIncomeExpectation(
      name: "Paycheck", incomeCategoryID: payID, expectedAmount: 100_000,
      expectedDate: outOfMonth)
    let id = try XCTUnwrap(idOpt)
    let rows = await store.liveExpectations
    XCTAssertNil(rows.first(where: { $0.id == id })?.expectedDate)
    // In-month dates survive, including via update (2026-12-15).
    var row = try XCTUnwrap(rows.first(where: { $0.id == id }))
    row.expectedDate = Date(timeIntervalSince1970: 1_797_292_800)
    await store.updateIncomeExpectation(row)
    let rows2 = await store.liveExpectations
    XCTAssertNotNil(rows2.first(where: { $0.id == id })?.expectedDate)
  }

  func testSameCategoryAbsorbsCanonical() async throws {
    // One income category, different amount: the explicit new input wins
    // the canonical id instead of stacking a duplicate link.
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 500_000,
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [BudgetCategory(id: foodID, name: "Groceries", planned: 50_000)])])
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let absorbPayOpt = await store.ensureIncomeCategory(named: "Paycheck")
    let absorbPay = try XCTUnwrap(absorbPayOpt)
    let first = await store.addIncomeExpectation(
      name: "Paycheck", incomeCategoryID: absorbPay, expectedAmount: 100_000)
    XCTAssertNotNil(first)
    let live = await store.liveExpectations
    XCTAssertEqual(live.count, 1)
    XCTAssertEqual(live.first?.expectedAmount, 100_000)
    let effective = await store.effectivePlannedIncome
    XCTAssertEqual(effective, 100_000)
  }
}
