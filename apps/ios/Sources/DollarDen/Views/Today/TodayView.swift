import Foundation
import SwiftUI

// MARK: - Today digest (plan 14 §4.1)
//
// The glanceable layer: time-aware greeting, month summary, top
// categories, attention list with deep links, recent activity with
// jump-to-edit, and empty/new-household states. Read-only over the store
// (plus coordinator descriptors for the rollover-draft signal).

/// Today tab root. ScrollView + cards (renderer-safe); all numbers route
/// somewhere via `router`.
public struct TodayView: View {
  @ObservedObject var store: BudgetStore
  var coordinator: MonthStore?
  @ObservedObject var router: DenRouter

  public init(store: BudgetStore, coordinator: MonthStore? = nil, router: DenRouter) {
    self.store = store
    self.coordinator = coordinator
    self.router = router
  }

  private var digest: MonthDigest {
    makeMonthDigest(
      month: store.month,
      transactions: store.transactions,
      expungedUnassignedCents: store.expungedUnassignedCents,
      unassignedFundNames: store.unassignedFunds.map(\.category.name),
      rolloverDraftKey: draftKey)
  }

  /// The rollover draft waiting for review (plan 10 → 14): the newest draft
  /// by monthKey, if any. Descriptors append in creation order, so the max
  /// key (not the first match) is the newest draft.
  private var draftKey: String? {
    coordinator?.descriptors.filter { $0.state == .draft }.map(\.monthKey).max()
  }

  private var isNewHousehold: Bool {
    store.month.groups.isEmpty && store.month.plannedIncome == 0
      && store.transactions.isEmpty
  }

  public var body: some View {
    NavigationStack {
      ScrollView {
        contentStack
      }
      .navigationTitle("Today")
    }
  }

  /// Digest column without navigation/scroll chrome, for the screenshot
  /// harness. Public for the harness only.
  public var contentStack: some View {
    // The digest builds ONCE per body evaluation (plan 14 review P1-5):
    // the cards slice it instead of each recomputing sorts/filters.
    let d = digest
    return VStack(spacing: 16) {
      if isNewHousehold {
        welcomeCard
      } else {
        greetingHeader
        summaryCard(digest: d)
        topCategoriesCard(tops: d.topCategories)
        attentionCard(items: d.attention)
        recentsCard(recents: d.recents)
      }
    }
    .padding()
  }

  // MARK: Sections

  private var greetingHeader: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text("\(dayGreeting()), here's your money.")
        .font(.title2.bold())
        .accessibilityAddTraits(.isHeader)
      Text(store.month.monthKey.monthTitle)
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(dayGreeting()). \(store.month.monthKey.monthTitle) summary.")
  }

  private func summaryCard(digest d: MonthDigest) -> some View {
    let income = max(d.plannedIncome, 0)
    let spentFrac = income > 0 ? Double(min(d.spent, income)) / Double(income) : 0
    let assignedFrac = income > 0 ? Double(min(d.assigned, income)) / Double(income) : 0
    return Button {
      router.tab = .budget
    } label: {
      VStack(alignment: .leading, spacing: 8) {
        summaryRow(label: "Planned income", cents: d.plannedIncome)
        summaryRow(label: "Placed", cents: d.assigned)
        summaryRow(label: "Spent", cents: d.spent)
        HStack {
          Text("Ready to place")
            .font(.subheadline)
            .foregroundStyle(.secondary)
          Spacer()
          Text(Money.string(cents: d.leftToAssign))
            .font(.headline)
            .monospacedDigit()
            .foregroundStyle(d.leftToAssign == 0 ? .green : (d.leftToAssign > 0 ? .orange : .red))
        }
        .accessibilityLabel("Ready to place, \(Money.string(cents: d.leftToAssign))")
        GeometryReader { proxy in
          let width = proxy.size.width
          ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4)
              .fill(Color.secondary.opacity(0.2))
              .frame(height: 8)
            RoundedRectangle(cornerRadius: 4)
              .fill(Color.blue.opacity(0.7))
              .frame(width: width * assignedFrac, height: 8)
            RoundedRectangle(cornerRadius: 4)
              .fill(Color.green)
              .frame(width: width * spentFrac, height: 8)
          }
          .frame(height: 8)
        }
        .frame(height: 8)
        .accessibilityHidden(true)
        Text("Placed \(Money.string(cents: d.assigned)) of \(Money.string(cents: d.plannedIncome)) planned; spent \(Money.string(cents: d.spent)).")
          .font(.caption)
          .foregroundStyle(.secondary)
          .accessibilityLabel(
            "Placed \(Money.string(cents: d.assigned)) of \(Money.string(cents: d.plannedIncome)) planned income. Spent \(Money.string(cents: d.spent)).")
        if d.plannedIncome == 0 && d.assigned == 0 && d.spent == 0 {
          Text("Log your first transaction in Track to start your history.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      .padding()
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color.secondary.opacity(0.12))
      )
    }
    .buttonStyle(.plain)
    .accessibilityHint("Open the Budget tab")
  }

  private func summaryRow(label: String, cents: Int) -> some View {
    HStack {
      Text(label)
        .font(.subheadline)
        .foregroundStyle(.secondary)
      Spacer()
      Text(Money.string(cents: cents))
        .font(.subheadline)
        .monospacedDigit()
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(label), \(Money.string(cents: cents))")
  }

  @ViewBuilder
  private func topCategoriesCard(tops: [MonthDigest.TopCategory]) -> some View {
    if !tops.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        Text("Top spending")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        ForEach(tops, id: \.id) { top in
          Button {
            router.showTransactions(TransactionQuery(categoryIDs: [top.id], includeUnassigned: false))
          } label: {
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text(top.name)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                Spacer()
                Text(Money.string(cents: top.spent))
                  .font(.subheadline)
                  .monospacedDigit()
                  .foregroundStyle(.secondary)
              }
              BudgetProgressBar(progress: top.share, tint: .green)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            "\(top.name), spent \(Money.string(cents: top.spent)), \(Int(top.share * 100)) percent of spending. Show transactions.")
        }
      }
      .padding()
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color.secondary.opacity(0.12))
      )
    }
  }

  @ViewBuilder
  private func attentionCard(items: [AttentionItem]) -> some View {
    if !items.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        Text("Needs attention")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        ForEach(items.indices, id: \.self) { index in
          attentionRow(items[index])
          if index != items.count - 1 {
            Divider()
          }
        }
      }
      .padding()
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color.orange.opacity(0.1))
      )
    }
  }

  private func attentionRow(_ item: AttentionItem) -> some View {
    Button {
      switch item {
      case .overspent:
        router.tab = .budget
      case .unassignedFunds:
        router.tab = .accounts
      case .pending:
        router.showTransactions(TransactionQuery(scope: .pendingOnly))
      case .rolloverDraft(let key):
        router.monthKey = key
        router.tab = .budget
      }
    } label: {
      HStack(spacing: 10) {
        Image(systemName: attentionIcon(item))
          .foregroundStyle(.orange)
          .frame(width: 24)
          .accessibilityHidden(true)
        Text(attentionCopy(item))
          .font(.subheadline)
          .foregroundStyle(.primary)
          .multilineTextAlignment(.leading)
        Spacer()
        Image(systemName: "chevron.right")
          .font(.caption)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
      .padding(.vertical, 4)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(attentionCopy(item)). Open.")
  }

  private func attentionIcon(_ item: AttentionItem) -> String {
    switch item {
    case .overspent: return "exclamationmark.circle"
    case .unassignedFunds: return "tray.and.arrow.down"
    case .pending: return "circle.dashed"
    case .rolloverDraft: return "pencil.circle"
    }
  }

  private func attentionCopy(_ item: AttentionItem) -> String {
    switch item {
    case .overspent(let ids):
      return "\(ids.count) categor\(ids.count == 1 ? "y" : "ies") overspent — cover the gap"
    case .unassignedFunds(let names):
      return "\(names.count) fund\(names.count == 1 ? "" : "s") still need a home (\(names.joined(separator: ", ")))"
    case .pending(let count):
      return "\(count) transaction\(count == 1 ? "" : "s") waiting to clear"
    case .rolloverDraft(let key):
      return "Review the \(key.monthTitle) rollover draft"
    }
  }

  @ViewBuilder
  private func recentsCard(recents: [BudgetTransaction]) -> some View {
    if !recents.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("Recent activity")
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
          Spacer()
          Button("See all") { router.tab = .track }
            .font(.footnote.bold())
            .foregroundStyle(.blue)
            .buttonStyle(.plain)
        }
        ForEach(recents) { tx in
          Button {
            router.editTransaction(tx.id)
          } label: {
            HStack {
              VStack(alignment: .leading, spacing: 1) {
                Text(tx.payee)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                Text(tx.date.formatted(.dateTime.month(.abbreviated).day()))
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              Spacer()
              Text(Money.string(cents: tx.amountCents))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.primary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("\(tx.payee), \(Money.string(cents: tx.amountCents)). Edit.")
          if tx.id != recents.last?.id {
            Divider()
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

  private var welcomeCard: some View {
    VStack(spacing: 10) {
      Image(systemName: "sunrise")
        .font(.largeTitle)
        .foregroundStyle(.secondary)
      Text("\(dayGreeting())! Let's set up your Den.")
        .font(.headline)
      Text("Start with planned income in the Budget tab, log spending in Track, and come back here for a daily glance.")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      Button("Open Budget") { router.tab = .budget }
        .font(.footnote.bold())
        .foregroundStyle(.green)
        .buttonStyle(.plain)
        .padding(.top, 4)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 24)
    .padding(.horizontal)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
  }
}

private extension String {
  /// "2026-12" → "December 2026".
  var monthTitle: String {
    let parts = split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return self }
    let comps = DateComponents(year: parts[0], month: parts[1])
    guard let date = Calendar.current.date(from: comps) else { return self }
    return date.formatted(.dateTime.year().month(.wide))
  }
}
