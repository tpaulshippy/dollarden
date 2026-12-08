import Foundation

// MARK: - Today digest + spending insights (plan 14)
//
// Glanceable, all-free, on-device: pure derived selectors over the existing
// snapshot — no persistence, no envelopes, no analytics, no export. Every
// number here must equal its Budget/Transactions tab counterpart (parity is
// property-tested in `InsightsTests`); these helpers share the same envelope
// math rather than re-deriving it.

/// One attention row in the Today digest. Deep links (not dead cards): the
/// UI routes each case to its backing tab.
public enum AttentionItem: Equatable {
  /// Categories spending past planned (Budget → overspent card).
  case overspent(categoryIDs: [UUID])
  /// Funds with no account home (Accounts → balancer).
  case unassignedFunds(names: [String])
  /// Uncleared rows awaiting confirmation (Track → pending).
  case pending(count: Int)
  /// Rollover draft waiting for review (Budget → preview card).
  case rolloverDraft(monthKey: String)
}

/// The Today digest: greeting inputs + month summary + top categories +
/// attention + recents. Built from one store read; equatable for tests.
public struct MonthDigest: Equatable {
  public var plannedIncome: Int
  public var assigned: Int
  public var spent: Int
  public var leftToAssign: Int
  public var topCategories: [TopCategory]
  public var attention: [AttentionItem]
  public var recents: [BudgetTransaction]

  public struct TopCategory: Equatable {
    public var id: UUID
    public var name: String
    public var spent: Int
    /// Share of total expense spend (0 when nothing spent).
    public var share: Double
  }

  public init(
    plannedIncome: Int, assigned: Int, spent: Int, leftToAssign: Int,
    topCategories: [TopCategory] = [], attention: [AttentionItem] = [],
    recents: [BudgetTransaction] = []
  ) {
    self.plannedIncome = plannedIncome
    self.assigned = assigned
    self.spent = spent
    self.leftToAssign = leftToAssign
    self.topCategories = topCategories
    self.attention = attention
    self.recents = recents
  }
}

/// Time-aware greeting (plan 14 §2): morning / afternoon / evening off the
/// device clock. Pure for testing.
public func dayGreeting(now: Date = Date(), calendar: Calendar = .current) -> String {
  let hour = calendar.component(.hour, from: now)
  switch hour {
  case 5..<12: return "Good morning"
  case 12..<18: return "Good afternoon"
  default: return "Good evening"
  }
}

/// Build the Today digest from one store read (plan 14 §4.1). Totals reuse
/// envelope semantics: assigned = totalPlanned, spent = assigned spend +
/// unassigned rows + expunged ledger (exactly the Budget summary number),
/// leftToAssign = plannedIncome − assigned. Top categories are expense
/// spend only (income groups excluded, like the Budget list). Recents are
/// the 5 latest alive, non-opening rows.
public func makeMonthDigest(
  month: BudgetMonth,
  transactions: [BudgetTransaction],
  expungedUnassignedCents: Int,
  unassignedFundNames: [String],
  rolloverDraftKey: String?
) -> MonthDigest {
  let assigned = EnvelopeMath.totalPlanned(month)
  let spent =
    EnvelopeMath.totalSpentIncludingUnassigned(month, transactions: transactions)
    + expungedUnassignedCents
  let left = month.plannedIncome - assigned
  let expenseCats = month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories)
  let totalExpense = expenseCats.reduce(0) { $0 + $1.spent }
  let top = expenseCats
    .sorted(by: { $0.spent > $1.spent })
    .prefix(5)
    .map { cat in
      MonthDigest.TopCategory(
        id: cat.id, name: cat.name, spent: cat.spent,
        share: totalExpense > 0 ? Double(cat.spent) / Double(totalExpense) : 0)
    }
  var attention: [AttentionItem] = []
  let overspent = EnvelopeMath.overspentCategories(month)
  if !overspent.isEmpty {
    attention.append(.overspent(categoryIDs: overspent.map(\.id)))
  }
  if !unassignedFundNames.isEmpty {
    attention.append(.unassignedFunds(names: unassignedFundNames))
  }
  let pendingCount = transactions.filter(\.isPending).count
  if pendingCount > 0 {
    attention.append(.pending(count: pendingCount))
  }
  if let draft = rolloverDraftKey {
    attention.append(.rolloverDraft(monthKey: draft))
  }
  let recents = transactions
    .filter { $0.isAlive && !$0.isOpeningBalance }
    .sorted(by: { $0.date > $1.date })
    .prefix(5)
    .map { $0 }
  return MonthDigest(
    plannedIncome: month.plannedIncome, assigned: assigned, spent: spent,
    leftToAssign: left, topCategories: Array(top), attention: attention,
    recents: Array(recents))
}

/// One day of the spend-down-vs-pace curve (plan 14 §4.2): cumulative actual
/// spend vs the prorated share of planned spend for that day. Pure.
public struct PacePoint: Equatable {
  public var day: Int  // 1-based day of month
  public var spentCumulative: Int
  public var paceCumulative: Int
  public var daysInMonth: Int
}

/// Cumulative spend curve for the month. `spent` fans out like the Budget
/// summary (assigned + unassigned rows; opening/transfer rows excluded).
/// The pace line prorates `plannedTotal` evenly across the month. Pure.
public func paceCurve(
  month: BudgetMonth,
  transactions: [BudgetTransaction],
  calendar: Calendar = .current
) -> [PacePoint] {
  let parts = month.monthKey.split(separator: "-").compactMap { Int($0) }
  guard parts.count == 2,
    let start = calendar.date(
      from: DateComponents(year: parts[0], month: parts[1], day: 1)),
    let range = calendar.range(of: .day, in: .month, for: start)
  else { return [] }
  let daysInMonth = range.count
  let planned = EnvelopeMath.totalPlanned(month)
  // Income-group categories (plan 05): their activity is money IN, never
  // spending — the curve matches the Budget summary, which excludes them.
  var incomeCategoryIDs = Set<UUID>()
  for group in month.groups where group.isIncomeGroup {
    incomeCategoryIDs.formUnion(group.categories.map(\.id))
  }
  // Spend per day (event-sourced, same exclusions as the summary).
  var perDay = Array(repeating: 0, count: daysInMonth + 1)
  // Spend per day, dated directly from the register (same exclusions as
  // the summary: transfers are movement, opening markers are baselines).
  // Ordinary rows count whole; split parents fan out per child (exactly
  // the store's `bumpSpent` rule). Three intentional divergences from the
  // Budget summary number: deleted categories take their folded spent
  // with them (the register still dates it), the expunge ledger is
  // undated by construction, and trashed rows are excluded (only alive
  // rows date) while the summary keeps their folded spend — the curve is
  // a pace guide, the summary stays authoritative. Pinned by
  // `testPaceTrashDivergencePinsFormula`:
  // `curve.last + trashedSpend == summarySpent`.
  for tx in transactions where tx.isAlive {
    let comps = calendar.dateComponents([.year, .month, .day], from: tx.date)
    guard comps.year == parts[0], comps.month == parts[1],
      let day = comps.day, (1...daysInMonth).contains(day)
    else { continue }
    if tx.isSplit {
      guard tx.transferID == nil, !tx.isOpeningBalance else { continue }
      perDay[day] += (tx.splits ?? []).reduce(0) { sum, child in
        guard let cid = child.categoryID else { return sum + child.amountCents }
        return incomeCategoryIDs.contains(cid) ? sum : sum + child.amountCents
      }
      continue
    }
    guard !tx.isOpeningBalance, tx.transferID == nil else { continue }
    if let cid = tx.categoryID, incomeCategoryIDs.contains(cid) { continue }
    perDay[day] += tx.amountCents
  }
  var running = 0
  return (1...daysInMonth).map { day in
    running += perDay[day]
    let pace = planned * day / daysInMonth
    return PacePoint(
      day: day, spentCumulative: running, paceCumulative: pace,
      daysInMonth: daysInMonth)
  }
}

/// Category breakdown row (plan 14 §4.2): spent + share, income vs expense
/// split. Pure.
public struct BreakdownRow: Equatable {
  public var id: UUID?
  public var name: String
  public var spent: Int
  public var share: Double
  public var isIncome: Bool
}

/// Category breakdown over expense + income groups. Income rows show money
/// IN (received wording upstream); expense rows show spend. Pure.
public func categoryBreakdown(month: BudgetMonth) -> (income: [BreakdownRow], expense: [BreakdownRow]) {
  var income: [BreakdownRow] = []
  var expense: [BreakdownRow] = []
  for group in month.groups {
    if group.isIncomeGroup {
      for cat in group.categories {
        income.append(
          BreakdownRow(id: cat.id, name: cat.name, spent: cat.spent, share: 0, isIncome: true))
      }
    } else {
      for cat in group.categories {
        expense.append(
          BreakdownRow(id: cat.id, name: cat.name, spent: cat.spent, share: 0, isIncome: false))
      }
    }
  }
  let incomeTotal = income.reduce(0) { $0 + $1.spent }
  let expenseTotal = expense.reduce(0) { $0 + $1.spent }
  income = income.map { row in
    BreakdownRow(
      id: row.id, name: row.name, spent: row.spent,
      share: incomeTotal > 0 ? Double(row.spent) / Double(incomeTotal) : 0,
      isIncome: true)
  }
  .sorted(by: { $0.spent > $1.spent })
  expense = expense.map { row in
    BreakdownRow(
      id: row.id, name: row.name, spent: row.spent,
      share: expenseTotal > 0 ? Double(row.spent) / Double(expenseTotal) : 0,
      isIncome: false)
  }
  .sorted(by: { $0.spent > $1.spent })
  return (income, expense)
}

/// Payee leaderboard row (plan 14 §4.3): top merchants with
/// default-category chips. Income-group activity is excluded (money in,
/// never spend — the breakdown's "Income in" section owns those rows).
/// Pure.
public struct PayeeLeaderRow: Equatable {
  public var payeeID: UUID
  public var name: String
  public var spent: Int
  public var transactionCount: Int
  public var defaultCategoryName: String?
}

/// Top payees by alive, non-opening, non-transfer, non-income spend. Pure.
public func payeeLeaderboard(
  transactions: [BudgetTransaction],
  payees: [Payee],
  incomeCategoryIDs: Set<UUID>,
  categoryName: (UUID?) -> String?,
  limit: Int = 8
) -> [PayeeLeaderRow] {
  var totals: [UUID: (spent: Int, count: Int)] = [:]
  var names: [UUID: String] = [:]
  for tx in transactions {
    guard tx.isAlive, !tx.isOpeningBalance, tx.transferID == nil,
      let pid = tx.payeeID
    else { continue }
    // Count signed spend as the register shows it. Income-group rows and
    // children never rank (see above).
    let amount: Int
    if let splits = tx.splits, !splits.isEmpty {
      amount = splits.reduce(0) { sum, child in
        guard let cid = child.categoryID else { return sum + child.amountCents }
        return incomeCategoryIDs.contains(cid) ? sum : sum + child.amountCents
      }
      if amount == 0 { continue }
    } else {
      if let cid = tx.categoryID, incomeCategoryIDs.contains(cid) { continue }
      amount = tx.amountCents
    }
    totals[pid, default: (0, 0)].spent += amount
    totals[pid, default: (0, 0)].count += 1
    names[pid] = tx.payee
  }
  let byID = Dictionary(uniqueKeysWithValues: payees.map { ($0.id, $0) })
  return totals
    .sorted(by: { $0.value.spent > $1.value.spent })
    .prefix(limit)
    .map { pid, agg in
      let row = byID[pid]
      return PayeeLeaderRow(
        payeeID: pid,
        name: row?.name ?? names[pid] ?? "Unknown",
        spent: agg.spent,
        transactionCount: agg.count,
        defaultCategoryName: row?.defaultCategoryID.flatMap(categoryName))
    }
}

/// Trend/spark load plan (plan 14 review P0-1): the live month key and the
/// reload (dedupe) key are different values — the reload key is
/// `"monthKey#indexVersion"` (composite, never a valid month) while rows,
/// snapshot opens, and trend points are keyed by the REAL month key.
/// Pure for testing: every returned key must satisfy
/// `SyncEngine.isValidMonthKey`, and the live month appears exactly once.
public func insightsTrendKeys(sortedKeys: [String], liveKey: String) -> [String] {
  var keys = Array(sortedKeys.suffix(6))
  if !keys.contains(liveKey) { keys.append(liveKey) }
  return keys.sorted()
}

/// Current month key (`YYYY-MM`) off the device clock. The pace card reads
/// "today" only for this month; other months pin to the final day.
public func currentMonthKey(now: Date = Date(), calendar: Calendar = .current) -> String {
  let comps = calendar.dateComponents([.year, .month], from: now)
  return String(format: "%04d-%02d", comps.year ?? 0, comps.month ?? 0)
}

/// One month of the planned-vs-spent trend (plan 14 §4.3): read from cached
/// month snapshots without opening them all (the caller loads summaries).
/// Pure.
public struct TrendPoint: Equatable {
  public var monthKey: String
  public var planned: Int
  public var spent: Int

  public init(monthKey: String, planned: Int, spent: Int) {
    self.monthKey = monthKey
    self.planned = planned
    self.spent = spent
  }
}

/// Trend parity: each point equals that month's Budget-tab numbers
/// (totalPlanned + summary spent). Pure.
public func trendPoints(
  months: [(monthKey: String, month: BudgetMonth, transactions: [BudgetTransaction], expunged: Int)]
) -> [TrendPoint] {
  months.map { row in
    TrendPoint(
      monthKey: row.monthKey,
      planned: EnvelopeMath.totalPlanned(row.month),
      spent: EnvelopeMath.totalSpentIncludingUnassigned(
        row.month, transactions: row.transactions) + row.expunged)
  }
  .sorted(by: { $0.monthKey < $1.monthKey })
}
