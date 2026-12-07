import CryptoKit
import Foundation
import Security
import XCTest

@testable import DollarDen

/// Plan 08 phases 1–4: splits (sum invariant + 20-cap + fan-out), transfer
/// generalization (already atomic via plan-04 review fixes — races pinned
/// here), bulk trash/restore, emptyTrash batch tombstones. All mutations ride
/// the existing `entity: "transaction"` envelopes (whole-row LWW); no new
/// outbox cases, no UI.
final class LifecycleTests: XCTestCase {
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

  private struct LCG {
    var state: UInt64
    mutating func next(_ upper: Int) -> Int {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_041_449_549_311
      return Int((state >> 33) % UInt64(max(upper, 1)))
    }
  }

  private func spendMonth() -> (BudgetMonth, UUID, UUID) {
    let foodID = UUID()
    let funID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "G",
        categories: [
          BudgetCategory(id: foodID, name: "Food", planned: 50_000),
          BudgetCategory(id: funID, name: "Fun", planned: 50_000),
        ])])
    return (month, foodID, funID)
  }

  // MARK: - Split validation + fan-out

  func testSplitValidationRefusesBadRows() async throws {
    let (month, foodID, funID) = spendMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: month)

    // Sum mismatch.
    await store.addTransaction(BudgetTransaction(
      payee: "Bad sum", amountCents: 100,
      splits: [TransactionSplit(amountCents: 60), TransactionSplit(amountCents: 30)]))
    // 21 children over the 20-cap.
    await store.addTransaction(BudgetTransaction(
      payee: "Too many", amountCents: 21,
      splits: (0..<21).map { _ in TransactionSplit(amountCents: 1) }))
    // Negative child.
    await store.addTransaction(BudgetTransaction(
      payee: "Negative", amountCents: 100,
      splits: [TransactionSplit(amountCents: 120), TransactionSplit(amountCents: -20)]))
    let txsAfterBad = await store.transactions
    XCTAssertTrue(txsAfterBad.isEmpty)
    XCTAssertTrue(outbox.pending.isEmpty)

    // Splits on system rows refuse (opening + transfer legs never split).
    _ = await store.addAccount(kind: .cash, nickname: "W", startingBalance: 1_000)
    let openingOpt = await store.transactions.first(where: \.isOpeningBalance)
    let opening = try XCTUnwrap(openingOpt)
    let opened = await store.setTransactionSplits(
      id: opening.id, splits: [TransactionSplit(categoryID: foodID, amountCents: 1_000)])
    XCTAssertFalse(opened)

    // Valid split: parent category forced nil, [] normalizes to nil.
    await store.addTransaction(BudgetTransaction(
      payee: "Groceries", categoryID: foodID, amountCents: 100,
      splits: [
        TransactionSplit(categoryID: foodID, amountCents: 60),
        TransactionSplit(categoryID: funID, amountCents: 40),
      ]))
    let rows = await store.transactions
    let parentOpt = rows.first(where: { $0.payee == "Groceries" })
    let parent = try XCTUnwrap(parentOpt)
    XCTAssertNil(parent.categoryID, "split parents never carry a category")
    XCTAssertTrue(parent.isSplit)
    await store.addTransaction(BudgetTransaction(
      payee: "Plain", categoryID: foodID, amountCents: 50, splits: []))
    let plainOpt = await store.transactions.first(where: { $0.payee == "Plain" })
    let plain = try XCTUnwrap(plainOpt)
    XCTAssertFalse(plain.isSplit)
    XCTAssertEqual(plain.categoryID, foodID)

    // Update paths enforce the same gate.
    var badEdit = parent
    badEdit.splits = [TransactionSplit(categoryID: foodID, amountCents: 10)]
    await store.updateTransaction(badEdit)
    let rowsAfter = await store.transactions
    let keptOpt = rowsAfter.first(where: { $0.id == parent.id })
    let kept = try XCTUnwrap(keptOpt)
    XCTAssertEqual(kept.splits?.count, 2, "mismatched edit refused")
    let refusedSet = await store.setTransactionSplits(
      id: parent.id,
      splits: [TransactionSplit(categoryID: foodID, amountCents: 10)])
    XCTAssertFalse(refusedSet)

    // setTransactionSplits on unknown/trashed/opening/transfer rows refuses.
    let unknownSet = await store.setTransactionSplits(id: UUID(), splits: [])
    XCTAssertFalse(unknownSet)
    await store.trashTransaction(id: parent.id)
    let trashedSet = await store.setTransactionSplits(id: parent.id, splits: [])
    XCTAssertFalse(trashedSet)
    await store.restoreTransaction(id: parent.id)
  }

  func testSplitFanOutMovesSpent() async throws {
    let (month, foodID, funID) = spendMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)

    await store.addTransaction(BudgetTransaction(
      payee: "Split", amountCents: 1_000,
      splits: [
        TransactionSplit(categoryID: foodID, amountCents: 600),
        TransactionSplit(categoryID: funID, amountCents: 300),
        TransactionSplit(amountCents: 100),
      ]))
    let afterAdd = await store.month
    let foodSpent = afterAdd.groups.flatMap(\.categories).first(where: { $0.id == foodID })?.spent
    let funSpent = afterAdd.groups.flatMap(\.categories).first(where: { $0.id == funID })?.spent
    XCTAssertEqual(foodSpent, 600)
    XCTAssertEqual(funSpent, 300)
    // Unassigned child (100) counts via the summary, not double-counted.
    let txs = await store.transactions
    let summary = EnvelopeMath.totalSpentIncludingUnassigned(afterAdd, transactions: txs)
    XCTAssertEqual(summary, 600 + 300 + 100)

    // Re-fan-out via setTransactionSplits adjusts by delta.
    let rows = await store.transactions
    let parent = try XCTUnwrap(rows.first)
    let moved = await store.setTransactionSplits(
      id: parent.id,
      splits: [
        TransactionSplit(categoryID: foodID, amountCents: 500),
        TransactionSplit(categoryID: funID, amountCents: 500),
      ])
    XCTAssertTrue(moved)
    let afterSet = await store.month
    let foodSpent2 = afterSet.groups.flatMap(\.categories).first(where: { $0.id == foodID })?.spent
    let funSpent2 = afterSet.groups.flatMap(\.categories).first(where: { $0.id == funID })?.spent
    XCTAssertEqual(foodSpent2, 500)
    XCTAssertEqual(funSpent2, 500)
    let txs2 = await store.transactions
    let summary2 = EnvelopeMath.totalSpentIncludingUnassigned(afterSet, transactions: txs2)
    XCTAssertEqual(summary2, 1_000)

    // Unsplit keeps history (stays unassigned until recategorized via edit).
    let cleared = await store.setTransactionSplits(id: parent.id, splits: nil)
    XCTAssertTrue(cleared)
    let rows3 = await store.transactions
    let unsplit = try XCTUnwrap(rows3.first(where: { $0.id == parent.id }))
    XCTAssertFalse(unsplit.isSplit)
    XCTAssertNil(unsplit.categoryID)
    let afterClear = await store.month
    let txs3 = await store.transactions
    let summary3 = EnvelopeMath.totalSpentIncludingUnassigned(afterClear, transactions: txs3)
    XCTAssertEqual(summary3, 1_000, "the full amount now reads as unassigned")
    let foodSpent3 = afterClear.groups.flatMap(\.categories).first(where: { $0.id == foodID })?.spent
    XCTAssertEqual(foodSpent3, 0)
  }

  // MARK: - Bulk trash/restore

  func testBulkTrashRestoreAtomic() async throws {
    let (month, foodID, _) = spendMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: month)
    await store.addTransaction(BudgetTransaction(payee: "A", categoryID: foodID, amountCents: 10))
    await store.addTransaction(BudgetTransaction(payee: "B", categoryID: foodID, amountCents: 20))
    await store.addTransaction(BudgetTransaction(payee: "C", categoryID: foodID, amountCents: 30))
    let ids = await store.transactions.map(\.id)

    let base = outbox.pending.count
    let trashed = await store.trashTransactions(ids: Array(ids.prefix(2)) + [UUID()])
    XCTAssertEqual(trashed, 2, "unknown ids skipped")
    XCTAssertEqual(outbox.pending.count - base, 2, "one batch, one envelope per row")
    let trashCount = await store.trashedTransactions.count
    XCTAssertEqual(trashCount, 2)

    let restored = await store.restoreTransactions(ids: ids)
    XCTAssertEqual(restored, 2, "the alive row is a no-op")
    let trashAfter = await store.trashedTransactions.count
    XCTAssertEqual(trashAfter, 0)

    // Empty selection and all-unknown are no-ops (nothing enqueued).
    let base2 = outbox.pending.count
    let emptyTrash = await store.trashTransactions(ids: [])
    XCTAssertEqual(emptyTrash, 0)
    let unknownRestore = await store.restoreTransactions(ids: [UUID()])
    XCTAssertEqual(unknownRestore, 0)
    XCTAssertEqual(outbox.pending.count, base2)
  }

  func testBulkTrashDragsTransferPairs() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, _, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    let aOpt = await store.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)
    let bOpt = await store.addAccount(kind: .banking, nickname: "B")
    let a = try XCTUnwrap(aOpt)
    let b = try XCTUnwrap(bOpt)
    _ = await store.createTransfer(from: a, to: b, cents: 4_000, date: Date(), payee: "Move")
    let legs = await store.transactions.filter { $0.transferID != nil }
    XCTAssertEqual(legs.count, 2)

    // Trashing one leg's id trashes both; restoring restores both.
    let firstID = try XCTUnwrap(legs.first?.id)
    let trashed = await store.trashTransactions(ids: [firstID])
    XCTAssertEqual(trashed, 2)
    let restored = await store.restoreTransactions(ids: [firstID])
    XCTAssertEqual(restored, 2)
    let alive = await store.transactions.filter({ $0.transferID != nil && $0.deletedAt == nil })
    XCTAssertEqual(alive.count, 2)
  }

  // MARK: - Races converge (whole-row LWW, never half-applied)

  func testEditSplitRaceConverges() async throws {
    let (month, foodID, funID) = spendMonth()
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (storeA, _) = try await seedStore(dir: dirA, month: month)
    let (storeB, _) = try await seedStore(dir: dirB, month: month)
    await storeA.addTransaction(BudgetTransaction(
      payee: "Shop", categoryID: foodID, amountCents: 1_000))
    let seedOpt = await storeA.transactions.first
    let seed = try XCTUnwrap(seedOpt)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(seed))

    // A rewrites the amount (with matching splits); B splits differently.
    // B is newer and wins everywhere, whole-row, never half-applied.
    var editA = seed
    editA.amountCents = 1_500
    editA.categoryID = nil
    editA.splits = [TransactionSplit(categoryID: foodID, amountCents: 1_500)]
    await storeA.updateTransaction(editA)
    try await Task.sleep(nanoseconds: 50_000_000)
    let seedBOpt = await storeB.transactions.first
    var editB = try XCTUnwrap(seedBOpt)
    editB.categoryID = nil
    editB.splits = [
      TransactionSplit(categoryID: foodID, amountCents: 700),
      TransactionSplit(categoryID: funID, amountCents: 300),
    ]
    await storeB.updateTransaction(editB)

    let rowsA = await storeA.transactions
    let rowsB = await storeB.transactions
    for row in rowsB {
      await storeA.applyRemoteChange(monthKey: "2026-12", change: .transaction(row))
    }
    for row in rowsA {
      await storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(row))
    }
    let finalAOpt = await storeA.transactions.first(where: { $0.id == seed.id })
    let finalBOpt = await storeB.transactions.first(where: { $0.id == seed.id })
    let finalA = try XCTUnwrap(finalAOpt)
    let finalB = try XCTUnwrap(finalBOpt)
    XCTAssertEqual(finalA, finalB)
    XCTAssertEqual(finalA.splits?.count, 2, "newest whole row wins")
    XCTAssertEqual(finalA.amountCents, 1_000)
    // Spent agrees on both sides (stale applies skip before touching spent).
    let spentA = await storeA.month.groups.flatMap(\.categories).map(\.spent)
    let spentB = await storeB.month.groups.flatMap(\.categories).map(\.spent)
    XCTAssertEqual(spentA, spentB)
    XCTAssertEqual(spentA, [700, 300])
  }

  func testTransferEditRaceConverges() async throws {
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (month, _, _) = spendMonth()
    let (storeA, _) = try await seedStore(dir: dirA, month: month)
    let (storeB, _) = try await seedStore(dir: dirB, month: month)
    let aAOpt = await storeA.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)
    let bAOpt = await storeA.addAccount(kind: .banking, nickname: "B")
    let aA = try XCTUnwrap(aAOpt)
    let bA = try XCTUnwrap(bAOpt)
    _ = await storeA.createTransfer(from: aA, to: bA, cents: 4_000, date: Date(), payee: "Move")
    // Mirror everything to B.
    for acct in await storeA.accounts {
      await storeB.applyRemoteChange(monthKey: "2026-12", change: .account(acct))
    }
    for tx in await storeA.transactions {
      await storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(tx))
    }

    // A edits the out-leg (mirrors to the in-leg); B edits the in-leg
    // (mirrors to the out-leg). Newest writer wins per row; the pair still
    // sums to zero on both sides.
    let legsA = await storeA.transactions.filter { $0.transferID != nil }
    var outA = try XCTUnwrap(legsA.first(where: { $0.amountCents > 0 }))
    outA.amountCents = 1_500
    await storeA.updateTransaction(outA)
    try await Task.sleep(nanoseconds: 50_000_000)
    let legsB = await storeB.transactions.filter { $0.transferID != nil }
    var inB = try XCTUnwrap(legsB.first(where: { $0.amountCents < 0 }))
    inB.amountCents = -2_000
    await storeB.updateTransaction(inB)

    let txsA = await storeA.transactions
    let txsB = await storeB.transactions
    for row in txsB {
      await storeA.applyRemoteChange(monthKey: "2026-12", change: .transaction(row))
    }
    for row in txsA {
      await storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(row))
    }
    for (label, store) in [("A", storeA), ("B", storeB)] {
      let legs = await store.transactions.filter { $0.transferID != nil }
      XCTAssertEqual(legs.count, 2, "\(label): pair intact")
      let sum = legs.reduce(0) { $0 + $1.amountCents }
      XCTAssertEqual(sum, 0, "\(label): pair sums to zero")
      // Mutual pointers survive.
      for leg in legs {
        let partnerID = try XCTUnwrap(leg.transferID)
        XCTAssertTrue(legs.contains(where: { $0.id == partnerID }), "\(label): no orphan leg")
      }
    }
    let finalA = await storeA.transactions.filter { $0.transferID != nil }
    let finalB = await storeB.transactions.filter { $0.transferID != nil }
    XCTAssertEqual(finalA.sorted(by: { $0.id.uuidString < $1.id.uuidString }).map(\.amountCents),
                   finalB.sorted(by: { $0.id.uuidString < $1.id.uuidString }).map(\.amountCents))
  }

  // MARK: - Fuzz invariants

  func testFuzzSplitsPreserveSpent() async throws {
    let (month, foodID, funID) = spendMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    var rng = LCG(state: 0xF00D_BAAD_CAFE_1234)
    let cats: [UUID?] = [foodID, funID, nil]

    for i in 0..<100 {
      let amount = (rng.next(50) + 1) * 100
      await store.addTransaction(BudgetTransaction(
        payee: "Fuzz \(i)", categoryID: foodID, amountCents: amount))
      let rows = await store.transactions
      let row = try XCTUnwrap(rows.first(where: { $0.payee == "Fuzz \(i)" }))
      // Random split of the amount across 1–4 children.
      var parts: [Int] = []
      var rest = amount
      let n = rng.next(4) + 1
      for k in 0..<n {
        if k == n - 1 {
          parts.append(rest)
        } else {
          let take = rest == 0 ? 0 : rng.next(rest + 1)
          parts.append(take)
          rest -= take
        }
      }
      let children = parts.map { TransactionSplit(categoryID: cats[rng.next(cats.count)], amountCents: $0) }
      let ok = await store.setTransactionSplits(id: row.id, splits: children)
      XCTAssertTrue(ok)
    }

    // Invariant 1: every parent == Σ children.
    let all = await store.transactions
    for tx in all where tx.isSplit {
      let sum = (tx.splits ?? []).reduce(0) { $0 + $1.amountCents }
      XCTAssertEqual(sum, tx.amountCents, "parent equals its children")
    }
    // Invariant 2: Σ category spent + unassigned == Σ transaction amounts.
    let current = await store.month
    let spentTotal = current.groups.flatMap(\.categories).reduce(0) { $0 + $1.spent }
    let summary = EnvelopeMath.totalSpentIncludingUnassigned(current, transactions: all)
    let gross = all.reduce(0) { $0 + $1.amountCents }
    XCTAssertEqual(spentTotal + (summary - EnvelopeMath.totalSpent(current)), gross)
  }

  func testFuzzTransferPairsSumZero() async throws {
    let (month, _, _) = spendMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let aOpt = await store.addAccount(kind: .banking, nickname: "A", startingBalance: 100_000)
    let bOpt = await store.addAccount(kind: .banking, nickname: "B", startingBalance: 50_000)
    let cOpt = await store.addAccount(kind: .banking, nickname: "C")
    let a = try XCTUnwrap(aOpt)
    let b = try XCTUnwrap(bOpt)
    let c = try XCTUnwrap(cOpt)
    let accts = [a, b, c]
    var rng = LCG(state: 0xDEAD_BEEF_1234_5678)

    for i in 0..<30 {
      let from = accts[rng.next(accts.count)]
      var to = accts[rng.next(accts.count)]
      var guard_ = 0
      while to == from, guard_ < 10 {
        to = accts[rng.next(accts.count)]
        guard_ += 1
      }
      if to == from { continue }
      let cents = (rng.next(20) + 1) * 100
      // Skip legs the close-guard would refuse (insufficient funds raise
      // no error — createTransfer just needs distinct live accounts).
      _ = await store.createTransfer(
        from: from, to: to, cents: cents, date: Date(), payee: "Fuzz \(i)")
    }

    // Invariant: every leg belongs to a mutual pair summing to zero.
    let legs = await store.transactions.filter { $0.transferID != nil }
    XCTAssertFalse(legs.isEmpty)
    var seen = Set<UUID>()
    for leg in legs {
      let partnerID = try XCTUnwrap(leg.transferID)
      let partnerOpt = legs.first(where: { $0.id == partnerID })
      let partner = try XCTUnwrap(partnerOpt)
      XCTAssertEqual(partner.transferID, leg.id, "mutual pointers")
      XCTAssertEqual(leg.amountCents + partner.amountCents, 0)
      XCTAssertNotEqual(leg.accountID, partner.accountID, "distinct accounts")
      seen.insert(leg.id)
    }
    XCTAssertEqual(seen.count, legs.count)
    // Balances reconcile: Σ account balances == Σ starting balances.
    var total = 0
    for id in accts {
      total += await store.currentBalance(accountID: id) ?? -1
    }
    XCTAssertEqual(total, 150_000)
  }

  // MARK: - Sync round-trip + parity

  func testSplitRowEnvelopesRoundTrip() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let (month, foodID, funID) = spendMonth()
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

    await storeA.addTransaction(BudgetTransaction(
      payee: "Split", amountCents: 1_000,
      splits: [
        TransactionSplit(categoryID: foodID, amountCents: 600),
        TransactionSplit(categoryID: funID, amountCents: 400),
      ]))
    // The second device knows the same categories (same fixture shape —
    // ids differ per seed, so mirror the category rows is unnecessary:
    // spent no-ops on unknown categories and the row still lands intact).

    let sealed = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertFalse(sealed.isEmpty)
    let applied = try await engineB.applyRemoteEnvelopes(
      sealed, hash: hash, householdId: hid, store: storeB)
    XCTAssertGreaterThanOrEqual(applied, sealed.count - 1)
    let rowsB = await storeB.transactions
    let rowB = try XCTUnwrap(rowsB.first)
    XCTAssertEqual(rowB.splits?.count, 2)
    XCTAssertEqual(
      rowB.splits?.reduce(0) { $0 + $1.amountCents }, rowB.amountCents)
    XCTAssertNil(rowB.categoryID)

    let again = try await engineB.applyRemoteEnvelopes(
      sealed, hash: hash, householdId: hid, store: storeB)
    XCTAssertEqual(again, 0)
    _ = outboxB
  }

  func testLifecycleNeverMovesPlanned() async throws {
    let (month, foodID, funID) = spendMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let before = await store.month
    let beforePlanned = EnvelopeMath.totalPlanned(before)

    await store.addTransaction(BudgetTransaction(
      payee: "Split", categoryID: foodID, amountCents: 1_000,
      splits: [
        TransactionSplit(categoryID: foodID, amountCents: 600),
        TransactionSplit(categoryID: funID, amountCents: 400),
      ]))
    let rows = await store.transactions
    let parent = try XCTUnwrap(rows.first)
    _ = await store.setTransactionSplits(
      id: parent.id,
      splits: [TransactionSplit(categoryID: foodID, amountCents: 1_000)])
    _ = await store.setTransactionSplits(id: parent.id, splits: nil)
    // Historical spent is untouched by the trash cycle: a separate plain
    // row proves it (the split part above nets to zero by delta by design).
    await store.addTransaction(BudgetTransaction(
      payee: "Keep", categoryID: foodID, amountCents: 500))
    let keepRows = await store.transactions
    let keep = try XCTUnwrap(keepRows.first(where: { $0.payee == "Keep" }))
    _ = await store.trashTransactions(ids: [parent.id, keep.id])
    _ = await store.restoreTransactions(ids: [keep.id])
    await store.emptyTrash()

    let after = await store.month
    XCTAssertEqual(EnvelopeMath.totalPlanned(after), beforePlanned)
    let txs = await store.transactions
    XCTAssertEqual(txs.count, 1, "emptyTrash expunged only the trashed split")
    // The split fan-outs netted out by delta; the kept row's spend survives
    // trash + emptyTrash (historical, never refunded).
    let foodSpent = after.groups.flatMap(\.categories).first(where: { $0.id == foodID })?.spent
    let funSpent = after.groups.flatMap(\.categories).first(where: { $0.id == funID })?.spent
    XCTAssertEqual(foodSpent, 500)
    XCTAssertEqual(funSpent, 0)
  }
}
