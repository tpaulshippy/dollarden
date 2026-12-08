import SwiftUI

/// Track spending: the month's transactions grouped by day, with a full
/// add-transaction sheet (payee + amount + category + date).
public struct TransactionsView: View {
  @ObservedObject var store: BudgetStore
  @State private var showingAdd = false
  @State private var searchText = ""
  @State private var debouncedSearch = ""
  @State private var recents = RecentSearches()
  @State private var editingTransaction: BudgetTransaction?
  @State private var pendingOnly: Bool

  public init(store: BudgetStore, pendingOnly: Bool = false, searchText: String = "") {
    self.store = store
    _pendingOnly = State(initialValue: pendingOnly)
    _searchText = State(initialValue: searchText)
    _debouncedSearch = State(initialValue: searchText)
  }

  /// Register query (plan 09): the search field + All/Pending scope run
  /// through the shared query engine (day sections, per-day totals), so the
  /// list and the engine can never disagree. Unfiltered, this reproduces
  /// the old linear scan exactly. Runs on the debounced text (200ms after
  /// the last keystroke) and skips exclusion reasons per keystroke — the
  /// empty state re-queries with reasons only when it displays.
  private var searchResult: TransactionQueryResult {
    store.runQuery(
      TransactionQuery(
        text: debouncedSearch,
        scope: pendingOnly ? .pendingOnly : .alive),
      includeExclusionReasons: false)
  }

  private var noMatchReasons: [QueryExclusionReason] {
    guard isSearching, searchResult.totalCount == 0 else { return [] }
    return store.runQuery(
      TransactionQuery(
        text: debouncedSearch,
        scope: pendingOnly ? .pendingOnly : .alive),
      includeExclusionReasons: true
    ).exclusionReasons
  }

  private var isSearching: Bool {
    !debouncedSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// Empty-state detail (plan 09 phase 2): base copy plus the exclusion
  /// reason the engine reported (which filter emptied the scope).
  private var noMatchDetail: String {
    let base =
      "No transactions match “\(debouncedSearch)” — payee, imported name, notes, check numbers, and amounts are searched."
    let reasons = noMatchReasons.map(\.copy)
    guard !reasons.isEmpty else { return base }
    return base + " " + reasons.joined(separator: " ")
  }

  func categoryName(for tx: BudgetTransaction) -> String {
    guard let id = tx.categoryID else { return "No category" }
    for group in store.month.groups {
      if let match = group.categories.first(where: { $0.id == id }) {
        return match.name
      }
    }
    return "No category"
  }

  public var body: some View {
    NavigationStack {
      Group {
        if store.aliveTransactions.isEmpty {
          VStack(spacing: 8) {
            Image(systemName: "arrow.left.arrow.right")
              .font(.largeTitle)
              .foregroundStyle(.secondary)
            Text(pendingOnly ? "Nothing pending" : "No spending tracked yet")
              .font(.headline)
            Text(
              pendingOnly
                ? "Every transaction is cleared — nice. New transactions arrive pending until you confirm them."
                : "Tap + to log what you spend — each transaction counts against its category's planned amount."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          // Filter + totals stay visible in every result state (including
          // empty search / pending-only with no rows), so the user can
          // always switch back to All.
          VStack(spacing: 0) {
            filterBar
            totalsStrip
            Group {
              if searchResult.sections.isEmpty {
                if isSearching {
                  VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                      .font(.largeTitle)
                      .foregroundStyle(.secondary)
                    Text("No matches")
                      .font(.headline)
                    Text(noMatchDetail)
                      .font(.footnote)
                      .foregroundStyle(.secondary)
                      .multilineTextAlignment(.center)
                      .padding(.horizontal)
                  }
                  .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                  // Pending-only with no pending rows (alive rows exist but
                  // are all cleared).
                  VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                      .font(.largeTitle)
                      .foregroundStyle(.green)
                    Text("Nothing pending")
                      .font(.headline)
                    Text("Every transaction is cleared — nice. New transactions arrive pending until you confirm them.")
                      .font(.footnote)
                      .foregroundStyle(.secondary)
                      .multilineTextAlignment(.center)
                      .padding(.horizontal)
                  }
                  .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
              } else {
                List {
              // Sections render straight from the engine result (already
              // sorted + grouped + totaled) — never regrouped here.
              ForEach(searchResult.sections, id: \.id) { section in
                Section(header: sectionHeader(for: section)) {
                  ForEach(section.items) { tx in
                    Button { editingTransaction = tx } label: {
                      HStack(spacing: 10) {
                        clearedMarker(for: tx)
                        VStack(alignment: .leading, spacing: 2) {
                          Text(tx.payee)
                            .font(.subheadline.bold())
                          Text(categoryName(for: tx))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                          if let account = store.accountName(for: tx) {
                            Text(account)
                              .font(.caption)
                              .foregroundStyle(.secondary)
                          }
                          if let check = tx.checkNumber {
                            Text("Check \(check)")
                              .font(.caption)
                              .foregroundStyle(.secondary)
                              .monospacedDigit()
                          }
                          if !tx.note.isEmpty {
                            Text(tx.note)
                              .font(.caption)
                              .foregroundStyle(.secondary)
                          }
                        }
                        Spacer()
                        Text(Money.string(cents: tx.amountCents))
                          .font(.subheadline)
                          .monospacedDigit()
                      }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                      "\(tx.payee), \(categoryName(for: tx)), \(Money.string(cents: tx.amountCents)), \(tx.cleared ? "cleared" : "pending"), \(store.accountName(for: tx) ?? "No account")"
                    )
                    .accessibilityHint("Edit transaction")
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                      Button(role: .destructive) { store.trashTransaction(id: tx.id) } label: {
                        Label("Trash", systemImage: "trash")
                      }
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                      Button {
                        store.setCleared(id: tx.id, cleared: !tx.cleared)
                      } label: {
                        Label(
                          tx.cleared ? "Unclear" : "Clear",
                          systemImage: tx.cleared ? "circle" : "checkmark.circle")
                      }
                      .tint(tx.cleared ? .gray : .green)
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
      // Search stays attached at the top level (not on the List branch), so
      // the field remains editable on the "No matches" screen too.
      // Committed text is recorded to per-device recents (plan 09 §6);
      // the query itself runs debounced (200ms) so keystrokes stay cheap.
      .searchable(text: $searchText, prompt: "Payee, note, check, or amount")
      .onSubmit(of: .search) { recents.record(searchText) }
      .task(id: searchText) {
        try? await Task.sleep(for: .milliseconds(200))
        if !Task.isCancelled { debouncedSearch = searchText }
      }
      .navigationTitle("Track")
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button { showingAdd = true } label: {
            Label("Add transaction", systemImage: "plus")
          }
        }
        ToolbarItem(placement: .secondaryAction) {
          NavigationLink(destination: TrashView(store: store)) {
            let trashed = store.trashedTransactions.count
            Label(
              trashed == 0 ? "Trash" : "Trash (\(trashed))",
              systemImage: "trash")
          }
        }
      }
      .sheet(isPresented: $showingAdd) {
        AddTransactionView(store: store)
      }
      .sheet(item: $editingTransaction) { tx in
        EditTransactionView(store: store, transaction: tx)
      }
    }
  }

  /// All / Pending toggle (plan 02 §4): pending-only shows unconfirmed items.
  private var filterBar: some View {
    Picker("Show", selection: $pendingOnly) {
      Text("All").tag(false)
      Text("Pending").tag(true)
    }
    .pickerStyle(.segmented)
    .padding(.horizontal)
    .padding(.top, 8)
    .accessibilityLabel("Transaction filter")
  }

  /// Cleared vs uncleared totals over alive transactions (plan 02 §2).
  private var totalsStrip: some View {
    HStack {
      Label(
        "Cleared \(Money.string(cents: store.clearedTotal))",
        systemImage: "checkmark.circle.fill"
      )
      .foregroundStyle(.green)
      Spacer()
      Label(
        "Pending \(Money.string(cents: store.unclearedTotal))",
        systemImage: "circle"
      )
      .foregroundStyle(.secondary)
    }
    .font(.footnote)
    .monospacedDigit()
    .padding(.horizontal)
    .padding(.vertical, 6)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(
      "Cleared \(Money.string(cents: store.clearedTotal)), pending \(Money.string(cents: store.unclearedTotal))"
    )
  }

  /// Per-row cleared state (plan 02 §4): green check = cleared, gray circle =
  /// pending. Pure display — never affects totals.
  private func clearedMarker(for tx: BudgetTransaction) -> some View {
    Image(systemName: tx.cleared ? "checkmark.circle.fill" : "circle")
      .foregroundStyle(tx.cleared ? .green : .secondary)
      .accessibilityHidden(true)
  }

  /// Day-section header straight from the engine section (title + total
  /// already computed by the query — the view never regroups or re-sorts).
  private func sectionHeader(for section: TransactionSection) -> some View {
    HStack {
      Text(section.title)
      Spacer()
      Text(Money.string(cents: section.totalCents))
        .monospacedDigit()
    }
  }
}

struct AddTransactionView: View {
  @ObservedObject var store: BudgetStore
  @Environment(\.dismiss) private var dismiss
  @State private var payee = ""
  @State private var payeeID: UUID?
  @State private var accountID: UUID?
  @State private var amount = ""
  @State private var categoryID: UUID?
  @State private var date = Date()
  @State private var note = ""
  @State private var checkNumber = ""

  init(store: BudgetStore) { self.store = store }

  private var allCategories: [(group: String, category: BudgetCategory)] {
    store.month.groups.flatMap { group in
      group.categories.map { (group: group.name, category: $0) }
    }
  }

  private var amountCents: Int? {
    guard let cents = centsFromDollars(amount), cents > 0 else { return nil }
    return cents
  }

  private var isValid: Bool {
    !payee.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && amountCents != nil
  }

  /// Closed date range for the budget month ("YYYY-MM"), e.g. 2026-12-01
  /// through the last second of 2026-12-31. Nil when the key won't parse.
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

  var body: some View {
    NavigationStack {
      Form {
        Section("What did you spend?") {
          PayeeAutocompleteField(store: store, text: $payee, payeeID: $payeeID, categoryID: $categoryID)
          TextField("Amount", text: $amount)
            .decimalKeyboard()
        }
        Section("Category") {
          if allCategories.isEmpty {
            Text("No categories yet — the transaction will be unassigned until you add some.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            Picker("Category", selection: $categoryID) {
              Text("No category").tag(nil as UUID?)
              ForEach(allCategories, id: \.category.id) { entry in
                Text("\(entry.group) · \(entry.category.name)").tag(entry.category.id as UUID?)
              }
            }
          }
        }
        AccountPickerSection(store: store, accountID: $accountID)
        Section("When (\(monthTitle(store.month.monthKey)))") {
          if let range = monthRange {
            DatePicker("Date", selection: $date, in: range, displayedComponents: .date)
            Text("Only dates in \(monthTitle(store.month.monthKey)) count toward this plan.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            DatePicker("Date", selection: $date, displayedComponents: .date)
          }
        }
        Section("Note (optional)") {
          TextField("Note", text: $note)
        }
        Section("Check (optional)") {
          TextField("Check number", text: $checkNumber)
            .neverAutocapitalize()
          Text("Paper checks only — leave blank otherwise. Leading zeros are kept.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Add transaction")
      .onAppear {
        // Account defaulting stays on appear (plan 04): UI-side last-used
        // default; explicit "No account" survives because the store never
        // backfills. (Category pre-select was removed here — save-time
        // `resolvedCategoryID` preserves the fallback without blocking
        // payee default fill.)
        if accountID == nil {
          accountID = store.defaultAccountID()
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
            let trimmedPayee = payee.trimmingCharacters(in: .whitespacesAndNewlines)
            // Keep the link only while the text still names it; retyped text
            // re-resolves in the store (exact → contains → create).
            let linkedID: UUID? = payeeID.flatMap {
              store.payee(id: $0)?.name == trimmedPayee ? $0 : nil
            }
            // Save-time category default (cubic PR #10): the sheet no longer
            // pre-selects the first category on appear (which blocked payee
            // default fill). Explicit pick wins, then the linked payee's
            // default (picked suggestion or free-text resolution), then the
            // historical first-category fallback.
            let payeeDefault: UUID? = {
              if let pid = linkedID { return store.payee(id: pid)?.defaultCategoryID }
              return store.matchPayee(raw: trimmedPayee)?.defaultCategoryID
            }()
            store.addTransaction(
              BudgetTransaction(
                date: date,
                payee: trimmedPayee,
                categoryID: resolvedCategoryID(
                  picked: categoryID,
                  payeeDefault: payeeDefault,
                  first: allCategories.first?.category.id),
                amountCents: cents,
                note: note.trimmingCharacters(in: .whitespacesAndNewlines),
                checkNumber: BudgetTransaction.normalizeCheckNumber(checkNumber),
                payeeID: linkedID,
                accountID: accountID,
              ))
            dismiss()
          }
          .disabled(!isValid)
        }
      }
    }
  }
}

/// Payee entry with autocomplete (plan 03 §2): type to filter the canonical
/// list (favorites first, then recency), tap a suggestion to link it (filling
/// the default category when the sheet picked none), or keep typing to create
/// a new payee on save. Free text clears the link so the store re-resolves.
struct PayeeAutocompleteField: View {
  @ObservedObject var store: BudgetStore
  @Binding var text: String
  @Binding var payeeID: UUID?
  @Binding var categoryID: UUID?
  @FocusState private var focused: Bool

  private var suggestions: [Payee] {
    guard focused else { return [] }
    return Array(store.autocompletePayees(text).prefix(6))
  }

  private func categoryName(for id: UUID?) -> String? {
    guard let id else { return nil }
    for group in store.month.groups {
      if let match = group.categories.first(where: { $0.id == id }) {
        return match.name
      }
    }
    return nil
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      TextField("Payee", text: $text)
        .focused($focused)
        .onChange(of: text) { _, new in
          // The link survives only while the text still names it; anything
          // else re-resolves on save (exact → contains → create).
          if let pid = payeeID, store.payee(id: pid)?.name != new {
            payeeID = nil
          }
        }
      if !suggestions.isEmpty {
        ForEach(suggestions) { payee in
          Button {
            text = payee.name
            payeeID = payee.id
            if categoryID == nil {
              categoryID = payee.defaultCategoryID
            }
            focused = false
          } label: {
            HStack(spacing: 8) {
              if payee.favorite {
                Image(systemName: "star.fill")
                  .font(.caption)
                  .foregroundStyle(.yellow)
                  .accessibilityLabel("Favorite payee")
              }
              VStack(alignment: .leading, spacing: 1) {
                Text(payee.name)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                if let category = categoryName(for: payee.defaultCategoryID) {
                  Text("Usually \(category)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
              }
              Spacer()
              Image(systemName: "arrow.up.left")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            }
            .padding(.vertical, 6)
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            payee.favorite ? "Use payee \(payee.name), favorite" : "Use payee \(payee.name)")
          Divider()
        }
      }
    }
  }
}

/// Save-time category default (plan 03, cubic PR #10): explicit pick wins,
/// then the linked payee's default, then the historical first-category
/// fallback. Pure for unit testing — the Add sheet calls it on Save so the
/// old on-appear pre-select no longer blocks payee default fill.
func resolvedCategoryID(picked: UUID?, payeeDefault: UUID?, first: UUID?) -> UUID? {
  picked ?? payeeDefault ?? first
}

/// Account picker shared by the add/edit sheets (plan 04 §4.3): open
/// accounts only; new entries default to the last-used account (set by the
/// sheet on appear), legacy/unspecified rows keep "No account". A row linked
/// to a since-closed account keeps that account visible as a disabled option
/// (cubic PR #11) so the form can still show the current value while closed
/// accounts stay unavailable for new assignments.
struct AccountPickerSection: View {
  @ObservedObject var store: BudgetStore
  @Binding var accountID: UUID?

  /// The bound account when it is closed (nil for open/unset/tombstoned).
  private var heldClosedAccount: Account? {
    guard let current = accountID,
      let row = store.account(id: current), row.closedAt != nil
    else { return nil }
    return row
  }

  var body: some View {
    Section("Account") {
      if store.openAccounts.isEmpty && heldClosedAccount == nil {
        Text("No accounts yet — add one in Settings → Accounts.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        Picker("Account", selection: $accountID) {
          Text("No account").tag(nil as UUID?)
          if let held = heldClosedAccount {
            Text("\(held.nickname) (closed)").tag(held.id as UUID?)
              .disabled(true)
          }
          ForEach(store.openAccounts) { account in
            Text(account.nickname).tag(account.id as UUID?)
          }
        }
      }
    }
  }
}

/// Edit sheet for an existing transaction (plan 01: payee/amount/category/
/// date/note plus the check-number field; plan 02: cleared toggle + move to
/// trash). Saves via `BudgetStore.updateTransaction`, which re-folds category
/// `spent` and enqueues the full row for blind sync.
struct EditTransactionView: View {
  @ObservedObject var store: BudgetStore
  let transactionID: UUID
  @Environment(\.dismiss) private var dismiss
  @State private var payee: String
  @State private var payeeID: UUID?
  @State private var accountID: UUID?
  @State private var amount: String
  @State private var categoryID: UUID?
  @State private var date: Date
  @State private var note: String
  @State private var checkNumber: String
  @State private var cleared: Bool

  init(store: BudgetStore, transaction: BudgetTransaction) {
    self.store = store
    self.transactionID = transaction.id
    _payee = State(initialValue: transaction.payee)
    _payeeID = State(initialValue: transaction.payeeID)
    _accountID = State(initialValue: transaction.accountID)
    _amount = State(initialValue: dollarsText(cents: transaction.amountCents))
    _categoryID = State(initialValue: transaction.categoryID)
    _date = State(initialValue: transaction.date)
    _note = State(initialValue: transaction.note)
    _checkNumber = State(initialValue: transaction.checkNumber ?? "")
    _cleared = State(initialValue: transaction.cleared)
  }

  private var allCategories: [(group: String, category: BudgetCategory)] {
    store.month.groups.flatMap { group in
      group.categories.map { (group: group.name, category: $0) }
    }
  }

  private var amountCents: Int? {
    guard let cents = centsFromDollars(amount), cents > 0 else { return nil }
    return cents
  }

  private var isValid: Bool {
    !payee.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && amountCents != nil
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

  var body: some View {
    NavigationStack {
      Form {
        Section("What did you spend?") {
          PayeeAutocompleteField(store: store, text: $payee, payeeID: $payeeID, categoryID: $categoryID)
          TextField("Amount", text: $amount)
            .decimalKeyboard()
        }
        Section("Category") {
          if allCategories.isEmpty {
            Text("No categories yet — the transaction will be unassigned until you add some.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            Picker("Category", selection: $categoryID) {
              Text("No category").tag(nil as UUID?)
              ForEach(allCategories, id: \.category.id) { entry in
                Text("\(entry.group) · \(entry.category.name)").tag(entry.category.id as UUID?)
              }
            }
          }
        }
        AccountPickerSection(store: store, accountID: $accountID)
        Section("When (\(monthTitle(store.month.monthKey)))") {
          if let range = monthRange {
            DatePicker("Date", selection: $date, in: range, displayedComponents: .date)
          } else {
            DatePicker("Date", selection: $date, displayedComponents: .date)
          }
        }
        Section("Note (optional)") {
          TextField("Note", text: $note)
        }
        Section("Check (optional)") {
          TextField("Check number", text: $checkNumber)
            .neverAutocapitalize()
          Text("Paper checks only — leave blank otherwise. Leading zeros are kept.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        Section("Status") {
          Toggle("Cleared", isOn: $cleared)
          Text("New transactions arrive pending — flip this once you've confirmed the charge against your statement.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        Section {
          Button(role: .destructive) {
            store.trashTransaction(id: transactionID)
            dismiss()
          } label: {
            Label("Move to Trash", systemImage: "trash")
          }
          .accessibilityHint("Moves this transaction to the trash; restore it later from Track → Trash")
        }
      }
      .navigationTitle("Edit transaction")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            guard let cents = amountCents else { return }
            guard let original = store.transactions.first(where: { $0.id == transactionID })
            else { return }
            var next = original
            next.date = date
            let trimmedPayee = payee.trimmingCharacters(in: .whitespacesAndNewlines)
            next.payee = trimmedPayee
            // Keep the canonical link only while the text still names it;
            // retyped text re-resolves (exact → contains → create) in the store.
            if let pid = payeeID, store.payee(id: pid)?.name != trimmedPayee {
              next.payeeID = nil
            } else {
              next.payeeID = payeeID
            }
            next.accountID = accountID
            next.categoryID = categoryID
            next.amountCents = cents
            next.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
            next.checkNumber = BudgetTransaction.normalizeCheckNumber(checkNumber)
            next.cleared = cleared
            store.updateTransaction(next)
            dismiss()
          }
          .disabled(!isValid)
        }
      }
    }
  }
}

/// Trash bin (plan 02): restorable soft-deleted transactions + empty-trash.
/// Deleting here is permanent (tombstoned + synced); restoring returns the
/// row to the register.
struct TrashView: View {
  @ObservedObject var store: BudgetStore
  @State private var confirmingEmpty = false

  init(store: BudgetStore) { self.store = store }

  func categoryName(for tx: BudgetTransaction) -> String {
    guard let id = tx.categoryID else { return "No category" }
    for group in store.month.groups {
      if let match = group.categories.first(where: { $0.id == id }) {
        return match.name
      }
    }
    return "No category"
  }

  var body: some View {
    Group {
      if store.trashedTransactions.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: "trash")
            .font(.largeTitle)
            .foregroundStyle(.secondary)
          Text("Trash is empty")
            .font(.headline)
          Text("Deleted transactions rest here until you empty the trash — restore any of them before then.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List {
          ForEach(store.trashedTransactions) { tx in
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text(tx.payee)
                  .font(.subheadline.bold())
                Text(categoryName(for: tx))
                  .font(.caption)
                  .foregroundStyle(.secondary)
                if let check = tx.checkNumber {
                  Text("Check \(check)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
              }
              Spacer()
              VStack(alignment: .trailing, spacing: 4) {
                Text(Money.string(cents: tx.amountCents))
                  .font(.subheadline)
                  .monospacedDigit()
                Button("Restore") { store.restoreTransaction(id: tx.id) }
                  .font(.footnote.bold())
                  .buttonStyle(.bordered)
              }
            }
            .accessibilityLabel("\(tx.payee), \(Money.string(cents: tx.amountCents)) in trash")
          }
        }
      }
    }
    .navigationTitle("Trash")
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Button("Empty trash") { confirmingEmpty = true }
          .disabled(store.trashedTransactions.isEmpty)
      }
    }
    .confirmationDialog(
      "Empty the trash?",
      isPresented: $confirmingEmpty,
      titleVisibility: .visible
    ) {
      Button("Empty trash", role: .destructive) { store.emptyTrash() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        "\(store.trashedTransactions.count) transaction(s) will be permanently deleted on this device and every synced device."
      )
    }
  }
}
