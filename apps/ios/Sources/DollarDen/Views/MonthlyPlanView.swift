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
  @State private var showingAddIncome = false
  @State private var selectedExpectation: IncomeExpectation?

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

  /// Income card (plan 05): legacy scalar row while no line items exist;
  /// per-expectation line items (planned / received / remaining + progress,
  /// hold state) with Add once the month graduates to paychecks.
  @ViewBuilder
  private var incomeCard: some View {
    if store.liveExpectations.isEmpty {
      // Scalar path (legacy months): edit the scalar, or add the first
      // line item (cubic PR #12 — without this, the new-category fallback
      // in AddIncomeSheet is unreachable for new budgets).
      VStack(alignment: .leading, spacing: 0) {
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
        }
        .buttonStyle(.plain)
        .accessibilityHint("Edit planned income")
        Divider().padding(.horizontal)
        Button { showingAddIncome = true } label: {
          HStack {
            Label("Add Income", systemImage: "plus.circle")
              .foregroundStyle(.green)
            Spacer()
          }
          .padding()
        }
        .buttonStyle(.plain)
        .accessibilityHint("Add the first expected paycheck")
      }
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color.secondary.opacity(0.12))
      )
    } else {
      incomeLineItemsCard
    }
  }

  /// Per-paycheck line items (plan 05 §3.3): each row shows the Planned /
  /// Received / Remaining lens with progress; tapping opens the paycheck
  /// detail. Held items badge explicitly (excluded from this month).
  private var incomeLineItemsCard: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Label("Income", systemImage: "dollarsign.circle")
          .font(.headline)
          .foregroundStyle(.primary)
        Spacer()
        Text(Money.string(cents: store.effectivePlannedIncome))
          .font(.headline)
          .monospacedDigit()
          .foregroundStyle(.primary)
          .accessibilityLabel(
            "Planned income, \(Money.string(cents: store.effectivePlannedIncome))")
        Button { showingAddIncome = true } label: {
          Image(systemName: "plus.circle.fill")
            .font(.title3)
            .foregroundStyle(.green)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add income")
      }
      .padding()
      ForEach(store.liveExpectations) { expectation in
        Divider().padding(.horizontal)
        incomeRow(expectation)
      }
      if store.heldForNextMonthTotal > 0 {
        Divider().padding(.horizontal)
        Text(
          "\(Money.string(cents: store.heldForNextMonthTotal)) held for next month"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal)
        .padding(.vertical, 8)
      }
    }
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
    .sheet(isPresented: $showingAddIncome) {
      AddIncomeSheet(store: store)
    }
    .sheet(item: $selectedExpectation) { expectation in
      IncomeDetailSheet(store: store, expectationID: expectation.id)
    }
  }

  private func incomeRow(_ expectation: IncomeExpectation) -> some View {
    let received = store.receivedAmount(for: expectation)
    let remaining = expectation.expectedAmount - received
    let progress =
      expectation.expectedAmount > 0
      ? Double(received) / Double(expectation.expectedAmount) : 0
    return Button { selectedExpectation = expectation } label: {
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
              Text(expectation.name)
                .font(.subheadline)
                .foregroundStyle(.primary)
              if expectation.heldForNextMonth {
                Text("Held")
                  .font(.caption2.bold())
                  .padding(.horizontal, 6)
                  .padding(.vertical, 2)
                  .background(
                    RoundedRectangle(cornerRadius: 6)
                      .fill(Color.orange.opacity(0.2)))
                  .foregroundStyle(.orange)
              }
            }
            Text("received \(Money.string(cents: received)) of \(Money.string(cents: expectation.expectedAmount))")
              .font(.caption)
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }
          Spacer()
          VStack(alignment: .trailing, spacing: 2) {
            Text(Money.string(cents: remaining))
              .font(.subheadline.bold())
              .monospacedDigit()
              .foregroundStyle(remaining < 0 ? .red : .primary)
            Text("left")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        ProgressView(value: min(max(progress, 0), 1))
          .tint(.green)
      }
      .padding(.horizontal)
      .padding(.vertical, 8)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(
      "\(expectation.name), received \(Money.string(cents: received)) of \(Money.string(cents: expectation.expectedAmount)), \(Money.string(cents: remaining)) left"
    )
    .accessibilityHint("Show paycheck detail")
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
            Text(group.isIncomeGroup ? "received \(Money.string(cents: spent))" : "spent \(Money.string(cents: spent))")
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
          categoryRow(category, income: group.isIncomeGroup)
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

  /// Income rows (plan 05) show received wording and no assign affordance
  /// (income planned lives on expectations); expense rows keep the
  /// spent/remaining lens with inline assign/cover.
  private func categoryRow(_ category: BudgetCategory, income: Bool = false) -> some View {
    let progress = category.planned > 0 ? Double(category.spent) / Double(category.planned) : 0
    return VStack(alignment: .leading, spacing: 6) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text(category.name)
            .font(.subheadline)
          if income {
            Text("received \(Money.string(cents: category.spent))")
              .font(.caption)
              .monospacedDigit()
              .foregroundStyle(.secondary)
          } else {
            Text("spent \(Money.string(cents: category.spent)) · \(Money.string(cents: category.remaining)) left")
              .font(.caption)
              .monospacedDigit()
              .foregroundStyle(category.isOverspent ? .red : .secondary)
          }
        }
        Spacer()
        if income {
          Text(Money.string(cents: category.spent))
            .font(.subheadline.bold())
            .monospacedDigit()
            .foregroundStyle(.green)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .accessibilityLabel("\(category.name), received \(Money.string(cents: category.spent))")
        } else {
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
      }
      ProgressView(value: min(max(income && category.planned == 0 && category.spent > 0 ? 1 : progress, 0), 1))
        .tint(income ? .green : (category.isOverspent ? .red : .green))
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

/// Add Income sheet (plan 05 §3.3): creates an EXPECTATION (name + amount +
/// optional date), not just a scalar bump. The category picker lists every
/// known category (income-group first); months with no categories at all
/// take a new income-category name and create it on save.
struct AddIncomeSheet: View {
  @ObservedObject var store: BudgetStore
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var amount = ""
  @State private var hasDate = false
  @State private var date = Date()
  @State private var categoryID: UUID?
  @State private var newCategoryName = ""

  private var incomeCategories: [BudgetCategory] {
    store.month.groups.filter {
      CategoryGroup.isIncomeGroupName($0.name)
    }.flatMap(\.categories)
  }

  private var amountCents: Int? {
    guard let cents = centsFromDollars(amount), cents > 0 else { return nil }
    return cents
  }

  private var resolvedCategoryName: String {
    newCategoryName.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// The picked category already backs another live paycheck (cubic PR #12:
  /// one category per row) — Save stays off with a hint.
  private var pickedOccupied: Bool {
    guard resolvedCategoryName.isEmpty, let picked = categoryID else { return false }
    return store.expectationExists(forCategory: picked)
  }

  private var monthRange: ClosedRange<Date>? {
    let parts = store.month.monthKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return nil }
    var comps = DateComponents()
    comps.year = parts[0]
    comps.month = parts[1]
    comps.day = 1
    let calendar = Calendar.current
    guard let start = calendar.date(from: comps),
      let next = calendar.date(byAdding: .month, value: 1, to: start)
    else { return nil }
    return start...(next.addingTimeInterval(-1))
  }

  private var isValid: Bool {
    !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && amountCents != nil
      && !pickedOccupied
      && (categoryID != nil || !resolvedCategoryName.isEmpty)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section("Paycheck") {
          TextField("Name (e.g. Paycheck)", text: $name)
          TextField("Expected amount", text: $amount)
            .decimalKeyboard()
        }
        Section("Category") {
          // Income-group categories only (cubic PR #12): binding an expense
          // category would count its spending as income received. One
          // category backs one live row, so a fresh name is usually right.
          if !incomeCategories.isEmpty {
            Picker("Income category", selection: $categoryID) {
              ForEach(incomeCategories) { category in
                Text(category.name).tag(category.id as UUID?)
              }
            }
            if pickedOccupied {
              Text("That category already backs a live paycheck — pick another or enter a new name below.")
                .font(.footnote)
                .foregroundStyle(.orange)
            }
          }
          TextField("Or new income category", text: $newCategoryName)
          if incomeCategories.isEmpty {
            Text("No income categories yet — this creates one in a new Income group.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        Section("Expected date") {
          Toggle("Specific date", isOn: $hasDate)
          if hasDate {
            // Month-scoped rows (cubic PR #12): the picker cannot leave
            // the month (the store clamps API misuse to nil the same way).
            if let range = monthRange {
              DatePicker("Pay date", selection: $date, in: range, displayedComponents: .date)
            } else {
              DatePicker("Pay date", selection: $date, displayedComponents: .date)
            }
          } else {
            Text("Any time this month.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
      }
      .navigationTitle("Add income")
      .onAppear {
        if categoryID == nil {
          // Prefer an untracked income category so Save is valid immediately.
          categoryID = incomeCategories.first(where: { cat in
            !store.expectationExists(forCategory: cat.id)
          })?.id ?? incomeCategories.first?.id
        }
        if let range = monthRange {
          date = min(max(date, range.lowerBound), range.upperBound)
        }
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            guard let cents = amountCents else { return }
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else { return }
            let catID: UUID?
            if !resolvedCategoryName.isEmpty {
              catID = store.ensureIncomeCategory(named: resolvedCategoryName)
            } else {
              catID = categoryID
            }
            guard let catID else { return }
            if store.addIncomeExpectation(
              name: trimmedName, incomeCategoryID: catID,
              expectedAmount: cents, expectedDate: hasDate ? date : nil) != nil
            {
              dismiss()
            }
          }
          .disabled(!isValid)
        }
      }
    }
  }
}

/// Paycheck detail (plan 05 §2): Remaining hero, received-of-expected
/// subtitle, expected-date row, hold toggle, Activity This Month (actuals +
/// the plan row) with a remaining footer.
struct IncomeDetailSheet: View {
  @ObservedObject var store: BudgetStore
  let expectationID: UUID
  @Environment(\.dismiss) private var dismiss

  private var expectation: IncomeExpectation? {
    store.liveExpectations.first(where: { $0.id == expectationID })
  }

  var body: some View {
    NavigationStack {
      Group {
        if let row = expectation {
          detailForm(row)
        } else {
          Text("This paycheck was deleted.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle(expectation?.name ?? "Paycheck")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
  }

  private func detailForm(_ row: IncomeExpectation) -> some View {
    let received = store.receivedAmount(for: row)
    let remaining = row.expectedAmount - received
    let progress =
      row.expectedAmount > 0 ? Double(received) / Double(row.expectedAmount) : 0
    return Form {
      Section {
        VStack(alignment: .leading, spacing: 4) {
          Text("Remaining")
            .font(.caption)
            .foregroundStyle(.secondary)
          Text(Money.string(cents: remaining))
            .font(.largeTitle.bold())
            .monospacedDigit()
            .foregroundStyle(remaining < 0 ? .red : .primary)
          Text("\(Money.string(cents: received)) received of \(Money.string(cents: row.expectedAmount)) expected")
            .font(.footnote)
            .monospacedDigit()
            .foregroundStyle(.secondary)
          ProgressView(value: min(max(progress, 0), 1))
            .tint(.green)
            .accessibilityLabel(
              "Received \(Money.string(cents: received)) of \(Money.string(cents: row.expectedAmount)) expected")
        }
        .padding(.vertical, 4)
      }
      Section("Schedule") {
        HStack {
          Label("Expected", systemImage: "calendar")
          Spacer()
          // No fallback date (cubic PR #12): nil means any time this
          // month — showing the 1st would invent a payday.
          Text(
            row.expectedDate.map {
              $0.formatted(.dateTime.month(.abbreviated).day())
            } ?? "Any time this month"
          )
          .foregroundStyle(.secondary)
        }
        Toggle("Hold for next month", isOn: Binding(
          get: { row.heldForNextMonth },
          set: { store.setHeldForNextMonth(id: row.id, held: $0) }
        ))
        // No next-month promise (cubic PR #12): holding only excludes the
        // row from this month — cross-month pickup is plan 10's lane.
        Text("Held paychecks are excluded from this month's budget.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      Section("Activity This Month") {
        HStack {
          // Held rows are not planned this month (cubic PR #12): label
          // the expectation accordingly instead of double-counting intent.
          Label(
            row.heldForNextMonth ? "Held for Next Month" : "Planned This Month",
            systemImage: "doc.plaintext")
          Spacer()
          Text(Money.string(cents: row.expectedAmount))
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .accessibilityLabel(
          "\(row.heldForNextMonth ? "Held for next month" : "Planned this month"), \(Money.string(cents: row.expectedAmount))")
        ForEach(store.incomeTransactions(for: row)) { tx in
          HStack {
            VStack(alignment: .leading, spacing: 1) {
              Text(tx.payee)
                .font(.subheadline)
              Text(tx.date.formatted(.dateTime.month(.abbreviated).day()))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Text("+\(Money.string(cents: tx.amountCents))")
              .font(.subheadline)
              .monospacedDigit()
              .foregroundStyle(.green)
          }
          .accessibilityLabel("\(tx.payee), received \(Money.string(cents: tx.amountCents))")
        }
      }
      Section {
        HStack {
          Text("Left to receive")
            .font(.subheadline.bold())
          Spacer()
          Text(Money.string(cents: remaining))
            .font(.subheadline.bold())
            .monospacedDigit()
            .foregroundStyle(remaining < 0 ? .red : .primary)
        }
        .accessibilityLabel("Left to receive, \(Money.string(cents: remaining))")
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
