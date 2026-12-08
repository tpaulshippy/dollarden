import SwiftUI

/// Track spending: the month's transactions grouped by day, with search,
/// pending/trash, select-mode bulk ops, detail, and a one-thumb add sheet
/// (type toggle, splits, transfers — see `TransactionEntrySheet`).
public struct TransactionsView: View {
  @ObservedObject var store: BudgetStore
  /// Cross-tab router (plan 14): one-shot edit requests + filtered-list
  /// deep links. Observed (never a plain `var`): same-tab deep links must
  /// re-render `activeQuery`/the chip/`onChange` without a tab switch.
  /// Defaults to a fresh router for previews and legacy call sites.
  @ObservedObject var router: DenRouter
  @State private var showingAdd = false
  @State private var searchText = ""
  @State private var debouncedSearch = ""
  @State private var recents = RecentSearches()
  @State private var editingTransaction: BudgetTransaction?
  @State private var detailTransaction: BudgetTransaction?
  @State private var pendingOnly: Bool
  @State private var selectMode = false
  @State private var selection = BulkSelection()
  @State private var lastUndo: (undo: BulkUndo, message: String)?

  public init(
    store: BudgetStore, pendingOnly: Bool = false, searchText: String = "",
    router: DenRouter = DenRouter()
  ) {
    self.store = store
    self.router = router
    _pendingOnly = State(initialValue: pendingOnly)
    _searchText = State(initialValue: searchText)
    _debouncedSearch = State(initialValue: searchText)
  }

  /// The active query (plan 14 §2): a router deep link wins transiently
  /// (with a Clear-filter control to return to the local scope). The local
  /// leg runs on the debounced text (plan 12 review) so keystrokes stay
  /// cheap.
  private var activeQuery: TransactionQuery {
    if let linked = router.trackQuery {
      return linked
    }
    return TransactionQuery(
      text: debouncedSearch,
      scope: pendingOnly ? .pendingOnly : .alive)
  }

  /// Register query (plan 09): the search field + All/Pending scope run
  /// through the shared query engine (day sections, per-day totals), so the
  /// list and the engine can never disagree. Unfiltered, this reproduces
  /// the old linear scan exactly. Runs on the debounced text (200ms after
  /// the last keystroke) and skips exclusion reasons per keystroke — the
  /// empty state re-queries with reasons only when it displays.
  private var searchResult: TransactionQueryResult {
    store.runQuery(activeQuery, includeExclusionReasons: false)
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
    if tx.isSplit { return "Split (\(tx.splits?.count ?? 0))" }
    if tx.transferID != nil { return "Transfer" }
    guard let id = tx.categoryID else { return "No category" }
    for group in store.month.groups {
      if let match = group.categories.first(where: { $0.id == id }) {
        return match.name
      }
    }
    return "No category"
  }

  private var pendingUploadIDs: Set<UUID> { store.pendingUploadTransactionIDs }

  public var body: some View {
    NavigationStack {
      ZStack(alignment: .bottomTrailing) {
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
              linkedFilterChip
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
                          row(for: tx)
                        }
                      }
                    }
                  }
                  .listStyle(.plain)
                }
              }
              if let lastUndo {
                BulkUndoBanner(
                  appliedCount: lastUndo.undo.appliedCount,
                  onUndo: {
                    store.applyBulkUndo(lastUndo.undo)
                    self.lastUndo = nil
                  },
                  onDismiss: { self.lastUndo = nil }
                )
                .padding(.horizontal)
                .padding(.bottom, 4)
              }
              if selectMode {
                BulkBar(
                  store: store,
                  selection: selection,
                  onDelete: {
                    let undo = store.bulkDelete(ids: Array(selection.ids))
                    selection.removeAll()
                    // Empty selections apply nothing — no banner, or "0
                    // transactions updated" would read as a real result.
                    if undo.appliedCount > 0 { lastUndo = (undo, "trashed") }
                  },
                  onClear: { cleared in
                    let undo = store.bulkSetCleared(ids: Array(selection.ids), cleared: cleared)
                    selection.removeAll()
                    if undo.appliedCount > 0 { lastUndo = (undo, cleared ? "cleared" : "uncleared") }
                  },
                  onRecategorize: { categoryID in
                    let undo = store.bulkRecategorize(ids: Array(selection.ids), categoryID: categoryID)
                    selection.removeAll()
                    if undo.appliedCount > 0 { lastUndo = (undo, "recategorized") }
                  },
                  onReassign: { accountID in
                    let undo = store.bulkReassignAccount(ids: Array(selection.ids), accountID: accountID)
                    selection.removeAll()
                    if undo.appliedCount > 0 { lastUndo = (undo, "reassigned") }
                  }
                )
              }
            }
          }
        }
        if !selectMode, !store.aliveTransactions.isEmpty {
          Button {
            showingAdd = true
          } label: {
            Image(systemName: "plus")
              .font(.title2.bold())
              .foregroundStyle(.white)
              .frame(width: 56, height: 56)
              .background(Circle().fill(Color.accentColor))
              .shadow(radius: 4)
          }
          .buttonStyle(.plain)
          .padding(.trailing, 20)
          .padding(.bottom, 16)
          .accessibilityLabel("Add transaction")
          .accessibilityHint("Log spending, income, or a transfer")
        }
      }
      // Search stays attached at the top level (not on the List branch), so the
      // field remains editable on the "No matches" screen too.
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
          if selectMode {
            HStack {
              Button("Select All") {
                selection.selectAll(in: searchResult)
              }
              .disabled(selection.isFull)
              Button("Done") {
                selectMode = false
                selection.removeAll()
              }
            }
          } else {
            Button { showingAdd = true } label: {
              Label("Add transaction", systemImage: "plus")
            }
          }
        }
        ToolbarItem(placement: .secondaryAction) {
          if !selectMode {
            NavigationLink(destination: TrashView(store: store)) {
              let trashed = store.trashedTransactions.count
              Label(
                trashed == 0 ? "Trash" : "Trash (\(trashed))",
                systemImage: "trash")
            }
          }
        }
        ToolbarItem(placement: .automatic) {
          if !store.aliveTransactions.isEmpty {
            Button(selectMode ? "Cancel" : "Select") {
              selectMode.toggle()
              selection.removeAll()
            }
          }
        }
      }
      .sheet(isPresented: $showingAdd) {
        TransactionEntrySheet(store: store)
      }
      .sheet(item: $editingTransaction) { tx in
        TransactionEntrySheet(store: store, existing: tx)
      }
      .onAppear(perform: consumeEditRequest)
      .onChange(of: router.editTransactionID) { _, _ in consumeEditRequest() }
      .sheet(item: $detailTransaction) { tx in
        NavigationStack {
          TransactionDetailView(
            store: store, transactionID: tx.id,
            onEdit: { toEdit in
              // Two `.sheet(item:)` on one stack present only the first:
              // dismiss detail first, then present the editor on the next
              // runloop so the edit sheet actually appears (P0-1).
              detailTransaction = nil
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                editingTransaction = toEdit
              }
            })
        }
      }
      .onChange(of: pendingOnly) { _, _ in
        // Scope toggles leave select mode (mirror the search reset): the
        // scope changed under the selection, so holding it is surprising.
        if selectMode {
          selectMode = false
          selection.removeAll()
        }
      }
      .onChange(of: searchText) { _, _ in
        // New searches leave select mode: the scope changed under the
        // selection, so holding it would be surprising.
        if selectMode {
          selectMode = false
          selection.removeAll()
        }
      }
    }
  }

  // MARK: Rows

  private func row(for tx: BudgetTransaction) -> some View {
    Group {
      if selectMode {
        Button {
          selection.toggle(tx.id)
        } label: {
          HStack(spacing: 10) {
            Image(
              systemName: selection.ids.contains(tx.id)
                ? "checkmark.circle.fill" : "circle"
            )
            .foregroundStyle(
              selection.ids.contains(tx.id) ? .blue : .secondary)
            .accessibilityHidden(true)
            rowContent(for: tx)
          }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
          "\(selection.ids.contains(tx.id) ? "Selected" : "Not selected"), \(tx.payee), \(Money.string(cents: tx.amountCents))"
        )
      } else {
        Button { detailTransaction = tx } label: {
          HStack(spacing: 10) {
            clearedMarker(for: tx)
            rowContent(for: tx)
          }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
          "\(tx.payee), \(categoryName(for: tx)), \(Money.string(cents: tx.amountCents)), \(tx.cleared ? "cleared" : "pending"), \(store.accountName(for: tx) ?? "No account")"
        )
        .accessibilityHint("Show transaction details")
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
          Button(role: .destructive) { store.trashTransaction(id: tx.id) } label: {
            Label("Trash", systemImage: "trash")
          }
          Button { editingTransaction = tx } label: {
            Label("Edit", systemImage: "pencil")
          }
          .tint(.blue)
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

  private func rowContent(for tx: BudgetTransaction) -> some View {
    HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 4) {
          Text(tx.payee)
            .font(.subheadline.bold())
          if pendingUploadIDs.contains(tx.id) {
            Image(systemName: "cloud")
              .font(.caption)
              .foregroundStyle(.secondary)
              .accessibilityLabel("Waiting to sync")
          }
        }
        Text(categoryName(for: tx))
          .font(.caption)
          .foregroundStyle(.secondary)
        if tx.transferID != nil {
          // Direction follows the signed pair: the positive leg leaves toward
          // the partner account, the negative leg arrives from it.
          let other =
            tx.transferAccountID.flatMap { store.account(id: $0)?.nickname }
          Text(other.map { tx.amountCents < 0 ? "← \($0)" : "→ \($0)" } ?? "Transfer")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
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
        .foregroundStyle(tx.amountCents < 0 ? .green : .primary)
    }
  }

  /// One-shot edit request from Today recents (plan 14): opens the entry
  /// sheet for the row, then clears the request.
  private func consumeEditRequest() {
    guard let id = router.consumeEditTransactionID() else { return }
    if let tx = store.transactions.first(where: { $0.id == id }) {
      editingTransaction = tx
    }
  }

  /// Transient deep-link chip (plan 14 §2): explains which filter opened
  /// this list and offers a one-tap return to the local scope.
  @ViewBuilder
  private var linkedFilterChip: some View {
    if let linked = router.trackQuery {
      Button {
        router.trackQuery = nil
      } label: {
        HStack(spacing: 6) {
          Image(systemName: "line.3.horizontal.decrease.circle.fill")
            .foregroundStyle(.blue)
          Text(linkedSummary(linked))
            .font(.footnote)
            .foregroundStyle(.primary)
            .lineLimit(1)
          Image(systemName: "xmark.circle.fill")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
          RoundedRectangle(cornerRadius: 16)
            .fill(Color.blue.opacity(0.12))
        )
      }
      .buttonStyle(.plain)
      .padding(.top, 6)
      .accessibilityLabel("Filtered list: \(linkedSummary(linked)). Clear filter.")
    }
  }

  private func linkedSummary(_ query: TransactionQuery) -> String {
    var parts: [String] = []
    if !query.text.isEmpty { parts.append("“\(query.text)”") }
    if let ids = query.categoryIDs, !ids.isEmpty {
      let names = ids.compactMap { id in
        store.month.groups.flatMap(\.categories).first(where: { $0.id == id })?.name
      }
      if !names.isEmpty { parts.append(names.joined(separator: ", ")) }
    }
    if let ids = query.payeeIDs, !ids.isEmpty {
      let names = ids.compactMap { store.payee(id: $0)?.name }
      if !names.isEmpty { parts.append(names.joined(separator: ", ")) }
    }
    if let ids = query.accountIDs, !ids.isEmpty {
      let names = ids.compactMap { store.account(id: $0)?.nickname }
      if !names.isEmpty { parts.append(names.joined(separator: ", ")) }
    }
    if query.scope == .pendingOnly { parts.append("Pending") }
    if query.cleared == .pending { parts.append("Pending") }
    if parts.isEmpty { return "Filtered" }
    return parts.joined(separator: " · ")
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

/// Trash bin (plan 02): restorable soft-deleted transactions + empty-trash.
/// Deleting here is permanent (tombstoned + synced); restoring returns the
/// row to the register. Select mode offers bulk restore with undo.
struct TrashView: View {
  @ObservedObject var store: BudgetStore
  @State private var confirmingEmpty = false
  @State private var selectMode = false
  @State private var selection = BulkSelection()
  @State private var lastUndo: BulkUndo?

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
    VStack(spacing: 0) {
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
              if selectMode {
                Button {
                  selection.toggle(tx.id)
                } label: {
                  HStack(spacing: 10) {
                    Image(
                      systemName: selection.ids.contains(tx.id)
                        ? "checkmark.circle.fill" : "circle"
                    )
                    .foregroundStyle(
                      selection.ids.contains(tx.id) ? .blue : .secondary)
                    .accessibilityHidden(true)
                    Text(tx.payee)
                      .font(.subheadline.bold())
                    Spacer()
                    Text(Money.string(cents: tx.amountCents))
                      .font(.subheadline)
                      .monospacedDigit()
                  }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                  "\(selection.ids.contains(tx.id) ? "Selected" : "Not selected"), \(tx.payee), \(Money.string(cents: tx.amountCents)) in trash"
                )
              } else {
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
                      .buttonStyle(.plain)
                      .foregroundStyle(.blue)
                  }
                }
                .accessibilityLabel("\(tx.payee), \(Money.string(cents: tx.amountCents)) in trash")
              }
            }
          }
          .listStyle(.plain)
        }
      }
      if let lastUndo {
        BulkUndoBanner(
          appliedCount: lastUndo.appliedCount,
          onUndo: {
            store.applyBulkUndo(lastUndo)
            self.lastUndo = nil
          },
          onDismiss: { self.lastUndo = nil }
        )
        .padding(.horizontal)
        .padding(.bottom, 4)
      }
      if selectMode, !store.trashedTransactions.isEmpty {
        BulkBar(
          store: store,
          selection: selection,
          trashScope: true,
          onRestore: {
            let undo = store.bulkRestore(ids: Array(selection.ids))
            selection.removeAll()
            // Empty selections apply nothing — no banner for a zero-count op.
            if undo.appliedCount > 0 { lastUndo = undo }
          }
        )
      }
    }
    .navigationTitle("Trash")
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Button("Empty trash") { confirmingEmpty = true }
          .disabled(store.trashedTransactions.isEmpty || selectMode)
      }
      ToolbarItem(placement: .automatic) {
        if !store.trashedTransactions.isEmpty {
          Button(selectMode ? "Cancel" : "Select") {
            selectMode.toggle()
            selection.removeAll()
          }
        }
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
