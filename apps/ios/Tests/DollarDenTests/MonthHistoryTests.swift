import CryptoKit
import Foundation
import Security
import XCTest

@testable import DollarDen

/// Plan 10 phases 1–4: multi-month history, rollover drafts, close/reopen,
/// month envelope sync. Coordinator over per-month snapshots; blind sync
/// stays blind (descriptors ride the opaque `month` envelope).
final class MonthHistoryTests: XCTestCase {
  // MARK: - Harness

  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }

  private func seedMonth(
    dir: URL, monthKey: String, month: BudgetMonth? = nil,
    transactions: [BudgetTransaction] = []
  ) throws {
    try JSONEncoder().encode(
      Snap(month: month ?? BudgetMonth(monthKey: monthKey), transactions: transactions)
    ).write(
      to: dir.appendingPathComponent("budget-\(monthKey).json"), options: .atomic)
  }

  private func makeMonthStore(dir: URL) async -> (MonthStore, OutboxStore, SyncEngine) {
    let outbox = OutboxStore(directory: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)
    let store = await MonthStore(directory: dir, outbox: outbox, engine: engine)
    return (store, outbox, engine)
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

  private func sealPayload(
    engine: SyncEngine, payload: SyncEngine.V2Payload, id: UUID,
    updatedAt: String, envelopeEntity: String = SyncEntity.legacyOutbox,
    deleted: Bool = false, hash: String, householdId: String, kid: String
  ) async throws -> SyncClient.E2EEnvelope {
    let key = try await engine.v2FileKey(householdId: householdId)
    let plaintext = try JSONEncoder().encode(payload)
    let (nonceB64, ctB64) = try SyncEngine.sealOnePlaintext(plaintext, key: key)
    return SyncClient.E2EEnvelope(
      kid: kid, householdHash: hash, id: id.uuidString,
      entity: envelopeEntity, updatedAt: updatedAt,
      deviceId: UUID().uuidString, deleted: deleted,
      nonce: nonceB64, ciphertext: ctB64)
  }

  private func iso(_ interval: TimeInterval) -> String {
    SyncEngine.v2ISO.string(from: Date(timeIntervalSince1970: interval))
  }

  private func spendMonth(key: String = "2026-12") -> (BudgetMonth, UUID, UUID) {
    let foodID = UUID()
    let funID = UUID()
    let month = BudgetMonth(
      monthKey: key,
      groups: [CategoryGroup(
        name: "G",
        categories: [
          BudgetCategory(id: foodID, name: "Food", planned: 50_000, spent: 12_000, carryover: true),
          BudgetCategory(id: funID, name: "Fun", planned: 20_000, spent: 5_000),
        ])])
    return (month, foodID, funID)
  }

  // MARK: - Coordinator: open cold/warm/missing, LRU, corrupt ledger

  func testOpenColdWarmMissingAndLRU() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, _, _) = spendMonth()
    try seedMonth(dir: dir, monthKey: "2026-12", month: month)
    let (coordinator, _, _) = await makeMonthStore(dir: dir)

    let cold = try await coordinator.open("2026-12")
    let coldKey = await cold.month.monthKey
    XCTAssertEqual(coldKey, "2026-12")
    let warm = try await coordinator.open("2026-12")
    XCTAssertTrue(warm === cold, "warm open returns the cached snapshot")
    let cachedOnce = await coordinator.cachedMonthKeys
    XCTAssertEqual(cachedOnce, ["2026-12"])

    // Missing months materialize empty (never fabricated with zeros).
    let fresh = try await coordinator.open("2027-03")
    let freshGroups = await fresh.month.groups
    XCTAssertTrue(freshGroups.isEmpty)
    let freshDescriptor = await coordinator.descriptor(for: "2027-03")
    XCTAssertEqual(freshDescriptor?.state, .open)

    // LRU cap: 8 opens keep the 6 most recent.
    for m in ["2026-10", "2026-11", "2027-01", "2027-02", "2027-04", "2027-05", "2027-06"] {
      _ = try await coordinator.open(m)
    }
    let cached = await coordinator.cachedMonthKeys
    XCTAssertEqual(cached.count, MonthStore.cacheCap)
    XCTAssertFalse(cached.contains("2026-12"))
    XCTAssertFalse(cached.contains("2027-03"))
    XCTAssertEqual(cached.last, "2027-06")
  }

  func testCorruptLedgerMovesAside() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try "not json".write(
      to: dir.appendingPathComponent("months.json"), atomically: true, encoding: .utf8)
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    let descriptors = await coordinator.descriptors
    XCTAssertTrue(descriptors.isEmpty)
    let error = await coordinator.lastLoadError
    XCTAssertNotNil(error)
  }

  func testMonthKeysArithmetic() {
    XCTAssertEqual(MonthKeys.next("2026-12"), "2027-01")
    XCTAssertEqual(MonthKeys.previous("2027-01"), "2026-12")
    XCTAssertNil(MonthKeys.next("bogus"))
    XCTAssertNil(MonthKeys.previous("2026"))
  }

  // MARK: - Rollover: preview, draft, confirm, idempotence

  private func seedIncomeMonth(dir: URL) async throws -> (MonthStore, UUID, UUID) {
    let (month, foodID, funID) = spendMonth()
    try seedMonth(dir: dir, monthKey: "2026-12", month: month)
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    // Income group with one held + one released expectation.
    _ = try await coordinator.edit("2026-12") { store in
      let incomeID = store.ensureIncomeCategory(named: "Paycheck")!
      let heldID = store.ensureIncomeCategory(named: "Bonus")!
      _ = store.addIncomeExpectation(
        name: "Paycheck", incomeCategoryID: incomeID, expectedAmount: 300_000)
      let bonusID = store.addIncomeExpectation(
        name: "Bonus", incomeCategoryID: heldID, expectedAmount: 50_000)!
      store.setHeldForNextMonth(id: bonusID, held: true)
      store.setFundState(categoryID: foodID, isFund: true, targetAmount: 100_000)
    }
    return (coordinator, foodID, funID)
  }

  func testRolloverPreviewDraftConfirm() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (coordinator, foodID, _) = try await seedIncomeMonth(dir: dir)

    let preview = try await coordinator.previewRollover(from: "2026-12")
    let previewUnwrapped = try XCTUnwrap(preview)
    XCTAssertEqual(previewUnwrapped.newMonthKey, "2027-01")
    // Food carries max(0, 50000-12000); Fun is not a carryover category.
    XCTAssertEqual(previewUnwrapped.carried.count, 1)
    XCTAssertEqual(previewUnwrapped.carried.first?.categoryID, foodID)
    XCTAssertEqual(previewUnwrapped.carriedTotal, 38_000)
    XCTAssertEqual(previewUnwrapped.heldIncomeTotal, 50_000)
    XCTAssertEqual(previewUnwrapped.newPlannedIncome, 350_000)

    let draft = try await coordinator.createNextMonth(from: "2026-12")
    let draftKey = await draft.month.monthKey
    XCTAssertEqual(draftKey, "2027-01")
    let draftDescriptor = await coordinator.descriptor(for: "2027-01")
    XCTAssertEqual(draftDescriptor?.state, .draft)
    XCTAssertEqual(draftDescriptor?.rolloverFrom, "2026-12")
    // Structure cloned, actuals zeroed, carryover applied once.
    let draftFood = await draft.month.groups.flatMap(\.categories).first(where: { $0.id == foodID })!
    XCTAssertEqual(draftFood.planned, 88_000)
    XCTAssertEqual(draftFood.spent, 0)
    XCTAssertTrue(draftFood.carryover)
    // Holds released into the new month's available.
    let draftIncome = await draft.month.plannedIncome
    XCTAssertEqual(draftIncome, 350_000)
    let draftExpectations = await draft.liveExpectations
    XCTAssertEqual(draftExpectations.count, 2)
    XCTAssertTrue(draftExpectations.allSatisfy { $0.monthKey == "2027-01" && !$0.heldForNextMonth })
    // Fund flags clone; assignments do not carry (month-local locations).
    let draftFunds = await draft.liveFunds
    XCTAssertEqual(draftFunds.count, 1)
    let draftAssigned = await draft.unassignedFunds
    XCTAssertEqual(draftAssigned.count, 1)
    // Drafts stay editable (adjust before confirm).
    _ = try await coordinator.edit("2027-01") { store in
      store.addTransaction(BudgetTransaction(payee: "Draft tweak", amountCents: 100))
    }
    // Idempotent: the second creator converges onto the existing draft.
    let again = try await coordinator.createNextMonth(from: "2026-12")
    XCTAssertTrue(again === draft)
    let drafts = await coordinator.descriptors.filter { $0.monthKey == "2027-01" }
    XCTAssertEqual(drafts.count, 1)

    try await coordinator.confirmDraft("2027-01")
    let confirmed = await coordinator.descriptor(for: "2027-01")
    XCTAssertEqual(confirmed?.state, .open)
  }

  func testDraftAnnouncesStructureForPeerOpen() async throws {
    // P1-3: the draft-creation batch carries a `.structure` page for the
    // draft month, so a peer opening it converges without a later edit.
    let dirA = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dirA) }
    let dirB = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dirB) }
    let (month, foodID, _) = spendMonth()
    try seedMonth(dir: dirA, monthKey: "2026-12", month: month)
    let (coordA, outboxA, _) = await makeMonthStore(dir: dirA)
    _ = try await coordA.edit("2026-12") { store in
      let incomeID = store.ensureIncomeCategory(named: "Paycheck")!
      _ = store.addIncomeExpectation(
        name: "Paycheck", incomeCategoryID: incomeID, expectedAmount: 300_000)
      store.setFundState(categoryID: foodID, isFund: true)
    }
    let draftA = try await coordA.createNextMonth(from: "2026-12")

    // The regression: the batch used to carry the descriptor + rows but no
    // `.structure` page, so the peer opened an empty plan until an edit.
    let draftWrites = outboxA.entries.filter { $0.monthKey == "2027-01" }
    XCTAssertTrue(
      draftWrites.contains(where: {
        if case .structure = $0.change { return true }
        return false
      }),
      "draft creation must announce a .structure payload for the draft month")

    // Peer B opens the draft cold and applies A's draft-month batch (the
    // same pages a sync pull would deliver): structure converges with no
    // later edit on either side.
    let (_, outboxB, _) = await makeMonthStore(dir: dirB)
    let draftB = await BudgetStore(monthKey: "2027-01", directory: dirB, outbox: outboxB)
    let batch = draftWrites.map { ($0.monthKey ?? "2027-01", $0.change) }
    _ = try await draftB.applyRemoteBatch(batch, monthKey: "2027-01")
    let groupsA = await draftA.month.groups
    let groupsB = await draftB.month.groups
    XCTAssertEqual(groupsB, groupsA)
    let incomeA = await draftA.month.plannedIncome
    let incomeB = await draftB.month.plannedIncome
    XCTAssertEqual(incomeB, incomeA)
    XCTAssertEqual(incomeB, 300_000)
    let fundsB = await draftB.liveFunds
    XCTAssertEqual(fundsB.count, 1)
  }

  func testRolloverPreservesHiddenFlag() async throws {
    // Hidden is a visibility preference, not a balance (P1-3): rollover
    // clones carry it so hidden rows stay hidden next month.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (coordinator, foodID, _) = try await seedIncomeMonth(dir: dir)
    _ = try await coordinator.edit("2026-12") { store in
      store.setCategoryHidden(id: foodID, hidden: true)
    }
    let draft = try await coordinator.createNextMonth(from: "2026-12")
    let draftFood = await draft.month.groups.flatMap(\.categories)
      .first(where: { $0.id == foodID })!
    XCTAssertTrue(draftFood.isHidden)
    XCTAssertEqual(draftFood.spent, 0)
  }

  func testCreateNextMonthMalformedSourceThrows() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    do {
      _ = try await coordinator.createNextMonth(from: "bogus")
      XCTFail("malformed source must throw")
    } catch let error as MonthEditError {
      XCTAssertEqual(error, .unknownMonth(monthKey: "bogus"))
    }
  }

  // MARK: - Close / reopen gateway

  func testCloseRejectsEditsReopenRestores() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, _, _) = spendMonth()
    try seedMonth(dir: dir, monthKey: "2026-12", month: month)
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    _ = try await coordinator.open("2026-12")

    try await coordinator.close("2026-12")
    let closed = await coordinator.descriptor(for: "2026-12")
    XCTAssertEqual(closed?.state, .closed)
    XCTAssertNotNil(closed?.closedAt)
    let store = try await coordinator.open("2026-12")
    let closedFlag = await store.isClosed
    XCTAssertTrue(closedFlag)
    do {
      _ = try await coordinator.edit("2026-12") { store in
        store.addTransaction(BudgetTransaction(payee: "Late", amountCents: 10))
      }
      XCTFail("closed month must reject edits")
    } catch let error as MonthEditError {
      XCTAssertEqual(error, .monthClosed(monthKey: "2026-12"))
    }
    // Unknown months also reject-close with a typed error.
    do {
      try await coordinator.close("2099-01")
      XCTFail("unknown month must throw")
    } catch let error as MonthEditError {
      XCTAssertEqual(error, .unknownMonth(monthKey: "2099-01"))
    }
    try await coordinator.reopen("2026-12", by: "device-1")
    let reopened = await coordinator.descriptor(for: "2026-12")
    XCTAssertEqual(reopened?.state, .open)
    XCTAssertEqual(reopened?.reopenedBy, "device-1")
    XCTAssertNotNil(reopened?.reopenedAt)
    _ = try await coordinator.edit("2026-12") { store in
      store.addTransaction(BudgetTransaction(payee: "After reopen", amountCents: 10))
    }
    let count = await store.transactions.count
    XCTAssertEqual(count, 1)
  }

  func testCloseVsEditRaceKeepsClose() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    try seedMonth(dir: dir, monthKey: "2026-12", month: month)
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    let tx = BudgetTransaction(
      payee: "Race", categoryID: foodID, amountCents: 100, updatedAt: Date())
    _ = try await coordinator.edit("2026-12") { store in
      store.addTransaction(tx)
    }
    try await coordinator.close("2026-12")
    // Remote month-scoped writes no-op into a closed month (plan 11 P0-2):
    // the data does NOT converge while closed (the engine parks these
    // envelopes in the deferred queue for a later reopen), the descriptor
    // stays closed, and the gateway still rejects.
    let store = try await coordinator.open("2026-12")
    var newer = tx
    newer.amountCents = 200
    newer.updatedAt = Date().addingTimeInterval(60)
    try await store.applyRemoteBatch(
      [("2026-12", .transaction(newer))], monthKey: "2026-12")
    let raceTxs = await store.transactions
    let kept = try XCTUnwrap(raceTxs.first(where: { $0.id == tx.id }))
    XCTAssertEqual(kept.amountCents, 100)
    let descriptor = await coordinator.descriptor(for: "2026-12")
    XCTAssertEqual(descriptor?.state, .closed)
    do {
      _ = try await coordinator.edit("2026-12") { $0.addTransaction(
        BudgetTransaction(payee: "Nope", amountCents: 1)) }
      XCTFail("closed month must reject edits")
    } catch let error as MonthEditError {
      XCTAssertEqual(error, .monthClosed(monthKey: "2026-12"))
    }
    // After reopen the parked write applies cleanly (nothing lost).
    try await coordinator.reopen("2026-12", by: "device-1")
    try await store.applyRemoteBatch(
      [("2026-12", .transaction(newer))], monthKey: "2026-12")
    let reopenedTxs = await store.transactions
    let converged = try XCTUnwrap(reopenedTxs.first(where: { $0.id == tx.id }))
    XCTAssertEqual(converged.amountCents, 200)
    // A stale remote version never resurrects through the tombstone path
    // either: delete holds against older-or-equal live versions.
  }

  // MARK: - Deferred replay idempotence

  func testDeferredReplayIsIdempotent() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    try seedMonth(dir: dir, monthKey: "2026-12", month: month)
    let (coordinator, _, engine) = await makeMonthStore(dir: dir)
    // Park three payloads for a month that does not exist yet.
    let payloads = (0..<3).map { i in
      SyncEngine.V2Payload(
        monthKey: "2027-02",
        change: .transaction(BudgetTransaction(
          payee: "Deferred \(i)", categoryID: foodID, amountCents: 100 * (i + 1))))
    }
    try SyncEngine.writeDeferredFile(payloads, monthKey: "2027-02", directory: dir)
    let store = try await coordinator.open("2027-02")
    let firstCount = await store.transactions.count
    XCTAssertEqual(firstCount, 3)
    // Replay the same file again: LWW ties skip (0 newly-applied), no duplicates.
    try SyncEngine.writeDeferredFile(payloads, monthKey: "2027-02", directory: dir)
    let store2 = try await coordinator.open("2027-02")
    let replayed = try await engine.replayDeferred(monthKey: "2027-02", store: store2)
    XCTAssertEqual(replayed, 0, "re-delivered rows tie-skip: newly-applied is zero (P2-1/P3-5)")
    let secondCount = await store2.transactions.count
    XCTAssertEqual(secondCount, 3)
  }

  // MARK: - Creation-race convergence across devices

  func testCreationRaceConverges() async throws {
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (month, foodID, _) = spendMonth()
    try seedMonth(dir: dirA, monthKey: "2026-12", month: month)
    try seedMonth(dir: dirB, monthKey: "2026-12", month: month)
    let (coordA, _, _) = await makeMonthStore(dir: dirA)
    let (coordB, _, _) = await makeMonthStore(dir: dirB)
    // Same source state on both sides (fund flag set on both so the
    // forced-carryover bit matches).
    for coord in [coordA, coordB] {
      _ = try await coord.edit("2026-12") { store in
        store.setFundState(categoryID: foodID, isFund: true)
      }
    }
    let draftA = try await coordA.createNextMonth(from: "2026-12")
    let draftB = try await coordB.createNextMonth(from: "2026-12")
    // Byte-identical structure without traffic (deterministic ids).
    let groupsA = await draftA.month.groups
    let groupsB = await draftB.month.groups
    XCTAssertEqual(groupsA, groupsB)
    let expA = await draftA.liveExpectations
    let expB = await draftB.liveExpectations
    XCTAssertEqual(expA.map(\.id), expB.map(\.id))
    // Descriptor exchange converges to one descriptor, no dup groups.
    let descA = await coordA.descriptor(for: "2027-01")!
    let descB = await coordB.descriptor(for: "2027-01")!
    try await coordA.applyMonthBatch([(nil, .month(descB))])
    try await coordB.applyMonthBatch([(nil, .month(descA))])
    let descsA = await coordA.descriptors.filter { $0.monthKey == "2027-01" }
    let descsB = await coordB.descriptors.filter { $0.monthKey == "2027-01" }
    XCTAssertEqual(descsA.count, 1)
    XCTAssertEqual(descsB.count, 1)
    let reopenedA = try await coordA.open("2027-01")
    let groupsAfter = await reopenedA.month.groups
    XCTAssertEqual(groupsAfter.count, groupsA.count)
  }

  // MARK: - Month envelope: LWW + closed-wins-on-tie

  func testMonthEnvelopeLWWAndClosedWins() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    let base = MonthDescriptor(monthKey: "2026-12", state: .open, updatedAt: Date(timeIntervalSince1970: 1000))
    try await coordinator.applyMonthBatch([(nil, .month(base))])
    // Older loses.
    let older = MonthDescriptor(monthKey: "2026-12", state: .closed, updatedAt: Date(timeIntervalSince1970: 500))
    try await coordinator.applyMonthBatch([(nil, .month(older))])
    let kept = await coordinator.descriptor(for: "2026-12")
    XCTAssertEqual(kept?.state, .open)
    // Tie: closed wins over open (closes are never lost).
    let tieClosed = MonthDescriptor(
      monthKey: "2026-12", state: .closed, updatedAt: Date(timeIntervalSince1970: 1000))
    try await coordinator.applyMonthBatch([(nil, .month(tieClosed))])
    let closed = await coordinator.descriptor(for: "2026-12")
    XCTAssertEqual(closed?.state, .closed)
    // Tie the other way: stored closed beats incoming open.
    let tieOpen = MonthDescriptor(monthKey: "2026-12", state: .open, updatedAt: Date(timeIntervalSince1970: 1000))
    try await coordinator.applyMonthBatch([(nil, .month(tieOpen))])
    let still = await coordinator.descriptor(for: "2026-12")
    XCTAssertEqual(still?.state, .closed)
    // Newer reopens (audit travels in-row).
    var reopened = tieOpen
    reopened.updatedAt = Date(timeIntervalSince1970: 2000)
    reopened.reopenedBy = "device-9"
    try await coordinator.applyMonthBatch([(nil, .month(reopened))])
    let live = await coordinator.descriptor(for: "2026-12")
    XCTAssertEqual(live?.state, .open)
    XCTAssertEqual(live?.reopenedBy, "device-9")
    // Versions recorded per month.
    let versions = await coordinator.monthVersions
    XCTAssertNotNil(versions["2026-12"])
  }

  // MARK: - Σ-spent invariant + carryover fuzz

  /// Web-parity shape: Σ all months' spent == Σ all transactions, and
  /// carryover applies exactly once per rollover (no double-count).
  func testSpentInvariantAndCarryoverFuzz() async throws {
    struct LCG {
      var state: UInt64
      mutating func next(_ upper: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_041_449_549_311
        return Int((state >> 33) % UInt64(max(upper, 1)))
      }
    }
    var rng = LCG(state: 0x12345678)
    for round in 0..<10 {
      let dir = try makeTempDir()
      defer { try? FileManager.default.removeItem(at: dir) }
      let (month, foodID, funID) = spendMonth()
      try seedMonth(dir: dir, monthKey: "2026-12", month: month)
      let (coordinator, _, _) = await makeMonthStore(dir: dir)
      // Baseline: the seed carries historical spent with no backing rows
      // (pre-existing ledger), so the invariant tracks DELTAS.
      let seedStore = try await coordinator.open("2026-12")
      let seedSpent = EnvelopeMath.totalSpentIncludingUnassigned(
        await seedStore.month, transactions: await seedStore.transactions)
      // Random activity: transactions + random holds + fund flags.
      let txCount = 5 + rng.next(10)
      for i in 0..<txCount {
        let cat = [foodID, funID, nil][rng.next(3)]
        let cents = 100 + rng.next(5000)
        _ = try await coordinator.edit("2026-12") { store in
          store.addTransaction(BudgetTransaction(
            payee: "R\(round)-\(i)", categoryID: cat, amountCents: cents,
            cleared: rng.next(2) == 0))
        }
      }
      let incomeID = try await coordinator.edit("2026-12") { store -> UUID in
        store.ensureIncomeCategory(named: "Paycheck")!
      }
      let expID = try await coordinator.edit("2026-12") { store -> UUID in
        store.addIncomeExpectation(
          name: "Pay", incomeCategoryID: incomeID, expectedAmount: 100_000)!
      }
      if rng.next(2) == 0 {
        _ = try await coordinator.edit("2026-12") { store in
          store.setHeldForNextMonth(id: expID, held: true)
        }
      }
      // Roll twice: the second create converges (no double-apply).
      _ = try await coordinator.createNextMonth(from: "2026-12")
      let draft = try await coordinator.createNextMonth(from: "2026-12")
      let draftFood = await draft.month.groups.flatMap(\.categories)
        .first(where: { $0.id == foodID })!
      let sourceStore = try await coordinator.open("2026-12")
      let sourceFood = await sourceStore.month.groups.flatMap(\.categories)
        .first(where: { $0.id == foodID })!
      XCTAssertEqual(
        draftFood.planned, sourceFood.planned + max(0, sourceFood.planned - sourceFood.spent),
        "round \(round): carryover applies exactly once")
      let nonzeroSpent = await draft.month.groups.flatMap(\.categories).filter { $0.spent != 0 }.count
      XCTAssertEqual(nonzeroSpent, 0)
      // Invariant: Σ months' spent (incl. unassigned) == seed baseline + Σ transactions.
      var totalSpent = 0
      var totalTx = 0
      for key in ["2026-12", "2027-01"] {
        let store = try await coordinator.open(key)
        totalSpent += EnvelopeMath.totalSpentIncludingUnassigned(
          await store.month, transactions: await store.transactions)
        totalTx += await store.transactions.reduce(0) { $0 + $1.amountCents }
      }
      XCTAssertEqual(totalSpent, seedSpent + totalTx, "round \(round)")
    }
  }

  // MARK: - Per-month activity independence

  func testPerMonthActivityIndependent() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    // Deferred payloads for two months; open only A first.
    for key in ["2026-12", "2027-01"] {
      let payloads = [SyncEngine.V2Payload(
        monthKey: key,
        change: .transaction(BudgetTransaction(payee: "P-\(key)", amountCents: 100)))]
      try SyncEngine.writeDeferredFile(payloads, monthKey: key, directory: dir)
    }
    _ = try await coordinator.open("2026-12")
    let activityA = await coordinator.monthActivity
    XCTAssertNotNil(activityA["2026-12"])
    XCTAssertNil(activityA["2027-01"], "pages for A never touch B")
    _ = try await coordinator.open("2027-01")
    let activityB = await coordinator.monthActivity
    XCTAssertNotNil(activityB["2027-01"])
  }

  // MARK: - Multi-store page application (live envelopes)

  func testMultiStorePageApplication() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = (stashDevice().0, stashDevice().1)
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }
    let dir1 = try makeTempDir()
    let dir2 = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dir1)
      try? FileManager.default.removeItem(at: dir2)
    }
    // Device 1: two months with one transaction each.
    let (coord1, outbox1, engine1) = await makeMonthStore(dir: dir1)
    _ = try await coord1.edit("2026-12") { store in
      store.addTransaction(BudgetTransaction(payee: "Dec tx", amountCents: 100))
    }
    _ = try await coord1.edit("2027-01") { store in
      store.addTransaction(BudgetTransaction(payee: "Jan tx", amountCents: 200))
    }
    let descriptor = await coord1.descriptor(for: "2027-01")!
    XCTAssertEqual(descriptor.state, .open)
    let envelopes = try await engine1.sealPendingEnvelopes(
      hash: hash, householdId: hid, kid: kid)
    XCTAssertFalse(envelopes.isEmpty)
    // Device 2 (fresh files): opens both months, applies the mixed page.
    let (coord2, _, engine2) = await makeMonthStore(dir: dir2)
    _ = try await coord2.open("2026-12")
    _ = try await coord2.open("2027-01")
    await coord2.registerSyncEntities(on: engine2)
    // A descriptor for a third month rides along so device 2 learns a
    // month it never opened (no file materialized until open).
    let learned = MonthDescriptor(monthKey: "2027-05", state: .draft, updatedAt: Date())
    let monthEnvelope = try await sealPayload(
      engine: engine1,
      payload: SyncEngine.V2Payload(monthKey: "", change: .month(learned)),
      id: UUID(), updatedAt: iso(2_000_000), hash: hash, householdId: hid, kid: kid)
    let applied = try await coord2.applyPageToCachedMonths(
      envelopes + [monthEnvelope], hash: hash, householdId: hid)
    XCTAssertGreaterThanOrEqual(applied, 2)
    let decStore = try await coord2.open("2026-12")
    let janStore = try await coord2.open("2027-01")
    let decTxs = await decStore.transactions
    let janTxs = await janStore.transactions
    XCTAssertEqual(decTxs.count, 1)
    XCTAssertEqual(decTxs.first?.payee, "Dec tx")
    XCTAssertEqual(janTxs.count, 1)
    XCTAssertEqual(janTxs.first?.payee, "Jan tx")
    let learnedState = await coord2.descriptor(for: "2027-05")?.state
    XCTAssertEqual(learnedState, .draft)
    XCTAssertFalse(FileManager.default.fileExists(
      atPath: dir2.appendingPathComponent("budget-2027-05.json").path))
    // Per-month activity recorded independently.
    let activity = await coord2.monthActivity
    XCTAssertNotNil(activity["2026-12"])
    XCTAssertNotNil(activity["2027-01"])
  }

  // MARK: - Review findings: P0 reopen clears warm snapshots

  func testRemoteReopenClearsWarmSnapshot() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, _, _) = spendMonth()
    try seedMonth(dir: dir, monthKey: "2026-12", month: month)
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    _ = try await coordinator.open("2026-12")
    try await coordinator.close("2026-12")
    let closedStore = try await coordinator.open("2026-12")
    let wasClosed = await closedStore.isClosed
    XCTAssertTrue(wasClosed)
    // Remote `open` row with a newer clock (gateway/snapshot disagreement):
    // the descriptor reopens AND the warm snapshot flag clears.
    var reopened = await coordinator.descriptor(for: "2026-12")!
    reopened.state = .open
    reopened.updatedAt = Date().addingTimeInterval(60)
    reopened.reopenedBy = "device-remote"
    reopened.reopenedAt = Date()
    try await coordinator.applyMonthBatch([(nil, .month(reopened))])
    let state = await coordinator.descriptor(for: "2026-12")?.state
    XCTAssertEqual(state, .open)
    let stillClosed = await closedStore.isClosed
    XCTAssertFalse(stillClosed, "P0-1: remote reopen must clear the warm snapshot's isClosed")
  }

  // MARK: - Review findings: P0 scalar rollover

  func testScalarOnlyRolloverKeepsIncome() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    // Scalar-only source, no Income group: no rows to clone, no category to
    // materialize into — the scalar itself must survive (not zero).
    try seedMonth(
      dir: dir, monthKey: "2026-12",
      month: BudgetMonth(monthKey: "2026-12", plannedIncome: 250_000))
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    let preview = try await coordinator.previewRollover(from: "2026-12")
    let previewIncome = try XCTUnwrap(preview).newPlannedIncome
    XCTAssertEqual(previewIncome, 250_000)
    let draft = try await coordinator.createNextMonth(from: "2026-12")
    let draftIncome = await draft.month.plannedIncome
    XCTAssertEqual(draftIncome, 250_000)
    let draftRows = await draft.liveExpectations
    XCTAssertTrue(draftRows.isEmpty, "no Income group: scalar path stays")
  }

  func testScalarRolloverMaterializesCanonicalRow() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    // Scalar-only source WITH an Income group: the draft synthesizes the
    // canonical row so the new month is row-consistent.
    let incomeCat = BudgetCategory(name: "Paycheck")
    try seedMonth(
      dir: dir, monthKey: "2026-12",
      month: BudgetMonth(
        monthKey: "2026-12", plannedIncome: 250_000,
        groups: [CategoryGroup(name: "Income", categories: [incomeCat])]))
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    let draft = try await coordinator.createNextMonth(from: "2026-12")
    let draftIncome = await draft.month.plannedIncome
    XCTAssertEqual(draftIncome, 250_000)
    let rows = await draft.liveExpectations
    XCTAssertEqual(rows.count, 1, "P0-2: scalar materializes as the canonical row")
    XCTAssertEqual(rows.first?.expectedAmount, 250_000)
  }

  func testScalarRolloverFuzz() async throws {
    // Scalar-only fuzz round: random spend + carryover flags must still
    // preserve the scalar and apply carryover exactly once.
    for _ in 0..<3 {
      let dir = try makeTempDir()
      defer { try? FileManager.default.removeItem(at: dir) }
      let (month, foodID, _) = spendMonth()
      var scalarMonth = month
      scalarMonth.plannedIncome = 400_000
      try seedMonth(dir: dir, monthKey: "2026-12", month: scalarMonth)
      let (coordinator, _, _) = await makeMonthStore(dir: dir)
      _ = try await coordinator.createNextMonth(from: "2026-12")
      let draft = try await coordinator.createNextMonth(from: "2026-12")
      let draftIncome = await draft.month.plannedIncome
      XCTAssertEqual(draftIncome, 400_000)
      let draftFood = await draft.month.groups.flatMap(\.categories)
        .first(where: { $0.id == foodID })!
      let source = try await coordinator.open("2026-12")
      let sourceFood = await source.month.groups.flatMap(\.categories)
        .first(where: { $0.id == foodID })!
      XCTAssertEqual(
        draftFood.planned, sourceFood.planned + max(0, sourceFood.planned - sourceFood.spent))
    }
  }

  // MARK: - Review findings: P1 remote fund forces carryover

  func testRemoteFundRowForcesCarryover() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    // Fixture deliberately leaves carryover OFF: the remote fund flag alone
    // must flip it (vary from fixtures that pre-set carryover).
    let catID = UUID()
    try seedMonth(
      dir: dir, monthKey: "2026-12",
      month: BudgetMonth(
        monthKey: "2026-12",
        groups: [CategoryGroup(
          name: "G",
          categories: [BudgetCategory(id: catID, name: "Sinking", planned: 10_000)])]))
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    let store = try await coordinator.open("2026-12")
    let before = await store.month.groups.flatMap(\.categories).first(where: { $0.id == catID })!
    XCTAssertFalse(before.carryover)
    let remote = FundState(id: catID, isFund: true, targetAmount: 50_000, updatedAt: Date())
    try await store.applyRemoteBatch([("2026-12", .fund(remote))], monthKey: "2026-12")
    let after = await store.month.groups.flatMap(\.categories).first(where: { $0.id == catID })!
    XCTAssertTrue(after.carryover, "P1-1: winning live fund row forces carryover")
    // And the preview carries the leftover through rollover.
    let preview = try await coordinator.previewRollover(from: "2026-12")
    let carried = try XCTUnwrap(preview).carried
    XCTAssertEqual(carried.count, 1)
    XCTAssertEqual(carried.first?.categoryID, catID)
  }

  // MARK: - Review findings: P1 creation-race with independent rows

  func testCreationRaceConvergesIndependentExpectations() async throws {
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    // Same source structure (shared category ids) on both sides.
    let incomeCatID = UUID()
    let seedGroups = [
      CategoryGroup(name: "G", categories: [BudgetCategory(name: "Food")]),
      CategoryGroup(
        name: "Income", categories: [BudgetCategory(id: incomeCatID, name: "Paycheck")]),
    ]
    try seedMonth(
      dir: dirA, monthKey: "2026-12",
      month: BudgetMonth(monthKey: "2026-12", groups: seedGroups))
    try seedMonth(
      dir: dirB, monthKey: "2026-12",
      month: BudgetMonth(monthKey: "2026-12", groups: seedGroups))
    let (coordA, _, _) = await makeMonthStore(dir: dirA)
    let (coordB, _, _) = await makeMonthStore(dir: dirB)
    // Same-content expectations created INDEPENDENTLY (different row ids).
    for coord in [coordA, coordB] {
      _ = try await coord.edit("2026-12") { store in
        _ = store.addIncomeExpectation(
          name: "Paycheck", incomeCategoryID: incomeCatID, expectedAmount: 300_000)
      }
    }
    let draftA = try await coordA.createNextMonth(from: "2026-12")
    let draftB = try await coordB.createNextMonth(from: "2026-12")
    let idsA = await draftA.liveExpectations.map(\.id)
    let idsB = await draftB.liveExpectations.map(\.id)
    XCTAssertEqual(idsA, idsB, "P1-2: content-keyed clones converge without traffic")
    // Full exchange (descriptors + row data) still converges to one set.
    let descA = await coordA.descriptor(for: "2027-01")!
    let descB = await coordB.descriptor(for: "2027-01")!
    try await coordA.applyMonthBatch([(nil, .month(descB))])
    try await coordB.applyMonthBatch([(nil, .month(descA))])
    let expA = await draftA.liveExpectations
    let expB = await draftB.liveExpectations
    for row in expB {
      try await draftA.applyRemoteBatch(
        [("2027-01", .incomeExpectation(row))], monthKey: "2027-01")
    }
    for row in expA {
      try await draftB.applyRemoteBatch(
        [("2027-01", .incomeExpectation(row))], monthKey: "2027-01")
    }
    let finalA = await draftA.liveExpectations
    let finalB = await draftB.liveExpectations
    XCTAssertEqual(finalA, finalB)
    XCTAssertEqual(finalA.count, 1,
      "independently-created same-content rows merge to one set")
  }

  // MARK: - Review findings: P1 household fan-out

  func testTwoCachedMonthsSeeSamePostSyncPayeeLedger() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = (stashDevice().0, stashDevice().1)
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (coordinator, _, engine) = await makeMonthStore(dir: dir)
    _ = try await coordinator.open("2026-12")
    _ = try await coordinator.open("2027-01")
    await coordinator.registerSyncEntities(on: engine)
    let row = Payee(name: "Fanout Coffee", updatedAt: Date())
    let envelope = try await sealPayload(
      engine: engine,
      payload: SyncEngine.V2Payload(monthKey: "", change: .payee(row)),
      id: UUID(), updatedAt: iso(2_100_000), hash: hash, householdId: hid, kid: kid)
    _ = try await coordinator.applyPageToCachedMonths([envelope], hash: hash, householdId: hid)
    let decStore = try await coordinator.open("2026-12")
    let janStore = try await coordinator.open("2027-01")
    let decFound = await decStore.payee(id: row.id)
    XCTAssertNotNil(decFound, "P1-3: Dec cache sees the synced payee")
    let janFound = await janStore.payee(id: row.id)
    XCTAssertNotNil(janFound, "P1-3: Jan cache sees the same synced payee")
    let decPayees = await decStore.payees
    let janPayees = await janStore.payees
    XCTAssertEqual(decPayees, janPayees)
  }

  // MARK: - Review findings: P1 future-month navigation

  func testFutureMonthNavigationRoutesThroughRollover() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (coordinator, foodID, _) = try await seedIncomeMonth(dir: dir)
    let navigated = try await coordinator.openForNavigation("2027-01")
    let navKey = await navigated.month.monthKey
    XCTAssertEqual(navKey, "2027-01")
    let navState = await coordinator.descriptor(for: "2027-01")?.state
    XCTAssertEqual(navState, .draft,
      "P1-4: future navigation creates a draft, not an empty open month")
    let preview = try await coordinator.previewRollover(from: "2026-12")
    XCTAssertNotNil(preview, "the preview card is reachable from the real path")
    let draftFood = await navigated.month.groups.flatMap(\.categories)
      .first(where: { $0.id == foodID })!
    XCTAssertEqual(draftFood.planned, 88_000, "carryover applied through the navigation path")
    // Past unknowns still materialize empty.
    let past = try await coordinator.openForNavigation("2026-10")
    let pastKey = await past.month.monthKey
    XCTAssertEqual(pastKey, "2026-10")
    let pastState = await coordinator.descriptor(for: "2026-10")?.state
    XCTAssertEqual(pastState, .open)
  }

  // MARK: - Review findings: P1 monthKey validation

  func testMalformedLocalMonthKeyThrows() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    for bad in ["bogus", "../../etc/passwd", "2026-13", "2026-00", "2026-1", ""] {
      do {
        _ = try await coordinator.open(bad)
        XCTFail("malformed key must throw: \(bad)")
      } catch let error as MonthEditError {
        XCTAssertEqual(error, .unknownMonth(monthKey: bad))
      }
      let found = await coordinator.descriptor(for: bad)
      XCTAssertNil(found)
      XCTAssertFalse(FileManager.default.fileExists(
        atPath: dir.appendingPathComponent("budget-\(bad).json").path))
    }
  }

  func testHostileSyncedMonthKeySkipped() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    let hostile = MonthDescriptor(
      monthKey: "../../etc/passwd", state: .open, updatedAt: Date())
    let badMonth = MonthDescriptor(monthKey: "2026-13", state: .open, updatedAt: Date())
    try await coordinator.applyMonthBatch([(nil, .month(hostile)), (nil, .month(badMonth))])
    let foundHostile = await coordinator.descriptor(for: hostile.monthKey)
    XCTAssertNil(foundHostile)
    let foundBad = await coordinator.descriptor(for: badMonth.monthKey)
    XCTAssertNil(foundBad)
    let all = await coordinator.descriptors
    XCTAssertTrue(all.isEmpty)
    let versions = await coordinator.monthVersions
    XCTAssertTrue(versions.isEmpty)
  }

  func testMonthKeysRangeCheck() {
    XCTAssertNil(MonthKeys.next("2026-13"))
    XCTAssertNil(MonthKeys.previous("2026-00"))
    XCTAssertNil(MonthKeys.next("bogus"))
    XCTAssertNil(MonthKeys.previous("../../etc"))
    XCTAssertEqual(MonthKeys.next("2026-12"), "2027-01")
    XCTAssertEqual(MonthKeys.previous("2027-01"), "2026-12")
  }

  // MARK: - Review findings: P2 two-device round-trip

  func testTwoDeviceRoundTripCreateRollCloseReopen() async throws {
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (month, _, _) = spendMonth()
    // Same seed transaction id on both sides (offline devices starting from
    // the same synced state share row ids; independently-added rows would
    // legitimately differ by id).
    let seedTx = BudgetTransaction(payee: "Seed", amountCents: 100)
    try seedMonth(dir: dirA, monthKey: "2026-12", month: month, transactions: [seedTx])
    try seedMonth(dir: dirB, monthKey: "2026-12", month: month, transactions: [seedTx])
    let (coordA, _, _) = await makeMonthStore(dir: dirA)
    let (coordB, _, _) = await makeMonthStore(dir: dirB)
    // Create → roll on both offline devices, then exchange.
    let draftA = try await coordA.createNextMonth(from: "2026-12")
    let draftB = try await coordB.createNextMonth(from: "2026-12")
    let descForA = await coordB.descriptor(for: "2027-01")!
    try await coordA.applyMonthBatch([(nil, .month(descForA))])
    let descForB = await coordA.descriptor(for: "2027-01")!
    try await coordB.applyMonthBatch([(nil, .month(descForB))])
    let expB = await draftB.liveExpectations
    for row in expB {
      try await draftA.applyRemoteBatch(
        [("2027-01", .incomeExpectation(row))], monthKey: "2027-01")
    }
    let expA = await draftA.liveExpectations
    for row in expA {
      try await draftB.applyRemoteBatch(
        [("2027-01", .incomeExpectation(row))], monthKey: "2027-01")
    }
    let descsA = await coordA.descriptors.filter({ $0.monthKey == "2027-01" })
    XCTAssertEqual(descsA.count, 1)
    let descsB = await coordB.descriptors.filter({ $0.monthKey == "2027-01" })
    XCTAssertEqual(descsB.count, 1)
    let groupsA = await draftA.month.groups
    let groupsB = await draftB.month.groups
    XCTAssertEqual(groupsA, groupsB)
    // Close on A, sync to B (warm snapshot locks).
    try await coordA.close("2026-12")
    _ = try await coordB.open("2026-12")
    let closeRow = await coordA.descriptor(for: "2026-12")!
    try await coordB.applyMonthBatch([(nil, .month(closeRow))])
    let closedState = await coordB.descriptor(for: "2026-12")?.state
    XCTAssertEqual(closedState, .closed)
    let lockedB = try await coordB.open("2026-12")
    let lockedFlag = await lockedB.isClosed
    XCTAssertTrue(lockedFlag)
    // Reopen on A, sync to B (P0-1: warm flag clears, structures identical).
    try await Task.sleep(nanoseconds: 10_000_000)
    try await coordA.reopen("2026-12", by: "device-A")
    let reopenRow = await coordA.descriptor(for: "2026-12")!
    try await coordB.applyMonthBatch([(nil, .month(reopenRow))])
    let openState = await coordB.descriptor(for: "2026-12")?.state
    XCTAssertEqual(openState, .open)
    let reopenedB = try await coordB.open("2026-12")
    let reopenedFlag = await reopenedB.isClosed
    XCTAssertFalse(reopenedFlag)
    let storeA = try await coordA.open("2026-12")
    let storeB = try await coordB.open("2026-12")
    let storeGroupsA = await storeA.month.groups
    let storeGroupsB = await storeB.month.groups
    XCTAssertEqual(storeGroupsA, storeGroupsB)
    let txsA = await storeA.transactions
    let txsB = await storeB.transactions
    XCTAssertEqual(txsA, txsB)
  }

  // MARK: - Review findings: P3 edges

  func testCloseOnDraftConfirmReopenEdges() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    try seedMonth(dir: dir, monthKey: "2026-12", month: BudgetMonth(monthKey: "2026-12"))
    _ = try await coordinator.open("2026-12")
    _ = try await coordinator.createNextMonth(from: "2026-12")
    // Close on a draft (abandoned before confirm).
    try await coordinator.close("2027-01")
    let draftState = await coordinator.descriptor(for: "2027-01")?.state
    XCTAssertEqual(draftState, .closed)
    // Unknown confirm/reopen throw typed errors.
    do {
      try await coordinator.confirmDraft("2099-01")
      XCTFail("unknown confirm must throw")
    } catch let error as MonthEditError {
      XCTAssertEqual(error, .unknownMonth(monthKey: "2099-01"))
    }
    do {
      try await coordinator.reopen("2099-01", by: "d1")
      XCTFail("unknown reopen must throw")
    } catch let error as MonthEditError {
      XCTAssertEqual(error, .unknownMonth(monthKey: "2099-01"))
    }
    // Reopen on a non-closed month is a no-op (never throws).
    try await coordinator.reopen("2026-12", by: "d1")
    let openState = await coordinator.descriptor(for: "2026-12")?.state
    XCTAssertEqual(openState, .open)
    // Malformed preview source is nil (never a file).
    let badPreview = try await coordinator.previewRollover(from: "bogus")
    XCTAssertNil(badPreview)
    let badRange = try await coordinator.previewRollover(from: "2026-13")
    XCTAssertNil(badRange)
  }

  func testAutoDescriptorSeedsMonthVersion() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (coordinator, _, _) = await makeMonthStore(dir: dir)
    _ = try await coordinator.open("2026-12")
    let versions = await coordinator.monthVersions
    XCTAssertNotNil(versions["2026-12"],
      "P3-2: the auto-descriptor path seeds monthVersions like every other transition")
  }

  func testMonthDescriptorTolerantDecodeDefaultsDistantPast() throws {
    struct Partial: Decodable { var descriptor: MonthDescriptor }
    let json = #"{"descriptor":{"monthKey":"2026-12"}}"#.data(using: .utf8)!
    let decoded = try JSONDecoder().decode(Partial.self, from: json)
    XCTAssertEqual(
      decoded.descriptor.updatedAt, .distantPast,
      "P3-3: missing updatedAt defaults to .distantPast so real transitions win LWW")
  }
}
