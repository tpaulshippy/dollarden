import Foundation
import XCTest

@testable import DollarDen

/// Plan 13: Accounts tab math — derived-balance invariant under fuzzed
/// inserts/edits/deletes, balancer UI invariants (0×/1× fund placement,
/// assigned + unassigned == fund balances), assign/unassign, close-with-
/// transfer, delete gating, institution edits, assign-race convergence.
@MainActor
final class AccountsTabTests: XCTestCase {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }

  private func seedStore(dir: URL, month: BudgetMonth? = nil) throws -> (BudgetStore, OutboxStore) {
    try JSONEncoder().encode(
      Snap(month: month ?? BudgetMonth(monthKey: "2026-12"), transactions: [])
    ).write(
      to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    return (BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox), outbox)
  }

  private func seedPlan() -> BudgetMonth {
    BudgetMonth(
      monthKey: "2026-12", plannedIncome: 100_000,
      groups: [
        CategoryGroup(
          name: "Saving",
          categories: [
            BudgetCategory(name: "Emergency", planned: 20_000, spent: 5_000),
            BudgetCategory(name: "Vacation", planned: 10_000, spent: 2_000),
          ]),
        CategoryGroup(
          name: "Food",
          categories: [BudgetCategory(name: "Groceries", planned: 30_000, spent: 8_000)]),
      ])
  }

  /// Expected balance: starting − Σ linked non-opening amounts.
  private func expectedBalance(_ store: BudgetStore, accountID: UUID) -> Int {
    let acct = store.account(id: accountID)!
    var balance = acct.startingBalance
    for tx in store.transactions
    where tx.accountID == accountID && !tx.isOpeningBalance {
      balance -= tx.amountCents
    }
    return balance
  }

  func testDerivedBalanceInvariantUnderFuzz() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let a = store.addAccount(kind: .banking, nickname: "Checking", startingBalance: 100_000)!
    let b = store.addAccount(kind: .banking, nickname: "Savings", startingBalance: 50_000)!

    var rng: UInt64 = 42
    func next(_ n: Int) -> Int {
      rng = rng &* 6364136223846793005 &+ 1442695040888963407
      return Int((rng >> 33) % UInt64(max(n, 1)))
    }
    let cats = store.month.groups.flatMap(\.categories)
    var ids: [UUID] = []
    for i in 0..<60 {
      let tx = BudgetTransaction(
        payee: "t\(i)", categoryID: cats[i % cats.count].id,
        amountCents: (next(50) + 1) * 100,
        cleared: i % 3 == 0,
        accountID: i % 2 == 0 ? a : b)
      store.addTransaction(tx)
      ids.append(tx.id)
      if i % 7 == 0, let victim = ids.first {
        store.trashTransaction(id: victim)
        ids.removeFirst()
      }
      if i % 11 == 0, let victim = ids.first {
        var edit = store.transactions.first(where: { $0.id == victim })!
        edit.amountCents += 500
        store.updateTransaction(edit)
      }
      if i % 13 == 0 {
        _ = store.createTransfer(
          from: a, to: b, cents: 1_000, date: Date(), payee: "hop")
      }
      XCTAssertEqual(store.currentBalance(accountID: a), expectedBalance(store, accountID: a))
      XCTAssertEqual(store.currentBalance(accountID: b), expectedBalance(store, accountID: b))
    }
  }

  func testBalancerInvariants() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let a = store.addAccount(kind: .banking, nickname: "Checking", startingBalance: 100_000)!
    let b = store.addAccount(kind: .banking, nickname: "Cash", startingBalance: 0)!

    let saving = store.month.groups[0].categories
    store.setFundState(categoryID: saving[0].id, isFund: true, targetAmount: 50_000)
    store.setFundState(categoryID: saving[1].id, isFund: true, targetAmount: 20_000)

    func checkInvariants(_ label: String) {
      // Every fund appears 0× (worklist) or 1× (exactly one account card).
      var placements: [UUID: Int] = [:]
      for entry in store.liveFunds {
        let loc = store.assignedAccountID(for: entry.state.id)
        placements[entry.state.id] = loc == nil ? 0 : 1
        if let loc {
          XCTAssertTrue(
            store.account(id: loc) != nil,
            "\(label): fund maps to a live account")
        }
      }
      XCTAssertTrue(
        placements.values.allSatisfy { $0 <= 1 },
        "\(label): no fund is double-placed")
      // Σ assigned + unassigned == Σ fund balances.
      let assignedSum = store.liveFunds
        .filter { store.assignedAccountID(for: $0.state.id) != nil }
        .reduce(0) { $0 + $1.category.remaining }
      let unassignedSum = store.unassignedFunds.reduce(0) { $0 + $1.category.remaining }
      let allSum = store.liveFunds.reduce(0) { $0 + $1.category.remaining }
      XCTAssertEqual(assignedSum + unassignedSum, allSum, label)
    }

    checkInvariants("initial")
    XCTAssertTrue(store.setAssignedFunds(accountID: a, fundIDs: [saving[0].id]))
    checkInvariants("one assigned")
    XCTAssertTrue(store.setAssignedFunds(accountID: b, fundIDs: [saving[1].id]))
    checkInvariants("both assigned")
    // Re-pointing the first fund to b keeps 1:1.
    XCTAssertTrue(store.setAssignedFunds(accountID: b, fundIDs: [saving[0].id, saving[1].id]))
    XCTAssertNil(store.assignedAccountID(for: saving[0].id) == a ? saving[0].id : nil)
    XCTAssertEqual(store.assignedAccountID(for: saving[0].id), b)
    checkInvariants("moved")
    XCTAssertTrue(store.unassignFund(saving[0].id))
    XCTAssertEqual(store.unassignedFunds.map(\.state.id), [saving[0].id])
    checkInvariants("unassigned")
    // Balancer difference math.
    let diff = store.difference(accountID: a)!
    XCTAssertEqual(diff, (store.currentBalance(accountID: a) ?? 0) - store.assignedBalance(accountID: a))
    _ = a
    _ = b
  }

  func testAssignRaceConvergesToOneOwner() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let a = store.addAccount(kind: .banking, nickname: "A", startingBalance: 0)!
    let b = store.addAccount(kind: .banking, nickname: "B", startingBalance: 0)!
    let fund = store.month.groups[0].categories[0].id
    store.setFundState(categoryID: fund, isFund: true)

    // Same fund to two accounts offline → deterministic single winner
    // (last write wins; the UI never shows a duplicated fund row).
    XCTAssertTrue(store.setAssignedFunds(accountID: a, fundIDs: [fund]))
    XCTAssertTrue(store.setAssignedFunds(accountID: b, fundIDs: [fund]))
    let owners = [a, b].filter {
      store.assignedAccountID(for: fund) == $0
    }
    XCTAssertEqual(owners, [b])
    let cards = store.liveFunds.filter {
      store.assignedAccountID(for: $0.state.id) == a
        || store.assignedAccountID(for: $0.state.id) == b
    }
    XCTAssertEqual(cards.count, 1)
  }

  func testCloseWithTransferZeroesAndReopens() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let a = store.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)!
    let b = store.addAccount(kind: .banking, nickname: "B", startingBalance: 0)!

    // Nonzero balance without a receiver refuses.
    XCTAssertFalse(store.closeAccount(id: a))
    // With a receiver: pair posts, balance zeroes, account closes.
    XCTAssertTrue(store.closeAccount(id: a, receivingAccountID: b))
    XCTAssertEqual(store.currentBalance(accountID: a), 0)
    XCTAssertNotNil(store.account(id: a)?.closedAt)
    XCTAssertEqual(store.currentBalance(accountID: b), 10_000)
    // Closed accounts drop out of the default list but stay visible.
    XCTAssertFalse(store.openAccounts.contains(where: { $0.id == a }))
    XCTAssertTrue(store.closedAccounts.contains(where: { $0.id == a }))
    // Reopen restores the default list.
    store.reopenAccount(id: a)
    XCTAssertNil(store.account(id: a)?.closedAt)
    XCTAssertTrue(store.openAccounts.contains(where: { $0.id == a }))
  }

  func testDeleteRequiresZeroBalance() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let a = store.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)!
    XCTAssertFalse(store.deleteAccount(id: a))
    XCTAssertNotNil(store.account(id: a))
    // Drain via transfer, then delete tombstones.
    let b = store.addAccount(kind: .banking, nickname: "B", startingBalance: 0)!
    XCTAssertTrue(store.createTransfer(from: a, to: b, cents: 10_000, date: Date(), payee: "drain"))
    XCTAssertTrue(store.deleteAccount(id: a))
    XCTAssertNil(store.account(id: a))
    // Tombstoned rows leave balance queries nil; history keeps the link.
    XCTAssertNil(store.currentBalance(accountID: a))
    XCTAssertTrue(store.transactions.contains(where: { $0.accountID == a }))
  }

  func testInstitutionEdits() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try seedStore(dir: dir, month: seedPlan())
    let bank = store.addAccount(kind: .banking, institutionName: "First", nickname: "C")!
    store.setInstitutionName(id: bank, institutionName: "  Second  ")
    XCTAssertEqual(store.account(id: bank)?.institutionName, "Second")
    // No-op when unchanged; cash never takes an institution.
    let cash = store.addAccount(kind: .cash, nickname: "Wallet")!
    let before = outbox.pending.count
    store.setInstitutionName(id: bank, institutionName: "Second")
    store.setInstitutionName(id: cash, institutionName: "Bank")
    XCTAssertEqual(outbox.pending.count, before)
    XCTAssertEqual(store.account(id: cash)?.institutionName, "")
  }

  // MARK: - Plan 13 review findings

  /// P1-2: zero-balance close with a receiver still pins fund placement
  /// (funds follow the money even when no transfer posts — the crash-retry
  /// path depends on this).
  func testZeroBalanceCloseWithReceiverMovesFunds() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let a = store.addAccount(kind: .banking, nickname: "A", startingBalance: 0)!
    let b = store.addAccount(kind: .banking, nickname: "B", startingBalance: 0)!
    let fund = store.month.groups[0].categories[0].id
    store.setFundState(categoryID: fund, isFund: true)
    XCTAssertTrue(store.setAssignedFunds(accountID: a, fundIDs: [fund]))

    XCTAssertTrue(store.closeAccount(id: a, receivingAccountID: b))
    XCTAssertNotNil(store.account(id: a)?.closedAt)
    XCTAssertEqual(store.assignedAccountID(for: fund), b)
    XCTAssertTrue(store.unassignedFunds.isEmpty)
  }

  /// P1-4: a tombstoned receiver refuses the close and leaves the balance
  /// untouched (the sheet repairs stale picks instead of failing silently).
  func testTombstonedReceiverRefusesCloseBalanceUntouched() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let a = store.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)!
    let doomed = store.addAccount(kind: .banking, nickname: "Doomed", startingBalance: 0)!
    XCTAssertTrue(store.deleteAccount(id: doomed))

    XCTAssertFalse(store.closeAccount(id: a, receivingAccountID: doomed))
    XCTAssertNil(store.account(id: a)?.closedAt)
    XCTAssertEqual(store.currentBalance(accountID: a), 10_000)
  }

  /// P1-2 direction: an overdrawn closer (A = -$50) is covered FROM the
  /// receiver — the transfer runs receiver → closer.
  func testNegativeBalanceCloseDirection() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let a = store.addAccount(kind: .banking, nickname: "A", startingBalance: -5_000)!
    let b = store.addAccount(kind: .banking, nickname: "B", startingBalance: 20_000)!

    XCTAssertTrue(store.closeAccount(id: a, receivingAccountID: b))
    XCTAssertEqual(store.currentBalance(accountID: a), 0)
    XCTAssertEqual(store.currentBalance(accountID: b), 15_000)
    XCTAssertNotNil(store.account(id: a)?.closedAt)
  }

  /// P1-2 union: the receiver keeps its own funds and gains the closer's —
  /// closing A (holds F1) into B (holds F2) leaves B holding {F1, F2}.
  func testCloseUnionsFundsWithReceiver() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let a = store.addAccount(kind: .banking, nickname: "A", startingBalance: 0)!
    let b = store.addAccount(kind: .banking, nickname: "B", startingBalance: 0)!
    let f1 = store.month.groups[0].categories[0].id
    let f2 = store.month.groups[0].categories[1].id
    store.setFundState(categoryID: f1, isFund: true)
    store.setFundState(categoryID: f2, isFund: true)
    XCTAssertTrue(store.setAssignedFunds(accountID: a, fundIDs: [f1]))
    XCTAssertTrue(store.setAssignedFunds(accountID: b, fundIDs: [f2]))

    XCTAssertTrue(store.closeAccount(id: a, receivingAccountID: b))
    XCTAssertEqual(store.assignedAccountID(for: f1), b)
    XCTAssertEqual(store.assignedAccountID(for: f2), b)
    XCTAssertEqual(
      Set([f1, f2].compactMap { store.assignedAccountID(for: $0) }), [b])
  }

  /// Invalid receivers refuse loudly: self, closed, and unknown ids all
  /// return false with the balance untouched.
  func testInvalidReceiverRefusal() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let a = store.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)!
    let b = store.addAccount(kind: .banking, nickname: "B", startingBalance: 0)!
    XCTAssertTrue(store.closeAccount(id: b))

    XCTAssertFalse(store.closeAccount(id: a, receivingAccountID: a))
    XCTAssertFalse(store.closeAccount(id: a, receivingAccountID: b))
    XCTAssertFalse(store.closeAccount(id: a, receivingAccountID: UUID()))
    XCTAssertNil(store.account(id: a)?.closedAt)
    XCTAssertEqual(store.currentBalance(accountID: a), 10_000)
  }

  /// Deleting a closed account drops its fund mapping — the fund falls back
  /// to the worklist (0×/1× invariant holds, nothing strands on a tombstone).
  func testClosedAccountDeleteFallsBackToWorklist() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let a = store.addAccount(kind: .banking, nickname: "A", startingBalance: 0)!
    let fund = store.month.groups[0].categories[0].id
    store.setFundState(categoryID: fund, isFund: true)
    XCTAssertTrue(store.setAssignedFunds(accountID: a, fundIDs: [fund]))

    // Close with no receiver: placement stays on the (closed) account.
    XCTAssertTrue(store.closeAccount(id: a))
    XCTAssertEqual(store.assignedAccountID(for: fund), a)
    // Delete tombstones the account — the fund returns to the worklist.
    XCTAssertTrue(store.deleteAccount(id: a))
    XCTAssertNil(store.assignedAccountID(for: fund))
    XCTAssertEqual(store.unassignedFunds.map(\.state.id), [fund])
  }

  /// P2-5 pin: institution metadata edits are allowed on closed accounts
  /// (only fund placement refuses closed rows).
  func testInstitutionEditAllowedOnClosed() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let bank = store.addAccount(
      kind: .banking, institutionName: "First", nickname: "C", startingBalance: 0)!
    XCTAssertTrue(store.closeAccount(id: bank))
    store.setInstitutionName(id: bank, institutionName: "Second")
    XCTAssertEqual(store.account(id: bank)?.institutionName, "Second")
  }

  /// Cash rows never carry a banking subtype — the Add flow passes nil and
  /// the store keeps it that way.
  func testCashSubtypeNilPin() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let cash = store.addAccount(kind: .cash, nickname: "Wallet")!
    XCTAssertNil(store.account(id: cash)?.subtype)
    // Cash refuses subtype edits; banking accepts them.
    store.setBankingSubtype(id: cash, subtype: .savings)
    XCTAssertNil(store.account(id: cash)?.subtype)
    let bank = store.addAccount(kind: .banking, nickname: "C")!
    store.setBankingSubtype(id: bank, subtype: .savings)
    XCTAssertEqual(store.account(id: bank)?.subtype, .savings)
  }

  /// P2-8: the starting-balance field accepts a leading minus — "-125.00"
  /// parses to -12500 cents (signed); unsigned stays non-negative-only.
  func testSignedAmountParse() {
    let sep = Locale.current.decimalSeparator ?? "."
    XCTAssertEqual(centsFromDollars("-125\(sep)00", signed: true), -12_500)
    XCTAssertEqual(centsFromDollars("125\(sep)00", signed: true), 12_500)
    XCTAssertEqual(centsFromDollars("-0", signed: true), 0)
    XCTAssertNil(centsFromDollars("-125\(sep)00"))
    XCTAssertNil(centsFromDollars("abc", signed: true))
  }

  /// P2-3: nickname uniqueness is trimmed + case-insensitive and shared
  /// between the Add sheet rule and rename.
  func testNicknameUniquenessCaseInsensitive() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try seedStore(dir: dir, month: seedPlan())
    let a = store.addAccount(kind: .banking, nickname: "Checking")!
    XCTAssertTrue(store.isNicknameTaken("checking"))
    XCTAssertTrue(store.isNicknameTaken("  CHECKING  "))
    XCTAssertFalse(store.isNicknameTaken("Savings"))
    // Excluding self lets a rename keep its own name (any casing/space).
    XCTAssertFalse(store.isNicknameTaken("checking", excluding: a))

    let b = store.addAccount(kind: .banking, nickname: "Savings")!
    // Rename toward a live duplicate (any case) is refused.
    store.renameAccount(id: b, nickname: "CHECKING")
    XCTAssertEqual(store.account(id: b)?.nickname, "Savings")
    store.renameAccount(id: b, nickname: "  checking  ")
    XCTAssertEqual(store.account(id: b)?.nickname, "Savings")
    // A genuinely new name still works.
    store.renameAccount(id: b, nickname: "Rainy Day")
    XCTAssertEqual(store.account(id: b)?.nickname, "Rainy Day")
  }
}
