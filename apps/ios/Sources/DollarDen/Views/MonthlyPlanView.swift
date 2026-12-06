import SwiftUI

/// iOS-only decimal pad, no-op on other platforms (keeps `swift build`
/// working on macOS where `keyboardType` is unavailable).
extension View {
  @ViewBuilder
  func decimalKeyboard() -> some View {
    #if os(iOS)
      self.keyboardType(.decimalPad)
    #else
      self
    #endif
  }

  /// iOS-only autocapitalization suppression, no-op elsewhere.
  @ViewBuilder
  func neverAutocapitalize() -> some View {
    #if os(iOS)
      self.textInputAutocapitalization(.never)
    #else
      self
    #endif
  }
}

/// EveryDollar-style zero-based monthly plan:
/// income → assign every dollar → track → cover overspending.
///
/// The tab bar stays small: Budget (hero home) / Track / Settings.
/// Covering overspending happens inline on the Budget tab via a
/// "Move money" sheet instead of a separate tab.
public struct MonthlyPlanView: View {
  @ObservedObject var store: BudgetStore
  @ObservedObject var outbox: OutboxStore
  @ObservedObject var session: SessionManager

  public init(store: BudgetStore, outbox: OutboxStore, session: SessionManager) {
    self.store = store
    self.outbox = outbox
    self.session = session
  }

  public var body: some View {
    TabView {
      BudgetHomeView(store: store)
        .tabItem { Label("Budget", systemImage: "chart.pie") }
      TransactionsView(store: store)
        .tabItem { Label("Track", systemImage: "arrow.left.arrow.right") }
      SettingsView(store: store, outbox: outbox, session: session)
        .tabItem { Label("Settings", systemImage: "gear") }
    }
  }
}

// MARK: - Budget home (EveryDollar hero)

/// Single Budget home tab: month title + "Left to Budget" banner,
/// Planned / Spent / Remaining summary, paycheck income row, then
/// collapsible category groups with per-category assign + track rows.
public struct BudgetHomeView: View {
  @ObservedObject var store: BudgetStore
  @State private var editingIncome = false
  @State private var editingCategory: BudgetCategory?
  @State private var coveringCategory: BudgetCategory?
  @State private var collapsedGroups = Set<UUID>()

  public init(store: BudgetStore) { self.store = store }

  public var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          leftToBudgetBanner
          summaryCard
          incomeCard
          if store.month.groups.isEmpty {
            emptyPlanCard
          } else {
            overspentCard
            ForEach(store.month.groups) { group in
              groupCard(group)
            }
          }
        }
        .padding()
      }
      .navigationTitle(monthTitle(store.month.monthKey))
      .sheet(isPresented: $editingIncome) {
        EditIncomeSheet(store: store)
      }
      .sheet(item: $editingCategory) { category in
        EditPlannedSheet(store: store, category: category)
      }
      .sheet(item: $coveringCategory) { category in
        MoveMoneySheet(store: store, target: category)
      }
    }
  }

  // MARK: Hero banner — the zero-based answer: plannedIncome - totalPlanned.

  private var leftToBudgetBanner: some View {
    let left = EnvelopeMath.leftToAssign(store.month)
    return VStack(spacing: 4) {
      Text("Left to Budget")
        .font(.subheadline)
        .foregroundStyle(.secondary)
      Text(Money.string(cents: left))
        .font(.largeTitle.bold())
        .monospacedDigit()
        .foregroundStyle(bannerColor(left))
        .accessibilityLabel("Left to budget, \(Money.string(cents: left))")
      Text(bannerMessage(left))
        .font(.footnote)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 20)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
  }

  private func bannerColor(_ left: Int) -> Color {
    if left == 0 { return .green }
    if left > 0 { return .orange }
    return .red
  }

  private func bannerMessage(_ left: Int) -> String {
    if left == 0 { return "Every dollar has a job 🎉" }
    if left > 0 { return "\(Money.string(cents: left)) still needs a job" }
    return "Over-assigned by \(Money.string(cents: -left)) — move money to cover it"
  }

  // MARK: Planned / Spent / Remaining + overall progress.

  private var summaryCard: some View {
    let planned = EnvelopeMath.totalPlanned(store.month)
    let spent = EnvelopeMath.totalSpentIncludingUnassigned(
      store.month, transactions: store.transactions)
    let remaining = planned - spent
    let progress = planned > 0 ? Double(spent) / Double(planned) : 0
    return VStack(alignment: .leading, spacing: 8) {
      HStack {
        summaryStat(label: "Planned", cents: planned)
        Spacer()
        summaryStat(label: "Spent", cents: spent)
        Spacer()
        summaryStat(label: "Remaining", cents: remaining, tintRedWhenNegative: true)
      }
      ProgressView(value: min(max(progress, 0), 1))
        .tint(.green)
        .accessibilityLabel("Spent \(Money.string(cents: spent)) of \(Money.string(cents: planned)) planned")
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
  }

  private func summaryStat(label: String, cents: Int, tintRedWhenNegative: Bool = false) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(label)
        .font(.caption)
        .foregroundStyle(.secondary)
      Text(Money.string(cents: cents))
        .font(.headline)
        .monospacedDigit()
        .foregroundStyle(tintRedWhenNegative && cents < 0 ? .red : .primary)
    }
  }

  // MARK: Paycheck planning — income row at the top.

  private var incomeCard: some View {
    Button { editingIncome = true } label: {
      HStack {
        Label("Planned income", systemImage: "dollarsign.circle")
          .foregroundStyle(.primary)
        Spacer()
        Text(Money.string(cents: store.month.plannedIncome))
          .font(.headline)
          .monospacedDigit()
          .foregroundStyle(.primary)
        Image(systemName: "chevron.right")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .padding()
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color.secondary.opacity(0.12))
      )
    }
    .buttonStyle(.plain)
    .accessibilityHint("Edit planned income")
  }

  // MARK: Overspent summary — calm when clear, actionable when not.

  @ViewBuilder
  private var overspentCard: some View {
    let overspent = EnvelopeMath.overspentCategories(store.month)
    if overspent.isEmpty {
      Label("Nothing overspent — every dollar has a job.", systemImage: "checkmark.circle")
        .font(.footnote)
        .foregroundStyle(.green)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(
          RoundedRectangle(cornerRadius: 12)
            .fill(Color.secondary.opacity(0.12))
        )
    } else {
      VStack(alignment: .leading, spacing: 8) {
        Label("Overspent — move money to cover", systemImage: "exclamationmark.circle")
          .font(.subheadline.bold())
          .foregroundStyle(.red)
        ForEach(overspent) { category in
          HStack {
            VStack(alignment: .leading) {
              Text(category.name).font(.subheadline.bold())
              Text("Over by \(Money.string(cents: category.spent - category.planned))")
                .font(.footnote)
                .foregroundStyle(.red)
            }
            Spacer()
            Button("Move money") { coveringCategory = category }
              .font(.footnote.bold())
          }
          Divider()
        }
      }
      .padding()
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color.secondary.opacity(0.12))
      )
    }
  }

  // MARK: Collapsible category groups.

  private func groupCard(_ group: CategoryGroup) -> some View {
    let planned = group.categories.reduce(0) { $0 + $1.planned }
    let spent = group.categories.reduce(0) { $0 + $1.spent }
    let collapsed = collapsedGroups.contains(group.id)
    return VStack(alignment: .leading, spacing: 0) {
      Button {
        if collapsed { collapsedGroups.remove(group.id) } else { collapsedGroups.insert(group.id) }
      } label: {
        HStack {
          Image(systemName: collapsed ? "chevron.right" : "chevron.down")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(width: 16)
          Text(group.name)
            .font(.headline)
            .foregroundStyle(.primary)
          Spacer()
          VStack(alignment: .trailing, spacing: 2) {
            Text(Money.string(cents: planned))
              .font(.subheadline.bold())
              .monospacedDigit()
              .foregroundStyle(.primary)
            Text("spent \(Money.string(cents: spent))")
              .font(.caption)
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }
        }
        .padding()
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityHint(collapsed ? "Expand \(group.name)" : "Collapse \(group.name)")

      if !collapsed {
        Divider().padding(.horizontal)
        ForEach(group.categories) { category in
          categoryRow(category)
          if category.id != group.categories.last?.id {
            Divider().padding(.leading)
          }
        }
      }
    }
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
  }

  private func categoryRow(_ category: BudgetCategory) -> some View {
    let progress = category.planned > 0 ? Double(category.spent) / Double(category.planned) : 0
    return VStack(alignment: .leading, spacing: 6) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text(category.name)
            .font(.subheadline)
          Text("spent \(Money.string(cents: category.spent)) · \(Money.string(cents: category.remaining)) left")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(category.isOverspent ? .red : .secondary)
        }
        Spacer()
        Button {
          if category.isOverspent { coveringCategory = category } else { editingCategory = category }
        } label: {
          Text(Money.string(cents: category.planned))
            .font(.subheadline.bold())
            .monospacedDigit()
            .foregroundStyle(category.isOverspent ? .red : .primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
              RoundedRectangle(cornerRadius: 8)
                .fill(Color.secondary.opacity(0.15))
            )
        }
        .buttonStyle(.plain)
        .accessibilityHint(category.isOverspent ? "Move money to cover \(category.name)" : "Edit planned amount for \(category.name)")
      }
      ProgressView(value: min(max(progress, 0), 1))
        .tint(category.isOverspent ? .red : .green)
    }
    .padding(.horizontal)
    .padding(.vertical, 8)
  }

  // MARK: Empty state.

  private var emptyPlanCard: some View {
    VStack(spacing: 8) {
      Image(systemName: "list.bullet.rectangle")
        .font(.largeTitle)
        .foregroundStyle(.secondary)
      Text("Assign your first dollar")
        .font(.headline)
      Text("Set your planned income above, then add categories in the web app and give every dollar a job.")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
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

// MARK: - Sheets (edit income / planned / move money)

/// Maximum representable amount: $99,999,999.99 in cents.
/// Anything larger is rejected by `centsFromDollars` (never traps on Int conversion).
public let maxAmountCents: Int = 9_999_999_999

/// Parse a dollars string ("4500.00") into integer cents.
///
/// Locale-aware: the device decimal/grouping separators are normalized to "."
/// before parsing. `Decimal`-based with a sane cap (`maxAmountCents`);
/// infinities/NaN and anything unparseable return nil.
func centsFromDollars(_ text: String) -> Int? {
  var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !s.isEmpty else { return nil }
  s = s.replacingOccurrences(of: "\u{00A0}", with: "")
  s = s.replacingOccurrences(of: " ", with: "")
  guard !s.isEmpty else { return nil }
  let decimalSep = Locale.current.decimalSeparator ?? "."
  let groupingSep = Locale.current.groupingSeparator ?? ""
  if !groupingSep.isEmpty, groupingSep != decimalSep {
    s = s.replacingOccurrences(of: groupingSep, with: "")
  }
  if decimalSep != "." {
    s = s.replacingOccurrences(of: decimalSep, with: ".")
  }
  guard !s.isEmpty else { return nil }
  guard let decimal = Decimal(string: s), !decimal.isNaN, decimal >= 0 else { return nil }
  let centsNumber = (decimal * 100) as NSDecimalNumber
  if centsNumber == NSDecimalNumber.notANumber { return nil }
  let asDouble = centsNumber.doubleValue
  guard asDouble.isFinite, asDouble >= 0, asDouble <= Double(maxAmountCents) else { return nil }
  let cents = centsNumber.int64Value
  guard cents >= 0, cents <= Int64(maxAmountCents) else { return nil }
  return Int(cents)
}

/// "2026-12" → "December 2026" (falls back to the raw key).
func monthTitle(_ monthKey: String) -> String {
  let parts = monthKey.split(separator: "-").compactMap { Int($0) }
  guard parts.count == 2 else { return monthKey }
  let comps = DateComponents(year: parts[0], month: parts[1])
  guard let date = Calendar.current.date(from: comps) else { return monthKey }
  return date.formatted(.dateTime.year().month(.wide))
}

private struct EditIncomeSheet: View {
  @ObservedObject var store: BudgetStore
  @Environment(\.dismiss) private var dismiss
  @State private var draft: String = ""

  var body: some View {
    NavigationStack {
      Form {
        Section("Planned income") {
          TextField("e.g. 4500.00", text: $draft)
            .decimalKeyboard()
        }
        Section {
          Text("Left to Budget updates as soon as you save — assign every dollar until it reaches zero.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Planned income")
      .onAppear {
        draft = String(format: "%.2f", Double(store.month.plannedIncome) / 100.0)
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            if let cents = centsFromDollars(draft) {
              store.setPlannedIncome(cents)
              dismiss()
            }
          }
          .disabled(centsFromDollars(draft) == nil)
        }
      }
    }
  }
}

private struct EditPlannedSheet: View {
  @ObservedObject var store: BudgetStore
  let category: BudgetCategory
  @Environment(\.dismiss) private var dismiss
  @State private var draft: String = ""

  var body: some View {
    NavigationStack {
      Form {
        Section("Planned for \(category.name)") {
          TextField("e.g. 600.00", text: $draft)
            .decimalKeyboard()
        }
        Section {
          Text("Spent \(Money.string(cents: category.spent)) so far — remaining updates automatically.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Assign dollars")
      .onAppear {
        draft = String(format: "%.2f", Double(category.planned) / 100.0)
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            if let cents = centsFromDollars(draft) {
              store.setPlanned(categoryID: category.id, cents: cents)
              dismiss()
            }
          }
          .disabled(centsFromDollars(draft) == nil)
        }
      }
    }
  }
}

/// Inline "cover overspending" sheet: pick a source category with room
/// and an amount, then call `store.coverOverspending` (no separate tab).
public struct MoveMoneySheet: View {
  @ObservedObject var store: BudgetStore
  let target: BudgetCategory
  @Environment(\.dismiss) private var dismiss
  @State private var sourceID: UUID?
  @State private var amount = ""

  public init(store: BudgetStore, target: BudgetCategory) {
    self.store = store
    self.target = target
  }

  private var allCategories: [BudgetCategory] {
    store.month.groups.flatMap(\.categories)
  }

  private var needed: Int { target.spent - target.planned }

  private var sources: [BudgetCategory] {
    allCategories.filter { $0.id != target.id && $0.remaining > 0 }
  }

  private var selectedSource: BudgetCategory? {
    guard let sourceID else { return nil }
    return allCategories.first(where: { $0.id == sourceID })
  }

  /// Most that can move: limited by BOTH what the source has left AND what
  /// the target still needs. The store clamps defensively too; the UI enforces.
  private var moveCap: Int {
    guard let source = selectedSource else { return 0 }
    return min(source.remaining, max(0, target.spent - target.planned))
  }

  private var moveCents: Int? { centsFromDollars(amount) }

  private var canMove: Bool {
    guard sourceID != nil, let cents = moveCents else { return false }
    return cents > 0 && cents <= moveCap
  }

  public var body: some View {
    NavigationStack {
      Form {
        Section("Cover \(target.name)") {
          Text("Over by \(Money.string(cents: max(needed, 0))) — move planned money from a category with room.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        Section("From") {
          if sources.isEmpty {
            Text("No category has room right now. Lower a planned amount first.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            Picker("Source category", selection: $sourceID) {
              Text("Choose a category").tag(nil as UUID?)
              ForEach(sources) { source in
                Text("\(source.name) (\(Money.string(cents: source.remaining)) available)").tag(source.id as UUID?)
              }
            }
          }
        }
        Section("Amount") {
          TextField("e.g. \(String(format: "%.2f", Double(max(needed, 0)) / 100.0))", text: $amount)
            .decimalKeyboard()
            .onAppear {
              amount = String(format: "%.2f", Double(max(needed, 0)) / 100.0)
            }
          if sourceID != nil {
            Text("Up to \(Money.string(cents: moveCap)) — limited by \(selectedSource?.name ?? "source")'s remaining and what \(target.name) still needs.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            Text("Choose a source category to see the most you can move.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
          if let cents = moveCents, cents > moveCap, sourceID != nil {
            Text("That exceeds the \(Money.string(cents: moveCap)) max.")
              .font(.footnote)
              .foregroundStyle(.red)
          }
        }
      }
      .navigationTitle("Move money")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Move") {
            if let sourceID, let cents = moveCents, cents > 0, cents <= moveCap {
              store.coverOverspending(from: sourceID, to: target.id, cents: cents)
              dismiss()
            }
          }
          .disabled(!canMove)
        }
      }
    }
  }
}
