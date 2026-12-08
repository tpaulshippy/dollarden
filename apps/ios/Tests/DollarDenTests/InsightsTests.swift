import Foundation
import XCTest

@testable import DollarDen

/// Plan 14 validation: every digest/insight total equals its
/// Budget/Transactions tab counterpart (property tests over randomized
/// months — digest == store math, no independent formulas).
@MainActor
final class InsightsTests: XCTestCase {
  // MARK: - Randomized fixture

  private var rng: UInt64 = 0x1234_5678_9ABC_DEF0

  private func next(_ n: Int) -> Int {
    rng = rng &* 6364136223846793005 &+ 1442695040888963407
    return Int((rng >> 33) % UInt64(max(n, 1)))
  }

  private func randomMonth() -> (
    month: BudgetMonth, transactions: [BudgetTransaction], payees: [Payee], expunged: Int
  ) {
    var groups: [CategoryGroup] = []
    var txs: [BudgetTransaction] = []
    var payees: [Payee] = []
    for g in 0..<3 {
      var cats: [BudgetCategory] = []
      for c in 0..<(1 + next(3)) {
        let planned = next(40) * 1000
        let spent = next(50) * 1000
        cats.append(BudgetCategory(name: "G\(g)C\(c)", planned: planned, spent: spent))
      }
      let name = g == 0 ? "Income" : "Group\(g)"
      groups.append(CategoryGroup(name: name, categories: cats))
    }
    let expenseCats = groups.filter { !CategoryGroup.isIncomeGroupName($0.name) }.flatMap(\.categories)
    let incomeCats = groups.filter { CategoryGroup.isIncomeGroupName($0.name) }.flatMap(\.categories)
    for i in 0..<40 {
      let kind = next(10)
      let day = 1 + next(28)
      var comps = DateComponents()
      comps.year = 2026
      comps.month = 12
      comps.day = day
      let date = Calendar.current.date(from: comps) ?? Date()
      if kind == 0 {
        // Pending.
        txs.append(
          BudgetTransaction(
            date: date, payee: "P\(i)",
            categoryID: expenseCats[i % expenseCats.count].id,
            amountCents: (next(20) + 1) * 100, cleared: false))
      } else if kind == 1 {
        // Unassigned.
        txs.append(
          BudgetTransaction(
            date: date, payee: "U\(i)", amountCents: (next(10) + 1) * 100))
      } else if kind == 2 {
        // Split.
        let a = (next(10) + 1) * 100
        let b = (next(10) + 1) * 100
        txs.append(
          BudgetTransaction(
            date: date, payee: "S\(i)", amountCents: a + b,
            splits: [
              TransactionSplit(categoryID: expenseCats[i % expenseCats.count].id, amountCents: a),
              TransactionSplit(amountCents: b),
            ]))
      } else if kind == 3, !incomeCats.isEmpty {
        // Income received.
        txs.append(
          BudgetTransaction(
            date: date, payee: "Pay\(i)", categoryID: incomeCats[0].id,
            amountCents: (next(30) + 1) * 1000, cleared: true))
      } else {
        // Ordinary cleared spend + linked payee.
        let pid = DeterministicID.uuid(domain: "payee", key: "p\(i % 7)")
        if !payees.contains(where: { $0.id == pid }) {
          payees.append(Payee(id: pid, name: "P\(i % 7)"))
        }
        txs.append(
          BudgetTransaction(
            date: date, payee: "P\(i % 7)",
            categoryID: expenseCats[i % expenseCats.count].id,
            amountCents: (next(20) + 1) * 100, cleared: true, payeeID: pid))
      }
    }
    // A trashed row and an opening marker (both excluded from recents).
    var trash = BudgetTransaction(
      date: Date(), payee: "Old", categoryID: expenseCats[0].id, amountCents: 999)
    trash.deletedAt = Date()
    txs.append(trash)
    txs.append(
      BudgetTransaction(
        payee: "Opening", amountCents: 10_000, isOpeningBalance: true))
    let month = BudgetMonth(monthKey: "2026-12", plannedIncome: 200_000, groups: groups)
    return (month, txs, payees, next(5) * 100)
  }

  private func categoryName(in month: BudgetMonth) -> (UUID?) -> String? {
    { id in
      guard let id else { return nil }
      for group in month.groups {
        if let match = group.categories.first(where: { $0.id == id }) {
          return match.name
        }
      }
      return nil
    }
  }

  // MARK: - Digest parity

  func testDigestParityWithStoreMath() {
    for _ in 0..<25 {
      let (month, txs, _, expunged) = randomMonth()
      let fundNames: [String] = []
      let digest = makeMonthDigest(
        month: month, transactions: txs, expungedUnassignedCents: expunged,
        unassignedFundNames: fundNames, rolloverDraftKey: nil)
      // Tab counterparts.
      XCTAssertEqual(digest.plannedIncome, month.plannedIncome)
      XCTAssertEqual(digest.assigned, EnvelopeMath.totalPlanned(month))
      XCTAssertEqual(digest.spent, EnvelopeMath.totalSpentIncludingUnassigned(month, transactions: txs) + expunged)
      XCTAssertEqual(digest.leftToAssign, EnvelopeMath.leftToAssign(month))
      // Top categories: expense only, sorted, shares sane.
      let expense = month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories)
      XCTAssertTrue(digest.topCategories.allSatisfy { top in expense.contains(where: { $0.id == top.id }) })
      let spends = digest.topCategories.map(\.spent)
      XCTAssertEqual(spends, spends.sorted(by: >))
      let totalExpense = expense.reduce(0) { $0 + $1.spent }
      if totalExpense > 0 {
        let shareSum = digest.topCategories.reduce(0.0) { $0 + $1.share }
        XCTAssertLessThanOrEqual(shareSum, 1.0 + 1e-9)
        for top in digest.topCategories {
          let cat = expense.first(where: { $0.id == top.id })!
          XCTAssertEqual(top.share, Double(cat.spent) / Double(totalExpense), accuracy: 1e-9)
        }
      }
      // Recents: 5 latest alive non-opening.
      let expected = txs.filter { $0.isAlive && !$0.isOpeningBalance }
        .sorted(by: { $0.date > $1.date }).prefix(5)
      XCTAssertEqual(digest.recents.map(\.id), expected.map(\.id))
      // Attention: overspent + pending (no funds/draft in this fixture).
      let overspentIDs = Set(EnvelopeMath.overspentCategories(month).map(\.id))
      let pendingCount = txs.filter(\.isPending).count
      var sawOverspent = false, sawPending = false
      for item in digest.attention {
        switch item {
        case .overspent(let ids): sawOverspent = true; XCTAssertEqual(Set(ids), overspentIDs)
        case .pending(let n): sawPending = true; XCTAssertEqual(n, pendingCount)
        default: XCTFail("unexpected attention \(item)")
        }
      }
      XCTAssertEqual(sawOverspent, !overspentIDs.isEmpty)
      XCTAssertEqual(sawPending, pendingCount > 0)
    }
  }

  func testDigestAttentionFundsAndDraft() {
    let (month, txs, _, _) = randomMonth()
    let digest = makeMonthDigest(
      month: month, transactions: txs, expungedUnassignedCents: 0,
      unassignedFundNames: ["Emergency", "Vacation"], rolloverDraftKey: "2027-01")
    XCTAssertTrue(digest.attention.contains(.unassignedFunds(names: ["Emergency", "Vacation"])))
    XCTAssertTrue(digest.attention.contains(.rolloverDraft(monthKey: "2027-01")))
  }

  // MARK: - Pace curve

  func testPaceCurveProperties() {
    for _ in 0..<25 {
      let (month, txs, _, _) = randomMonth()
      let curve = paceCurve(month: month, transactions: txs)
      XCTAssertEqual(curve.count, 31)  // December
      // Monotonic cumulative, pace ends at planned.
      var last = -1
      for point in curve {
        XCTAssertGreaterThanOrEqual(point.spentCumulative, last)
        last = point.spentCumulative
        XCTAssertEqual(point.daysInMonth, 31)
      }
      XCTAssertEqual(curve.last?.paceCumulative, EnvelopeMath.totalPlanned(month))
      // Final cumulative == dated register spend (see Insights.swift for
      // the three documented divergences from the summary number).
      var incomeIDs = Set<UUID>()
      for group in month.groups where group.isIncomeGroup {
        incomeIDs.formUnion(group.categories.map(\.id))
      }
      var dated = 0
      for tx in txs where tx.isAlive {
        let comps = Calendar.current.dateComponents([.year, .month], from: tx.date)
        guard comps.year == 2026, comps.month == 12 else { continue }
        if tx.isSplit {
          guard tx.transferID == nil, !tx.isOpeningBalance else { continue }
          dated += (tx.splits ?? []).reduce(0) { sum, child in
            guard let cid = child.categoryID else { return sum + child.amountCents }
            return incomeIDs.contains(cid) ? sum : sum + child.amountCents
          }
          continue
        }
        guard !tx.isOpeningBalance, tx.transferID == nil else { continue }
        if let cid = tx.categoryID, incomeIDs.contains(cid) { continue }
        dated += tx.amountCents
      }
      XCTAssertEqual(curve.last?.spentCumulative, dated)
    }
  }

  func testPaceMalformedMonthIsEmpty() {
    let curve = paceCurve(
      month: BudgetMonth(monthKey: "bogus"), transactions: [])
    XCTAssertTrue(curve.isEmpty)
  }

  // MARK: - Breakdown / leaderboard / trend

  func testBreakdownSharesAndSplit() {
    for _ in 0..<10 {
      let (month, _, _, _) = randomMonth()
      let (income, expense) = categoryBreakdown(month: month)
      let incomeCats = month.groups.filter { $0.isIncomeGroup }.flatMap(\.categories)
      XCTAssertEqual(Set(income.compactMap(\.id)), Set(incomeCats.map(\.id)))
      XCTAssertTrue(income.allSatisfy(\.isIncome))
      XCTAssertTrue(expense.allSatisfy { !$0.isIncome })
      let expenseTotal = month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories)
        .reduce(0) { $0 + $1.spent }
      if expenseTotal > 0 {
        XCTAssertEqual(expense.reduce(0.0) { $0 + $1.share }, 1.0, accuracy: 1e-9)
      }
    }
  }

  func testLeaderboardParity() {
    for _ in 0..<10 {
      let (month, txs, payees, _) = randomMonth()
      var incomeIDs = Set<UUID>()
      for group in month.groups where group.isIncomeGroup {
        incomeIDs.formUnion(group.categories.map(\.id))
      }
      let rows = payeeLeaderboard(
        transactions: txs, payees: payees, incomeCategoryIDs: incomeIDs,
        categoryName: categoryName(in: month))
      // Manual recomputation.
      var expected: [UUID: Int] = [:]
      for tx in txs where tx.isAlive && !tx.isOpeningBalance && tx.transferID == nil {
        guard let pid = tx.payeeID else { continue }
        if let splits = tx.splits, !splits.isEmpty {
          let amount = splits.reduce(0) { sum, child in
            guard let cid = child.categoryID else { return sum + child.amountCents }
            return incomeIDs.contains(cid) ? sum : sum + child.amountCents
          }
          if amount == 0 { continue }
          expected[pid, default: 0] += amount
        } else {
          if let cid = tx.categoryID, incomeIDs.contains(cid) { continue }
          expected[pid, default: 0] += tx.amountCents
        }
      }
      XCTAssertEqual(
        rows.map(\.payeeID).sorted(by: { $0.uuidString < $1.uuidString }),
        expected.keys.sorted(by: { $0.uuidString < $1.uuidString }))
      for row in rows {
        XCTAssertEqual(row.spent, expected[row.payeeID])
      }
      XCTAssertEqual(rows.map(\.spent), rows.map(\.spent).sorted(by: >))
    }
  }

  func testTrendParity() {
    // P1-2: distinct keys per row (2026-07…2026-12) — reusing one hardcoded
    // month made the parity vacuous (all six rows identical).
    let keys = ["2026-07", "2026-08", "2026-09", "2026-10", "2026-11", "2026-12"]
    var rows: [(monthKey: String, month: BudgetMonth, transactions: [BudgetTransaction], expunged: Int)] = []
    for key in keys {
      let (month, txs, _, expunged) = randomMonth()
      let m = BudgetMonth(
        monthKey: key, plannedIncome: month.plannedIncome, groups: month.groups)
      rows.append((key, m, txs, expunged))
    }
    let points = trendPoints(months: rows)
    XCTAssertEqual(points.map(\.monthKey), points.map(\.monthKey).sorted())
    for (point, row) in zip(points, rows.sorted(by: { $0.monthKey < $1.monthKey })) {
      XCTAssertEqual(point.monthKey, row.monthKey)
      XCTAssertEqual(point.planned, EnvelopeMath.totalPlanned(row.month))
      XCTAssertEqual(
        point.spent,
        EnvelopeMath.totalSpentIncludingUnassigned(row.month, transactions: row.transactions) + row.expunged)
    }
  }

  /// P0-1 regression: trend load keys are REAL month keys — the composite
  /// reload token (`month#indexVersion`) must never leak into rows, opens,
  /// or trend points — and the live month appears exactly once.
  func testTrendKeysUseLiveKeyNotReloadKey() {
    let sorted = ["2026-07", "2026-08", "2026-09", "2026-10", "2026-11", "2026-12"]
    let live = "2026-12"
    let keys = insightsTrendKeys(sortedKeys: sorted, liveKey: live)
    XCTAssertTrue(keys.allSatisfy(SyncEngine.isValidMonthKey))
    XCTAssertEqual(keys.filter { $0 == live }.count, 1)
    XCTAssertFalse(keys.contains { $0.contains("#") })
    // Live month missing from descriptors still loads exactly once.
    let missing = insightsTrendKeys(
      sortedKeys: ["2026-07", "2026-08", "2026-09"], liveKey: live)
    XCTAssertEqual(missing.filter { $0 == live }.count, 1)
    XCTAssertTrue(missing.allSatisfy(SyncEngine.isValidMonthKey))
    // The composite reload token is never a valid key and never in the plan.
    let reload = "\(live)#3"
    XCTAssertFalse(SyncEngine.isValidMonthKey(reload))
    XCTAssertFalse(keys.contains(reload))
    XCTAssertFalse(missing.contains(reload))
  }

  /// P1-1 regression: duplicate category names across groups keep distinct
  /// rows — `ForEach(expense, id: \.id)` is safe because ids stay unique.
  func testBreakdownDuplicateNamesKeepDistinctRows() {
    let id1 = UUID(), id2 = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [
        CategoryGroup(
          name: "Everyday",
          categories: [BudgetCategory(id: id1, name: "Same", planned: 1_000, spent: 500)]),
        CategoryGroup(
          name: "Fun",
          categories: [BudgetCategory(id: id2, name: "Same", planned: 2_000, spent: 700)]),
      ])
    let (_, expense) = categoryBreakdown(month: month)
    XCTAssertEqual(expense.filter { $0.name == "Same" }.count, 2)
    XCTAssertEqual(Set(expense.compactMap(\.id)).count, expense.count)
  }

  func testGreetingBoundaries() {
    var comps = DateComponents()
    comps.year = 2026
    comps.month = 12
    comps.day = 7
    func at(_ hour: Int) -> Date {
      var c = comps
      c.hour = hour
      return Calendar.current.date(from: c)!
    }
    XCTAssertEqual(dayGreeting(now: at(4)), "Good evening")
    XCTAssertEqual(dayGreeting(now: at(5)), "Good morning")
    XCTAssertEqual(dayGreeting(now: at(11)), "Good morning")
    XCTAssertEqual(dayGreeting(now: at(12)), "Good afternoon")
    XCTAssertEqual(dayGreeting(now: at(17)), "Good afternoon")
    XCTAssertEqual(dayGreeting(now: at(18)), "Good evening")
  }

  // MARK: - Trash divergence + real-store parity (review P1-1 / P1-4)

  private func dec(_ day: Int) -> Date {
    var comps = DateComponents()
    comps.year = 2026
    comps.month = 12
    comps.day = day
    comps.hour = 12
    return Calendar.current.date(from: comps) ?? Date()
  }

  /// Spend attributable to trashed in-month rows under the pace exclusions
  /// (third documented divergence): transfers/opening/income excluded, split
  /// children fan out, unassigned children + unassigned rows count whole.
  private func trashedSpend(
    in txs: [BudgetTransaction], incomeIDs: Set<UUID>
  ) -> Int {
    var total = 0
    for tx in txs where !tx.isAlive {
      let comps = Calendar.current.dateComponents([.year, .month], from: tx.date)
      guard comps.year == 2026, comps.month == 12 else { continue }
      if tx.isSplit {
        guard tx.transferID == nil, !tx.isOpeningBalance else { continue }
        total += (tx.splits ?? []).reduce(0) { sum, child in
          guard let cid = child.categoryID else { return sum + child.amountCents }
          return incomeIDs.contains(cid) ? sum : sum + child.amountCents
        }
        continue
      }
      guard !tx.isOpeningBalance, tx.transferID == nil else { continue }
      if let cid = tx.categoryID, incomeIDs.contains(cid) { continue }
      total += tx.amountCents
    }
    return total
  }

  func testPaceTrashDivergencePinsFormula() {
    // Groceries spent INCLUDES the later-trashed 5_000 (folded, historical);
    // the curve excludes trashed rows while the summary keeps them:
    // curve.last + trashedSpend == summarySpent (document-and-pin, P1-1).
    let groceriesID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [
          BudgetCategory(id: groceriesID, name: "Groceries", planned: 60_000, spent: 9_000),
          BudgetCategory(name: "Vacation", planned: 30_000, spent: 0),
        ])])
    var spent = BudgetTransaction(
      date: dec(1), payee: "Store", categoryID: groceriesID, amountCents: 5_000,
      cleared: true)
    spent.deletedAt = dec(5)
    var nomad = BudgetTransaction(date: dec(2), payee: "Nomad", amountCents: 2_000, cleared: true)
    nomad.deletedAt = dec(5)
    let split = BudgetTransaction(
      date: dec(3), payee: "Split", amountCents: 6_000, cleared: true,
      splits: [
        TransactionSplit(categoryID: groceriesID, amountCents: 4_000),
        TransactionSplit(amountCents: 2_000),
      ])
    let txs = [spent, nomad, split]

    let curve = paceCurve(month: month, transactions: txs)
    let summary = EnvelopeMath.totalSpentIncludingUnassigned(month, transactions: txs)
    let trashed = trashedSpend(in: txs, incomeIDs: [])
    XCTAssertEqual(summary, 13_000)
    XCTAssertEqual(curve.last?.spentCumulative, 6_000)
    XCTAssertEqual(trashed, 7_000)
    XCTAssertEqual((curve.last?.spentCumulative ?? 0) + trashed, summary)
  }

  func testParityThroughRealStore() async throws {
    // P1-4: digest/breakdown/leaderboard/trend built through a real
    // BudgetStore (add/splits/trash) vs store-state-derived numbers —
    // including a trashed unassigned row (pins P1-1 end to end).
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let groceriesID = UUID(), vacationID = UUID(), salaryID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 200_000,
      groups: [
        CategoryGroup(
          name: "Income",
          categories: [BudgetCategory(id: salaryID, name: "Salary")]),
        CategoryGroup(
          name: "Everyday",
          categories: [
            BudgetCategory(id: groceriesID, name: "Groceries", planned: 60_000),
            BudgetCategory(id: vacationID, name: "Vacation", planned: 30_000),
          ]),
      ])
    struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }
    try JSONEncoder().encode(Snap(month: month, transactions: [])).write(
      to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    let store = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)

    await store.addTransaction(BudgetTransaction(
      date: dec(1), payee: "Store", categoryID: groceriesID, amountCents: 5_000,
      cleared: true))
    await store.addTransaction(BudgetTransaction(
      date: dec(2), payee: "Nomad", amountCents: 2_000, cleared: true))
    await store.addTransaction(BudgetTransaction(
      date: dec(3), payee: "Split", amountCents: 6_000, cleared: true,
      splits: [
        TransactionSplit(categoryID: groceriesID, amountCents: 4_000),
        TransactionSplit(amountCents: 2_000),
      ]))
    await store.addTransaction(BudgetTransaction(
      date: dec(4), payee: "Employer", categoryID: salaryID,
      amountCents: 100_000, cleared: false))
    let txs = await store.transactions
    let t1 = try XCTUnwrap(txs.first(where: { $0.payee == "Store" }))
    let t2 = try XCTUnwrap(txs.first(where: { $0.payee == "Nomad" }))
    await store.trashTransaction(id: t1.id)
    await store.trashTransaction(id: t2.id)

    let liveMonth = await store.month
    let liveTxs = await store.transactions
    let expunged = await store.expungedUnassignedCents
    var incomeIDs = Set<UUID>()
    for group in liveMonth.groups where group.isIncomeGroup {
      incomeIDs.formUnion(group.categories.map(\.id))
    }

    // Digest == store-state-derived summary (Budget tab numbers).
    let digest = makeMonthDigest(
      month: liveMonth, transactions: liveTxs,
      expungedUnassignedCents: expunged,
      unassignedFundNames: [], rolloverDraftKey: nil)
    let summary =
      EnvelopeMath.totalSpentIncludingUnassigned(liveMonth, transactions: liveTxs) + expunged
    XCTAssertEqual(digest.spent, summary)
    XCTAssertEqual(digest.spent, 13_000)
    XCTAssertEqual(digest.assigned, EnvelopeMath.totalPlanned(liveMonth))
    XCTAssertEqual(digest.assigned, 90_000)
    XCTAssertEqual(digest.leftToAssign, liveMonth.plannedIncome - 90_000)
    // Trash keeps folded spend; the curve excludes it (P1-1, end to end).
    let curve = paceCurve(month: liveMonth, transactions: liveTxs)
    let trashed = trashedSpend(in: liveTxs, incomeIDs: incomeIDs)
    XCTAssertEqual(trashed, 7_000, "trashed categorized + trashed unassigned")
    XCTAssertEqual((curve.last?.spentCumulative ?? 0) + trashed, digest.spent)

    // Breakdown reads the same category spent.
    let (income, expense) = categoryBreakdown(month: liveMonth)
    XCTAssertEqual(expense.first(where: { $0.name == "Groceries" })?.spent, 9_000)
    XCTAssertEqual(expense.first(where: { $0.name == "Vacation" })?.spent, 0)
    XCTAssertEqual(income.first(where: { $0.name == "Salary" })?.spent, 100_000)

    // Leaderboard: trashed + income rows excluded; splits fan out.
    let payees = await store.payees
    let rows = payeeLeaderboard(
      transactions: liveTxs, payees: payees, incomeCategoryIDs: incomeIDs,
      categoryName: { id in
        guard let id else { return nil }
        for group in liveMonth.groups {
          if let match = group.categories.first(where: { $0.id == id }) {
            return match.name
          }
        }
        return nil
      })
    XCTAssertEqual(rows.map(\.name), ["Split"])
    XCTAssertEqual(rows.first?.spent, 6_000)
    XCTAssertEqual(rows.first?.transactionCount, 1)

    // Trend: this month's point equals the Budget-tab numbers.
    let points = trendPoints(months: [(
      monthKey: liveMonth.monthKey, month: liveMonth, transactions: liveTxs,
      expunged: expunged)])
    XCTAssertEqual(points.count, 1)
    XCTAssertEqual(points.first?.planned, 90_000)
    XCTAssertEqual(points.first?.spent, 13_000)

    // Recents: alive only, newest first; pending attention intact.
    XCTAssertEqual(digest.recents.map(\.payee), ["Employer", "Split"])
    XCTAssertTrue(digest.attention.contains(.pending(count: 1)))
  }
}
