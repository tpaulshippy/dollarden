import CryptoKit
import Foundation
import Security
import XCTest

@testable import DollarDen

/// Plan 06 phases 1–3: fund flags (force-carryover), the 1:1 fund→account
/// map, and the derived balancer (assigned/difference/worklist), plus blind
/// sync. Phase 4 (audit log) is an explicit follow-up.
final class FundsTests: XCTestCase {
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

  /// Groceries (60k planned) + Vacation (30k planned, 10k spent) + an
  /// account with a 100k starting balance.
  private func fundMonth() -> (BudgetMonth, UUID, UUID) {
    let vacationID = UUID()
    let groceriesID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [
          BudgetCategory(id: groceriesID, name: "Groceries", planned: 60_000),
          BudgetCategory(id: vacationID, name: "Vacation", planned: 30_000, spent: 10_000),
        ])])
    return (month, vacationID, groceriesID)
  }

  private func seedAccount(store: BudgetStore, nickname: String, starting: Int) async throws -> UUID {
    let idOpt = await store.addAccount(kind: .banking, nickname: nickname, startingBalance: starting)
    return try XCTUnwrap(idOpt)
  }

  // MARK: - Fund flag validation + carryover

  func testFundFlagValidation() async throws {
    let (month, vacationID, _) = fundMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: month)

    // Unknown categories and negative targets refuse (nothing enqueued).
    await store.setFundState(categoryID: UUID(), isFund: true, targetAmount: 100)
    await store.setFundState(categoryID: vacationID, isFund: true, targetAmount: -1)
    await store.setFundState(categoryID: vacationID, isFund: false)
    let v0 = await store.liveFunds
    XCTAssertTrue(v0.isEmpty)
    XCTAssertTrue(outbox.pending.isEmpty)

    // Flag with target/due/favorite.
    let due = Date(timeIntervalSince1970: 1_767_225_600)
    await store.setFundState(
      categoryID: vacationID, isFund: true, targetAmount: 90_000,
      dueDate: due, isFavorite: true)
    let live = await store.liveFunds
    XCTAssertEqual(live.count, 1)
    XCTAssertEqual(live.first?.state.targetAmount, 90_000)
    XCTAssertEqual(live.first?.state.dueDate, due)
    XCTAssertEqual(live.first?.state.isFavorite, true)
    // fundBalance is the derived leftover (planned − spent).
    let balance = await store.fundBalance(categoryID: vacationID)
    XCTAssertEqual(balance, 20_000)
    // Unknown categories have no balance.
    let unknownBalance = await store.fundBalance(categoryID: UUID())
    XCTAssertNil(unknownBalance)

    // No-op re-flag enqueues nothing.
    let base = outbox.pending.count
    await store.setFundState(
      categoryID: vacationID, isFund: true, targetAmount: 90_000,
      dueDate: due, isFavorite: true)
    XCTAssertEqual(outbox.pending.count, base)

    // Unmake keeps history (target/due/favorite preserved, marker stays).
    await store.setFundState(categoryID: vacationID, isFund: false)
    let v1 = await store.liveFunds
    XCTAssertTrue(v1.isEmpty)
    let rowOpt = await store.fundState(for: vacationID)
    let row = try XCTUnwrap(rowOpt)
    XCTAssertFalse(row.isFund)
    XCTAssertEqual(row.targetAmount, 90_000)
    XCTAssertEqual(row.isFavorite, true)
    let cats = await store.month.groups.flatMap(\.categories)
    XCTAssertTrue(cats.first(where: { $0.id == vacationID })?.carryover == true)

    // Re-flag revives the same row (1:1 by category id).
    await store.setFundState(categoryID: vacationID, isFund: true)
    let revived = await store.liveFunds
    XCTAssertEqual(revived.count, 1)
    XCTAssertEqual(revived.first?.state.id, vacationID)
  }

  func testLegacyMonthsHaveNoFunds() async throws {
    // Pre-06 snapshots (no fund keys) decode with empty rows — absence is
    // "not a fund", no migration, and unflagging is a no-op.
    let (month, vacationID, _) = fundMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: month)
    let v2 = await store.liveFunds
    XCTAssertTrue(v2.isEmpty)
    let v3 = await store.unassignedFunds
    XCTAssertTrue(v3.isEmpty)
    await store.setFundState(categoryID: vacationID, isFund: false)
    let v4 = await store.liveFunds
    XCTAssertTrue(v4.isEmpty)
    XCTAssertTrue(outbox.pending.isEmpty)
    let cats = await store.month.groups.flatMap(\.categories)
    XCTAssertTrue(cats.allSatisfy { !$0.carryover })
  }

  /// Live funds assigned to one account (async-filter is illegal, so loop).
  private func fundsAssignedTo(store: BudgetStore, accountID: UUID) async -> [UUID] {
    var out: [UUID] = []
    for entry in await store.liveFunds {
      if await store.assignedAccountID(for: entry.state.id) == accountID {
        out.append(entry.state.id)
      }
    }
    return out
  }

  // MARK: - Assignment map (1:1, atomic, worklist)

  func testAssignUnassignAtomicity() async throws {
    let (month, vacationID, groceriesID) = fundMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: month)
    await store.setFundState(categoryID: vacationID, isFund: true, targetAmount: 90_000)
    await store.setFundState(categoryID: groceriesID, isFund: true)
    let saveID = try await seedAccount(store: store, nickname: "Save", starting: 100_000)
    let spendID = try await seedAccount(store: store, nickname: "Spend", starting: 5_000)

    // One call assigns many: single batch (2 fund-assignment envelopes).
    let base = outbox.pending.count
    let changed = await store.setAssignedFunds(
      accountID: saveID, fundIDs: [vacationID, groceriesID, UUID()])
    XCTAssertTrue(changed)
    let batch = outbox.pending.count - base
    XCTAssertEqual(batch, 2, "one envelope per written mapping, one batch")
    let v5 = await store.assignedAccountID(for: vacationID)
    XCTAssertEqual(v5, saveID)

    // Re-pointing one fund to another account moves it (1:1 — single owner).
    let moved = await store.setAssignedFunds(accountID: spendID, fundIDs: [vacationID])
    XCTAssertTrue(moved)
    let v6 = await store.assignedAccountID(for: vacationID)
    XCTAssertEqual(v6, spendID)
    let saveFunds = await fundsAssignedTo(store: store, accountID: saveID)
    XCTAssertEqual(saveFunds, [groceriesID])

    // Unknown fund ids are skipped; closed/deleted accounts refuse.
    let kept = await store.setAssignedFunds(accountID: spendID, fundIDs: [UUID()])
    XCTAssertTrue(kept, "vacation unassigns (empty live set), unknown id skipped")
    let unassignedOwner = await store.assignedAccountID(for: vacationID)
    XCTAssertNil(unassignedOwner)
    let unassignedList = await store.unassignedFunds
    XCTAssertEqual(unassignedList.map(\.state.id), [vacationID], "groceries stays on Save")
    let refusedClosed = await store.setAssignedFunds(accountID: UUID(), fundIDs: [vacationID])
    XCTAssertFalse(refusedClosed)
    let refusedUnknown = await store.unassignFund(UUID())
    XCTAssertFalse(refusedUnknown)
  }

  func testCloseWithTransferMovesFundAssignments() async throws {
    // Close-with-transfer moves the closing account's fund assignments to
    // the receiver (plan 13 review P2-1): nothing strands, and the
    // receiver's balancer difference nets to zero.
    let (month, vacationID, _) = fundMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    await store.setFundState(categoryID: vacationID, isFund: true)
    // Vacation holds exactly its assigned money (20k leftover).
    let oldID = try await seedAccount(store: store, nickname: "Old", starting: 20_000)
    let newID = try await seedAccount(store: store, nickname: "New", starting: 0)
    let assigned = await store.setAssignedFunds(accountID: oldID, fundIDs: [vacationID])
    XCTAssertTrue(assigned)
    let preDiff = await store.difference(accountID: oldID)
    XCTAssertEqual(preDiff, 0)

    let closed = await store.closeAccount(id: oldID, receivingAccountID: newID)
    XCTAssertTrue(closed)
    let owner = await store.assignedAccountID(for: vacationID)
    XCTAssertEqual(owner, newID, "assignment follows the money to the receiver")
    let postDiff = await store.difference(accountID: newID)
    XCTAssertEqual(postDiff, 0, "receiver holds exactly its assigned funds")
    let newBalance = await store.currentBalance(accountID: newID)
    XCTAssertEqual(newBalance, 20_000)
    let oldBalance = await store.currentBalance(accountID: oldID)
    XCTAssertEqual(oldBalance, 0)
  }

  func testClosedAccountRefusesNewAssignments() async throws {
    let (month, vacationID, _) = fundMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    await store.setFundState(categoryID: vacationID, isFund: true)
    let saveID = try await seedAccount(store: store, nickname: "Save", starting: 0)
    let closed = await store.closeAccount(id: saveID)
    XCTAssertTrue(closed)
    let refused = await store.setAssignedFunds(accountID: saveID, fundIDs: [vacationID])
    XCTAssertFalse(refused)
    let closedOwner = await store.assignedAccountID(for: vacationID)
    XCTAssertNil(closedOwner)
  }

  func testDanglingMappingsFallBackToWorklist() async throws {
    let (month, vacationID, _) = fundMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    await store.setFundState(categoryID: vacationID, isFund: true)
    let saveID = try await seedAccount(store: store, nickname: "Save", starting: 100_000)
    _ = await store.setAssignedFunds(accountID: saveID, fundIDs: [vacationID])
    let v7 = await store.assignedAccountID(for: vacationID)
    XCTAssertEqual(v7, saveID)

    // Deleting the account (zero balance first) drops the card; the fund
    // returns to the worklist instead of stranding.
    await store.addTransaction(BudgetTransaction(
      payee: "Out", amountCents: 100_000, accountID: saveID))
    let closed = await store.closeAccount(id: saveID)
    XCTAssertTrue(closed)
    // Closed accounts with assignments still count (money is still there).
    let v8 = await store.assignedAccountID(for: vacationID)
    XCTAssertEqual(v8, saveID)
    // Hard-delete the mapping's target via a tombstoned account row
    // (fresh clock so LWW accepts it — ties keep the stored row).
    let tombOpt = await store.account(id: saveID)
    var tomb = try XCTUnwrap(tombOpt)
    tomb.tombstone = true
    tomb.updatedAt = Date().addingTimeInterval(60)
    await store.applyRemoteChange(monthKey: "2026-12", change: .account(tomb))
    let danglingOwner = await store.assignedAccountID(for: vacationID)
    XCTAssertNil(danglingOwner)
    let worklist = await store.unassignedFunds
    XCTAssertEqual(worklist.map(\.state.id), [vacationID])
  }

  // MARK: - Derived balancer

  func testBalancerMath() async throws {
    let (month, vacationID, groceriesID) = fundMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    await store.setFundState(categoryID: vacationID, isFund: true, targetAmount: 90_000)
    await store.setFundState(categoryID: groceriesID, isFund: true)
    let saveID = try await seedAccount(store: store, nickname: "Save", starting: 100_000)
    let spendID = try await seedAccount(store: store, nickname: "Spend", starting: 5_000)
    _ = await store.setAssignedFunds(accountID: saveID, fundIDs: [vacationID, groceriesID])

    // Vacation leftover 20k + groceries leftover 60k assigned to Save.
    let v9 = await store.assignedBalance(accountID: saveID)
    XCTAssertEqual(v9, 80_000)
    let v10 = await store.assignedBalance(accountID: spendID)
    XCTAssertEqual(v10, 0)
    // Difference = derived balance − assigned.
    let v11 = await store.difference(accountID: saveID)
    XCTAssertEqual(v11, 100_000 - 80_000)
    let unknownDiff = await store.difference(accountID: UUID())
    XCTAssertNil(unknownDiff)
    // Nothing unassigned → empty worklist.
    let v12 = await store.unassignedFunds
    XCTAssertTrue(v12.isEmpty)
    // Both accounts get cards.
    let cards = await store.balancerAccounts.map(\.id)
    XCTAssertTrue(cards.contains(saveID))
    XCTAssertTrue(cards.contains(spendID))
  }

  // MARK: - Fuzz invariant: every fund counted 0× or 1×

  private struct LCG {
    var state: UInt64
    mutating func next(_ upper: Int) -> Int {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_041_449_549_311
      return Int((state >> 33) % UInt64(max(upper, 1)))
    }
  }

  func testFuzzAssignUnassignPreservesInvariant() async throws {
    let foodA = UUID(), foodB = UUID(), foodC = UUID(), foodD = UUID(), foodE = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "G",
        categories: [
          BudgetCategory(id: foodA, name: "A", planned: 10_000, spent: 1_000),
          BudgetCategory(id: foodB, name: "B", planned: 20_000, spent: 2_000),
          BudgetCategory(id: foodC, name: "C", planned: 30_000, spent: 3_000),
          BudgetCategory(id: foodD, name: "D", planned: 40_000, spent: 4_000),
          BudgetCategory(id: foodE, name: "E", planned: 50_000, spent: 5_000),
        ])])
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let fundIDs = [foodA, foodB, foodC, foodD, foodE]
    for id in fundIDs {
      await store.setFundState(categoryID: id, isFund: true)
    }
    var rng = LCG(state: 0x1234_5678_9ABC_DEF0)
    let acctIDs = [
      try await seedAccount(store: store, nickname: "A1", starting: 10_000),
      try await seedAccount(store: store, nickname: "A2", starting: 20_000),
      try await seedAccount(store: store, nickname: "A3", starting: 30_000),
    ]
    for _ in 0..<200 {
      let op = rng.next(3)
      let fund = fundIDs[rng.next(fundIDs.count)]
      let acct = acctIDs[rng.next(acctIDs.count)]
      if op == 0 {
        // Assign a random subset (possibly empty) to a random account.
        var picked: [UUID] = []
        for id in fundIDs where rng.next(2) == 0 { picked.append(id) }
        _ = await store.setAssignedFunds(accountID: acct, fundIDs: picked)
      } else if op == 1 {
        _ = await store.unassignFund(fund)
      } else {
        // Re-point a single fund (set-union with current set).
        let here = await fundsAssignedTo(store: store, accountID: acct)
        _ = await store.setAssignedFunds(accountID: acct, fundIDs: here + [fund])
      }

      // Invariant: every live fund is on exactly one card or the worklist.
      let live = await store.liveFunds
      var seen = Set<UUID>()
      let cards = await store.balancerAccounts
      for card in cards {
        for id in await fundsAssignedTo(store: store, accountID: card.id) {
          XCTAssertTrue(seen.insert(id).inserted, "fund on two cards")
        }
      }
      let worklist = await store.unassignedFunds.map(\.state.id)
      for id in worklist { XCTAssertTrue(seen.insert(id).inserted, "fund on card and worklist") }
      XCTAssertEqual(seen, Set(live.map(\.state.id)), "every fund counted exactly once")
      // Sums reconcile: assigned + unassigned == all live fund balances.
      let allSum = live.reduce(0) { $0 + $1.category.remaining }
      var assignedSum = 0
      for card in cards { assignedSum += await store.assignedBalance(accountID: card.id) }
      let unassignedSum = worklist.reduce(0) { sum, id in
        sum + (live.first(where: { $0.state.id == id })?.category.remaining ?? 0)
      }
      XCTAssertEqual(assignedSum + unassignedSum, allSum)
    }
  }

  // MARK: - Convergence: same fund, two accounts → newer wins, single owner

  func testAssignConflictConvergesNewerWins() async throws {
    let (month, vacationID, _) = fundMonth()
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (storeA, _) = try await seedStore(dir: dirA, month: month)
    let (storeB, _) = try await seedStore(dir: dirB, month: month)
    let saveA = try await seedAccount(store: storeA, nickname: "Save", starting: 100_000)
    let altA = try await seedAccount(store: storeA, nickname: "Alt", starting: 50_000)
    await storeA.setFundState(categoryID: vacationID, isFund: true)
    let rowAOpt = await storeA.fundState(for: vacationID)
    let rowA = try XCTUnwrap(rowAOpt)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .fund(rowA))
    // Mirror the accounts on B (same ids via direct row copy).
    let acctsA = await storeA.accounts
    for acct in acctsA {
      await storeB.applyRemoteChange(monthKey: "2026-12", change: .account(acct))
    }

    // A assigns vacation → Save (older); B assigns vacation → Alt (newer).
    _ = await storeA.setAssignedFunds(accountID: saveA, fundIDs: [vacationID])
    try await Task.sleep(nanoseconds: 50_000_000)
    let altBOpt = await storeB.account(id: altA)
    let altB = try XCTUnwrap(altBOpt?.id)
    _ = await storeB.setAssignedFunds(accountID: altB, fundIDs: [vacationID])

    // Exchange both directions: newest wins everywhere, single owner.
    let mapsA = await storeA.fundAssignments
    let mapsB = await storeB.fundAssignments
    for row in mapsB {
      await storeA.applyRemoteChange(monthKey: "2026-12", change: .fundAssignment(row))
    }
    for row in mapsA {
      await storeB.applyRemoteChange(monthKey: "2026-12", change: .fundAssignment(row))
    }
    let ownerA = await storeA.assignedAccountID(for: vacationID)
    let ownerB = await storeB.assignedAccountID(for: vacationID)
    XCTAssertEqual(ownerA, altA)
    XCTAssertEqual(ownerB, altA)
    let v13 = await storeA.assignedBalance(accountID: saveA)
    XCTAssertEqual(v13, 0)
    let v14 = await storeA.assignedBalance(accountID: altA)
    XCTAssertEqual(v14, 20_000)
  }

  // MARK: - Sync round-trip + deferral

  func testFundEnvelopesRoundTrip() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let (month, vacationID, _) = fundMonth()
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

    await storeA.setFundState(
      categoryID: vacationID, isFund: true, targetAmount: 90_000, isFavorite: true)
    let saveA = try await seedAccount(store: storeA, nickname: "Save", starting: 100_000)
    // Mirror the account on B via its envelope.
    let acctAOpt = await storeA.account(id: saveA)
    let acctA = try XCTUnwrap(acctAOpt)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .account(acctA))
    _ = await storeA.setAssignedFunds(accountID: saveA, fundIDs: [vacationID])

    let sealed = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertFalse(sealed.isEmpty)
    let applied = try await engineB.applyRemoteEnvelopes(
      sealed, hash: hash, householdId: hid, store: storeB)
    XCTAssertGreaterThanOrEqual(applied, sealed.count - 1)
    let rowB = await storeB.fundState(for: vacationID)
    XCTAssertEqual(rowB?.isFund, true)
    XCTAssertEqual(rowB?.targetAmount, 90_000)
    let v15 = await storeB.assignedAccountID(for: vacationID)
    XCTAssertEqual(v15, saveA)
    let v16 = await storeB.assignedBalance(accountID: saveA)
    XCTAssertEqual(v16, 20_000)

    let again = try await engineB.applyRemoteEnvelopes(
      sealed, hash: hash, householdId: hid, store: storeB)
    XCTAssertEqual(again, 0)
    _ = outboxB
  }

  func testOffMonthFundDefersAndReplays() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let (month, vacationID, _) = fundMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store, outbox) = try await seedStore(dir: dir, month: month)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    let row = FundState(id: vacationID, isFund: true, targetAmount: 90_000)
    let env = try await sealPayload(
      engine: engine,
      payload: SyncEngine.V2Payload(
        monthKey: "2026-11", change: .fund(row), entity: SyncEntity.fund),
      id: UUID(), updatedAt: iso(1_700_000_100),
      hash: hash, householdId: hid, kid: kid)
    let applied = try await engine.applyRemoteEnvelopes(
      [env], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(applied, 0, "off-month flags stage with zero activity toward the routing store (P2-1)")
    let v17 = await store.liveFunds
    XCTAssertTrue(v17.isEmpty)
    let queued = try await MainActor.run {
      try engine.loadDeferredPayloads(monthKey: "2026-11", directory: dir)
    }
    XCTAssertEqual(queued.count, 1)

    // The replay target needs the month's categories (flags link by id).
    let novMonth = BudgetMonth(monthKey: "2026-11", groups: month.groups)
    try JSONEncoder().encode(Snap(month: novMonth, transactions: [])).write(
      to: dir.appendingPathComponent("budget-2026-11.json"), options: .atomic)
    let store11 = await BudgetStore(monthKey: "2026-11", directory: dir, outbox: outbox)
    let replayed = try await engine.replayDeferred(monthKey: "2026-11", store: store11)
    XCTAssertEqual(replayed, 1)
    let live11 = await store11.liveFunds
    XCTAssertEqual(live11.count, 1)
  }

  func testFundDeleteVsEditConverges() async throws {
    let (month, vacationID, _) = fundMonth()
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (storeA, _) = try await seedStore(dir: dirA, month: month)
    let (storeB, _) = try await seedStore(dir: dirB, month: month)
    await storeA.setFundState(categoryID: vacationID, isFund: true, targetAmount: 90_000)
    let rowAOpt = await storeA.fundState(for: vacationID)
    let rowA = try XCTUnwrap(rowAOpt)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .fund(rowA))

    // A tombstones (newer clock); B's concurrent edit is OLDER → delete wins.
    var tomb = rowA
    tomb.tombstone = true
    tomb.updatedAt = Date().addingTimeInterval(60)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .fund(tomb))
    let liveBAfterDelete = await storeB.liveFunds
    XCTAssertTrue(liveBAfterDelete.isEmpty)

    // A strictly newer edit resurrects on both sides.
    var fresh = tomb
    fresh.isFund = true
    fresh.tombstone = false
    fresh.updatedAt = Date().addingTimeInterval(120)
    await storeA.applyRemoteChange(monthKey: "2026-12", change: .fund(fresh))
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .fund(fresh))
    let liveAFinal = await storeA.liveFunds
    let liveBFinal = await storeB.liveFunds
    XCTAssertEqual(liveAFinal.count, 1)
    XCTAssertEqual(liveBFinal.count, 1)
  }

  // MARK: - Web-client totals parity

  func testFundsNeverMoveBudgetTotals() async throws {
    let (month, vacationID, groceriesID) = fundMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let before = await store.month
    let beforeTotals = (
      EnvelopeMath.totalPlanned(before),
      EnvelopeMath.totalSpentIncludingUnassigned(before, transactions: []))

    let saveID = try await seedAccount(store: store, nickname: "Save", starting: 100_000)
    await store.setFundState(categoryID: vacationID, isFund: true, targetAmount: 90_000)
    await store.setFundState(categoryID: groceriesID, isFund: true, isFavorite: true)
    _ = await store.setAssignedFunds(accountID: saveID, fundIDs: [vacationID, groceriesID])
    await store.setFundState(categoryID: groceriesID, isFund: false)
    _ = await store.unassignFund(vacationID)

    let after = await store.month
    let afterTotals = (
      EnvelopeMath.totalPlanned(after),
      EnvelopeMath.totalSpentIncludingUnassigned(after, transactions: await store.transactions))
    // Flags, targets, and map moves never move budget amounts (carryover
    // markers are metadata on the category row).
    XCTAssertEqual(afterTotals.0, beforeTotals.0)
    XCTAssertEqual(afterTotals.1, beforeTotals.1)
  }
}
