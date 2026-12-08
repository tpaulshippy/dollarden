import Foundation
import SwiftUI

// MARK: - Insights (plan 14 §4.2–4.3)
//
// No-paywall suite computed on-device: spend-down vs pace, category
// breakdown (income/expense split), 6-month planned-vs-spent trend,
// payee leaderboard with default-category chips, account balances over
// time. Read-only; every row taps through to a filtered Track list.
// Charts are custom shapes (renderer-safe) with VoiceOver data-table
// equivalents and no animation (reduced-motion safe by construction).

/// Per-account 6-month balance sparkline (UI shape; points are derived
/// balances, oldest first).
public struct AccountSpark: Equatable {
  public var id: UUID
  public var nickname: String
  public var closed: Bool
  public var points: [Int]
  public var current: Int { points.last ?? 0 }
  public var min: Int { points.min() ?? 0 }
  public var max: Int { points.max() ?? 0 }

  public init(id: UUID, nickname: String, closed: Bool, points: [Int]) {
    self.id = id
    self.nickname = nickname
    self.closed = closed
    self.points = points
  }
}

public struct InsightsView: View {
  @ObservedObject var store: BudgetStore
  var coordinator: MonthStore?
  @ObservedObject var router: DenRouter

  @State private var trend: [TrendPoint]
  @State private var sparks: [AccountSpark]
  @State private var loadedKey: String?
  @State private var loadError: String?

  /// `preloadedTrend`/`preloadedSparks` skip the snapshot load (screenshot
  /// harness + previews); the live path always loads from snapshots.
  public init(
    store: BudgetStore, coordinator: MonthStore? = nil, router: DenRouter,
    preloadedTrend: [TrendPoint]? = nil, preloadedSparks: [AccountSpark]? = nil
  ) {
    self.store = store
    self.coordinator = coordinator
    self.router = router
    self._trend = State(initialValue: preloadedTrend ?? [])
    self._sparks = State(initialValue: preloadedSparks ?? [])
    let needsLoad = (preloadedTrend == nil && preloadedSparks == nil)
    self._loadedKey = State(
      initialValue: needsLoad
        ? nil : "\(store.month.monthKey)#\(store.searchIndexVersion)")
    self._loadError = State(initialValue: nil)
  }

  /// Reload key (plan 14 review P1-3): month + snapshot/index version, so a
  /// same-month edit or sync page refreshes trend/sparks instead of going
  /// stale. The full summary-cache refactor is out of scope — freshness +
  /// error surfacing only.
  private var trendReloadKey: String {
    "\(store.month.monthKey)#\(store.searchIndexVersion)"
  }

  private var curve: [PacePoint] { paceCurve(month: store.month, transactions: store.transactions) }
  private var breakdown: (income: [BreakdownRow], expense: [BreakdownRow]) {
    categoryBreakdown(month: store.month)
  }

  private var leaderboard: [PayeeLeaderRow] {
    var incomeCategoryIDs = Set<UUID>()
    for group in store.month.groups where group.isIncomeGroup {
      incomeCategoryIDs.formUnion(group.categories.map(\.id))
    }
    return payeeLeaderboard(
      transactions: store.transactions, payees: store.payees,
      incomeCategoryIDs: incomeCategoryIDs,
      categoryName: { id in
        guard let id else { return nil }
        for group in store.month.groups {
          if let match = group.categories.first(where: { $0.id == id }) {
            return match.name
          }
        }
        return nil
      })
  }

  public var body: some View {
    NavigationStack {
      ScrollView {
        contentStack
      }
      .navigationTitle("Insights")
      .task(id: trendReloadKey) {
        await load()
      }
    }
  }

  /// Insights column without navigation/scroll chrome, for the screenshot
  /// harness (`ImageRenderer` cannot host `ScrollView`). Public for the
  /// harness only.
  public var contentStack: some View {
    // The derived selectors build ONCE per body evaluation (plan 14 review
    // P1-5): the cards slice them instead of each re-running the register
    // scans and sorts.
    let points = curve
    let (income, expense) = breakdown
    let leaders = leaderboard
    return VStack(spacing: 16) {
      paceCard(points: points)
      breakdownCard(income: income, expense: expense)
      trendCard
      leaderboardCard(leaders: leaders)
      balancesCard
    }
    .padding()
  }

  // MARK: Loading (cached snapshots, never opened all at once)

  /// Trend + sparks from cached month snapshots (plan 14 §4.3): the live
  /// month reads directly, older months open on demand (deferred replay
  /// runs on first open) — no full-snapshot fan-out on the critical path.
  private func load() async {
    let reloadKey = trendReloadKey
    guard loadedKey != reloadKey else { return }
    loadedKey = reloadKey
    loadError = nil
    // P0-1: the reload key is a composite dedupe token, never a month.
    // Rows, opens, and trend points use the REAL live month key.
    let liveKey = store.month.monthKey
    guard let coordinator else {
      trend = trendPoints(months: [
        (
          monthKey: liveKey, month: store.month, transactions: store.transactions,
          expunged: store.expungedUnassignedCents)
      ])
      sparks = currentSparks()
      return
    }
    let keys = insightsTrendKeys(sortedKeys: coordinator.sortedMonthKeys, liveKey: liveKey)
    var rows: [(monthKey: String, month: BudgetMonth, transactions: [BudgetTransaction], expunged: Int)] = []
    var perMonthBalances: [String: [UUID: Int]] = [:]
    var loadedKeys: [String] = []
    for k in keys {
      if k == liveKey {
        rows.append(
          (k, store.month, store.transactions, store.expungedUnassignedCents))
        perMonthBalances[k] = Dictionary(
          uniqueKeysWithValues: store.accounts.map {
            ($0.id, store.currentBalance(accountID: $0.id) ?? 0)
          })
        loadedKeys.append(k)
      } else {
        do {
          let other = try await coordinator.open(k)
          rows.append(
            (k, other.month, other.transactions, other.expungedUnassignedCents))
          perMonthBalances[k] = Dictionary(
            uniqueKeysWithValues: other.accounts.map {
              ($0.id, other.currentBalance(accountID: $0.id) ?? 0)
            })
          loadedKeys.append(k)
        } catch {
          // Surface instead of swallowing (P1-3): the trend still renders
          // the months that did load.
          loadError = "Couldn't load \(k): \(error.localizedDescription)"
        }
      }
    }
    trend = trendPoints(months: rows)
    // P1-5: sparks read only successfully loaded months — a failed open
    // leaves no balance entry, and a `$0` dip would fake a crater.
    sparks = store.accounts.filter { !$0.tombstone }.map { account in
      let points = loadedKeys.map { perMonthBalances[$0]?[account.id] ?? 0 }
      return AccountSpark(
        id: account.id, nickname: account.nickname,
        closed: account.closedAt != nil, points: points)
    }
  }

  private func currentSparks() -> [AccountSpark] {
    store.accounts.filter { !$0.tombstone }.map { account in
      AccountSpark(
        id: account.id, nickname: account.nickname,
        closed: account.closedAt != nil,
        points: [store.currentBalance(accountID: account.id) ?? 0])
    }
  }

  // MARK: Cards

  private func paceCard(points: [PacePoint]) -> some View {
    let spent = points.last?.spentCumulative ?? 0
    let planned = EnvelopeMath.totalPlanned(store.month)
    // P1-4: "today" is only the device day for the CURRENT month — any
    // other month pins to its final day so the full curve reads as actuals.
    let today: Int =
      store.month.monthKey == currentMonthKey()
      ? Calendar.current.component(.day, from: Date())
      : points.count
    return Button {
      router.showTransactions(TransactionQuery())
    } label: {
      VStack(alignment: .leading, spacing: 8) {
        Text("Spend pace")
          .font(.headline)
          .foregroundStyle(.primary)
          .accessibilityAddTraits(.isHeader)
        Text("\(Money.string(cents: spent)) spent of \(Money.string(cents: planned)) budgeted")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .monospacedDigit()
        PaceChart(points: points, today: today)
          .frame(height: 120)
        Text("Green bars track actuals; the blue line is an even pace. Tap for the full register.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .padding()
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color.secondary.opacity(0.12))
      )
    }
    .buttonStyle(.plain)
    .accessibilityLabel(
      "Spend pace. \(Money.string(cents: spent)) spent of \(Money.string(cents: planned)) budgeted, day \(min(today, points.count)) of \(points.count)."
    )
    .accessibilityHint("Open all transactions")
  }

  private func breakdownCard(income: [BreakdownRow], expense: [BreakdownRow]) -> some View {
    return VStack(alignment: .leading, spacing: 8) {
      Text("Where it went")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if !expense.isEmpty {
        ForEach(expense, id: \.id) { row in
          Button {
            if let id = row.id {
              router.showTransactions(TransactionQuery(categoryIDs: [id], includeUnassigned: false))
            }
          } label: {
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text(row.name)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                Spacer()
                Text("\(Money.string(cents: row.spent)) · \(Int(row.share * 100))%")
                  .font(.caption)
                  .monospacedDigit()
                  .foregroundStyle(.secondary)
              }
              BudgetProgressBar(progress: row.share, tint: .green)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            "\(row.name), spent \(Money.string(cents: row.spent)), \(Int(row.share * 100)) percent of expenses. Show transactions.")
        }
      }
      if !income.isEmpty {
        Divider()
        Text("Income in")
          .font(.subheadline.bold())
          .foregroundStyle(.secondary)
        ForEach(income, id: \.id) { row in
          Button {
            if let id = row.id {
              router.showTransactions(TransactionQuery(categoryIDs: [id], includeUnassigned: false))
            }
          } label: {
            HStack {
              Text(row.name)
                .font(.subheadline)
                .foregroundStyle(.primary)
              Spacer()
              Text("+\(Money.string(cents: row.spent))")
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.green)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("\(row.name), received \(Money.string(cents: row.spent)). Show transactions.")
        }
      }
      if expense.isEmpty && income.isEmpty {
        Text("Nothing categorized yet — put spending into categories to see the breakdown.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
  }

  private var trendCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Budgeted vs spent")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if let loadError {
        Text(loadError)
          .font(.footnote)
          .foregroundStyle(.red)
          .accessibilityLabel("Trend load error: \(loadError)")
      }
      if trend.isEmpty {
        Text("No month history yet — trends build as months close.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        TrendChart(points: trend)
          .frame(height: 140)
        ForEach(trend) { point in
          Button {
            router.monthKey = point.monthKey
            router.tab = .budget
          } label: {
            HStack {
              Text(point.monthKey.shortMonth)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .frame(width: 44, alignment: .leading)
              Spacer()
              Text("planned \(Money.string(cents: point.planned))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
              Text("spent \(Money.string(cents: point.spent))")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(point.spent > point.planned ? .red : .primary)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            "\(point.monthKey.shortMonth): planned \(Money.string(cents: point.planned)), spent \(Money.string(cents: point.spent)). Open month.")
          if point.monthKey != trend.last?.monthKey {
            Divider()
          }
        }
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
  }

  private func leaderboardCard(leaders: [PayeeLeaderRow]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Top payees")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if leaders.isEmpty {
        Text("Payees show up here once you log spending — favorites and recency power the entry autocomplete.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        ForEach(leaders, id: \.payeeID) { row in
          Button {
            router.showTransactions(
              TransactionQuery(payeeIDs: [row.payeeID]))
          } label: {
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                if let chip = row.defaultCategoryName {
                  Text(chip)
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                      RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.15)))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Usually \(chip)")
                }
              }
              Spacer()
              VStack(alignment: .trailing, spacing: 2) {
                Text(Money.string(cents: row.spent))
                  .font(.subheadline)
                  .monospacedDigit()
                Text("\(row.transactionCount) transaction\(row.transactionCount == 1 ? "" : "s")")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            "\(row.name), \(Money.string(cents: row.spent)) across \(row.transactionCount) transactions. Show transactions.")
          if row.payeeID != leaders.last?.payeeID {
            Divider()
          }
        }
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
  }

  private var balancesCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Account balances")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if sparks.isEmpty {
        Text("Add an account to watch balances here.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        ForEach(sparks, id: \.id) { spark in
          Button {
            router.showTransactions(TransactionQuery(accountIDs: [spark.id]))
          } label: {
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text(spark.nickname)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                if spark.closed {
                  Text("Closed")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                      RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.2)))
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Text(Money.string(cents: spark.current))
                  .font(.subheadline)
                  .monospacedDigit()
              }
              Sparkline(values: spark.points)
                .frame(height: 32)
              Text("6-month range \(Money.string(cents: spark.min)) – \(Money.string(cents: spark.max))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            "\(spark.nickname), balance \(Money.string(cents: spark.current)). Monthly: \(spark.points.map { Money.string(cents: $0) }.joined(separator: ", ")). Show transactions.")
          if spark.id != sparks.last?.id {
            Divider()
          }
        }
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
  }
}

// MARK: - Renderer-safe charts (custom shapes, no animation)

/// Daily spend bars + even-pace line. Static shapes (no animation), full
/// VoiceOver summary on the card.
public struct PaceChart: View {
  public var points: [PacePoint]
  public var today: Int

  public init(points: [PacePoint], today: Int) {
    self.points = points
    self.today = today
  }

  public var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      let n = max(points.count, 1)
      let maxV = max(
        points.map(\.spentCumulative).max() ?? 0,
        points.map(\.paceCumulative).max() ?? 0, 1)
      let barW = width / CGFloat(n)
      ZStack(alignment: .bottomLeading) {
        ForEach(points, id: \.day) { point in
          RoundedRectangle(cornerRadius: 1)
            .fill(point.day <= today ? Color.green.opacity(0.8) : Color.green.opacity(0.3))
            .frame(
              width: max(barW - 1, 1),
              height: height * CGFloat(point.spentCumulative) / CGFloat(maxV))
            .offset(x: CGFloat(point.day - 1) * barW)
        }
        Path { path in
          for (i, point) in points.enumerated() {
            let x = CGFloat(i) * barW + barW / 2
            let y = height - height * CGFloat(point.paceCumulative) / CGFloat(maxV)
            if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else {
              path.addLine(to: CGPoint(x: x, y: y))
            }
          }
        }
        .stroke(Color.blue, lineWidth: 2)
      }
      .accessibilityHidden(true)
    }
  }
}

/// Planned (gray) vs spent (green/red) bars per month.
public struct TrendChart: View {
  public var points: [TrendPoint]

  public init(points: [TrendPoint]) {
    self.points = points
  }

  public var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      let n = max(points.count, 1)
      let maxV = max(
        points.map(\.planned).max() ?? 0, points.map(\.spent).max() ?? 0, 1)
      let groupW = width / CGFloat(n)
      HStack(alignment: .bottom, spacing: 0) {
        ForEach(points) { point in
          HStack(alignment: .bottom, spacing: 2) {
            RoundedRectangle(cornerRadius: 2)
              .fill(Color.secondary.opacity(0.5))
              .frame(
                width: (groupW - 8) / 2,
                height: height * CGFloat(point.planned) / CGFloat(maxV))
              .accessibilityHidden(true)
            RoundedRectangle(cornerRadius: 2)
              .fill(point.spent > point.planned ? Color.red : Color.green)
              .frame(
                width: (groupW - 8) / 2,
                height: height * CGFloat(point.spent) / CGFloat(maxV))
              .accessibilityHidden(true)
          }
          .frame(width: groupW - 4)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(
            "\(point.monthKey): planned \(Money.string(cents: point.planned)), spent \(Money.string(cents: point.spent))")
        }
      }
    }
  }
}

/// Minimal balance sparkline.
public struct Sparkline: View {
  public var values: [Int]

  public init(values: [Int]) {
    self.values = values
  }

  public var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      let n = max(values.count, 1)
      let maxV = max(values.max() ?? 0, 1)
      let minV = min(values.min() ?? 0, 0)
      let span = max(maxV - minV, 1)
      Path { path in
        for (i, value) in values.enumerated() {
          let x = n == 1 ? width / 2 : width * CGFloat(i) / CGFloat(n - 1)
          let y = height - height * CGFloat(value - minV) / CGFloat(span)
          if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else {
            path.addLine(to: CGPoint(x: x, y: y))
          }
        }
      }
      .stroke(Color.blue, lineWidth: 2)
      .accessibilityHidden(true)
    }
  }
}

private extension String {
  /// "2026-12" → "Dec".
  var shortMonth: String {
    let parts = split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return self }
    let comps = DateComponents(year: parts[0], month: parts[1])
    guard let date = Calendar.current.date(from: comps) else { return self }
    return date.formatted(.dateTime.month(.abbreviated))
  }
}

extension TrendPoint: Identifiable {
  public var id: String { monthKey }
}
