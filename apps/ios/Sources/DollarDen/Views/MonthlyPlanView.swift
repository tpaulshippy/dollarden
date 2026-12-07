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
      BudgetHomeView(store: store, outbox: outbox)
        .tabItem { Label("Budget", systemImage: "chart.pie") }
      TransactionsView(store: store)
        .tabItem { Label("Track", systemImage: "arrow.left.arrow.right") }
      SettingsView(store: store, outbox: outbox, session: session)
        .tabItem { Label("Settings", systemImage: "gear") }
    }
  }
}

// MARK: - Budget home (EveryDollar hero)

/// Budget home tab: month title + "Left to Budget" banner, Planned / Spent /
/// Remaining summary, paycheck income row, then collapsible category groups
/// with per-category assign + track rows. Also surfaces snapshot/outbox
/// load + persist failures (read-only: the stores expose them, this view only
/// reads) as a dismissible banner so failures are never silent.
public struct BudgetHomeView: View {
  @ObservedObject var store: BudgetStore
  @ObservedObject var outbox: OutboxStore
  @State private var editingIncome = false
  @State private var editingCategory: BudgetCategory?
  @State private var coveringCategory: BudgetCategory?
  @State private var collapsedGroups = Set<UUID>()
  @State private var errorBannerDismissed = false

  public init(store: BudgetStore, outbox: OutboxStore) {
    self.store = store
    self.outbox = outbox
  }

  /// First unsettled failure across the snapshot and outbox stores, if any.
  private var syncErrorMessage: String? {
    store.lastLoadError ?? outbox.lastLoadError ?? outbox.lastPersistError
  }

  public var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          if let message = syncErrorMessage, !errorBannerDismissed {
            errorBanner(message)
          }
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
      .onChange(of: syncErrorMessage) { _, _ in errorBannerDismissed = false }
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

  /// Dismissible failure banner (snapshot/outbox load or persist error).
  /// Dismissal is view-local state; the underlying store error is untouched.
  private func errorBanner(_ message: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: "exclamationmark.triangle")
        .foregroundStyle(.red)
      Text(message)
        .font(.footnote)
        .foregroundStyle(.primary)
      Spacer()
      Button { errorBannerDismissed = true } label: {
        Image(systemName: "xmark")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Dismiss sync error")
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.red.opacity(0.12))
    )
  }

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
    // Historical spend: assigned spend folded into categories, plus
    // unassigned rows still in the register, plus unassigned spend whose
    // rows were expunged from the trash (preserved via the ledger so
    // emptying the trash never refunds the summary).
    let spent = EnvelopeMath.totalSpentIncludingUnassigned(
      store.month, transactions: store.transactions) + store.expungedUnassignedCents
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

/// Locale-aware dollars text for prefilling amount fields (2 fraction digits,
/// current locale), so prefilled text always round-trips through
/// `centsFromDollars` — including in comma-decimal locales where a hardcoded
/// "%.2f" string would misparse ("." reads as grouping there).
func dollarsText(cents: Int) -> String {
  let formatter = NumberFormatter()
  formatter.locale = Locale.current
  formatter.numberStyle = .decimal
  formatter.minimumFractionDigits = 2
  formatter.maximumFractionDigits = 2
  if let text = formatter.string(from: NSNumber(value: Double(cents) / 100.0)) {
    return text
  }
  return String(format: "%.2f", Double(cents) / 100.0)
}

/// Parse a dollars string ("4500.00") into integer cents.
///
/// Locale-aware: the device decimal/grouping separators determine how input
/// is read, so amount fields must be prefilled with `dollarsText(cents:)`.
/// Grouping separators must be correctly placed (`1,234`, never `1,,234` or
/// `12,34`); anything else — letters, trailing garbage (`12abc`), exponents
/// (`1e20`), extra separators — returns nil. Fractional cents round to the
/// nearest cent (`.plain`/half-up: `1.999` → 200, `1.994` → 199).
/// `Decimal`-based with a sane cap (`maxAmountCents`); infinities/NaN and
/// anything unparseable return nil.
///
/// `signed` (cubic PR #11) additionally accepts one leading `-` (the account
/// starting-balance field, where overdrawn accounts are real) or `+`. The
/// magnitude rules are unchanged; `-0` parses as `0`. Callers that must stay
/// non-negative keep the default.
func centsFromDollars(_ text: String, signed: Bool = false) -> Int? {
  var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !s.isEmpty else { return nil }
  var negative = false
  if signed {
    if s.hasPrefix("-") {
      negative = true
      s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
    } else if s.hasPrefix("+") {
      s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }
  var decimalSep = Locale.current.decimalSeparator ?? "."
  if decimalSep.isEmpty { decimalSep = "." }
  let groupingSep = Locale.current.groupingSeparator ?? ""
  let hasGrouping = !groupingSep.isEmpty && groupingSep != decimalSep

  // Space-like characters (regular space, NBSP, narrow NBSP, thin space) are
  // grouping separators in some locales (e.g. fr-FR) and visual noise in
  // others. Normalize them to the locale grouping separator when it is
  // space-like so placement gets validated strictly; otherwise drop them.
  let spaceVariants = [" ", "\u{00A0}", "\u{202F}", "\u{2009}"] // space, NBSP, narrow NBSP, thin space
  let groupingIsSpace = hasGrouping && spaceVariants.contains(groupingSep)
  for variant in spaceVariants
  where variant != decimalSep && (!hasGrouping || variant != groupingSep) {
    s = s.replacingOccurrences(of: variant, with: groupingIsSpace ? groupingSep : "")
  }
  guard !s.isEmpty else { return nil }

  // Full-string validation: only ASCII digits plus the two locale separators.
  // This rejects trailing garbage ("12abc"), exponents ("1e20"), signs
  // ("-5"), and words ("inf", "nan") with no second pass needed.
  var digitCount = 0
  for ch in s {
    if ch.isASCII && ch.isNumber {
      digitCount += 1
    } else {
      let token = String(ch)
      if token != decimalSep && (!hasGrouping || token != groupingSep) {
        return nil
      }
    }
  }
  guard digitCount > 0 else { return nil }

  // At most one decimal separator; the fraction is digits only (it may be
  // empty, so a trailing separator reads as whole dollars).
  let parts = s.components(separatedBy: decimalSep)
  guard parts.count <= 2 else { return nil }
  var intPart = parts[0]
  let fracPart = parts.count == 2 ? parts[1] : ""
  guard fracPart.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }

  // Grouping separators must sit in valid thousands positions: 1–3 leading
  // digits followed by groups of exactly 3.
  if hasGrouping, intPart.contains(groupingSep) {
    let groups = intPart.components(separatedBy: groupingSep)
    guard groups.count >= 2,
      let first = groups.first,
      (1...3).contains(first.count),
      first.allSatisfy({ $0.isASCII && $0.isNumber })
    else { return nil }
    for group in groups.dropFirst() {
      guard group.count == 3, group.allSatisfy({ $0.isASCII && $0.isNumber }) else {
        return nil
      }
    }
    intPart = groups.joined()
  }
  guard intPart.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }

  // Normalized form is now strictly digits with at most one "." — safe for
  // Decimal(string:) with no residual locale dependence.
  let normalized = "\(intPart.isEmpty ? "0" : intPart)\(parts.count == 2 ? ".\(fracPart)" : "")"
  guard let decimal = Decimal(string: normalized), !decimal.isNaN, decimal >= 0 else {
    return nil
  }
  // Round fractional cents to the nearest cent instead of truncating
  // (1.999 → 200, 1.994 → 199).
  let scaled = decimal * 100
  var rounded = Decimal()
  var mutable = scaled
  NSDecimalRound(&rounded, &mutable, 0, .plain)
  let centsNumber = NSDecimalNumber(decimal: rounded)
  if centsNumber == NSDecimalNumber.notANumber { return nil }
  let asDouble = centsNumber.doubleValue
  guard asDouble.isFinite, asDouble >= 0, asDouble <= Double(maxAmountCents) else { return nil }
  let cents = centsNumber.int64Value
  guard cents >= 0, cents <= Int64(maxAmountCents) else { return nil }
  let magnitude = Int(cents)
  return negative ? -magnitude : magnitude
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
        draft = dollarsText(cents: store.month.plannedIncome)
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
        draft = dollarsText(cents: category.planned)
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
          TextField("e.g. \(dollarsText(cents: max(needed, 0)))", text: $amount)
            .decimalKeyboard()
            .onAppear {
              amount = dollarsText(cents: max(needed, 0))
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
