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
  /// Multi-month coordinator (plan 11): when present the header becomes a
  /// month switcher (jump + create-next-month) and selection swaps the
  /// month store via `onSelectMonth`.
  var coordinator: MonthStore?
  var onSelectMonth: ((String) -> Void)?
  @StateObject private var router = DenRouter()

  public init(
    store: BudgetStore, outbox: OutboxStore, session: SessionManager,
    coordinator: MonthStore? = nil, onSelectMonth: ((String) -> Void)? = nil
  ) {
    self.store = store
    self.outbox = outbox
    self.session = session
    self.coordinator = coordinator
    self.onSelectMonth = onSelectMonth
  }

  public var body: some View {
    TabView(selection: $router.tab) {
      TodayView(store: store, coordinator: coordinator, router: router)
        .tabItem { Label("Today", systemImage: "sunrise") }
        .tag(DenTab.today)
      BudgetHomeView(
        store: store, outbox: outbox, coordinator: coordinator,
        onSelectMonth: onSelectMonth
      )
      .tabItem { Label("Budget", systemImage: "chart.pie") }
      .tag(DenTab.budget)
      TransactionsView(store: store, router: router)
        .tabItem { Label("Track", systemImage: "arrow.left.arrow.right") }
        .tag(DenTab.track)
      AccountListView(store: store)
        .tabItem { Label("Accounts", systemImage: "banknote") }
        .tag(DenTab.accounts)
      InsightsView(store: store, coordinator: coordinator, router: router)
        .tabItem { Label("Insights", systemImage: "chart.line.uptrend.xyaxis") }
        .tag(DenTab.insights)
      SettingsView(store: store, outbox: outbox, session: session)
        .tabItem { Label("Settings", systemImage: "gear") }
        .tag(DenTab.settings)
    }
    .onChange(of: router.monthKey) { _, key in
      // Month jump from Insights trends / Today rollover drafts (plan 14):
      // swap the visible month, show Budget, clear the request.
      if let key {
        router.monthKey = nil
        onSelectMonth?(key)
        router.tab = .budget
      }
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
  var coordinator: MonthStore?
  var onSelectMonth: ((String) -> Void)?
  @State private var editingIncome = false
  @State private var editingCategory: BudgetCategory?
  @State private var coveringCategory: BudgetCategory?
  @State private var collapsedGroups = Set<UUID>()
  @State private var errorBannerDismissed = false
  @State private var showingAddIncome = false
  @State private var selectedExpectation: IncomeExpectation?
  @State private var fundDetailCategory: BudgetCategory?
  @State private var assignFundsAccount: Account?
  // Plan 11: lens + structure CRUD + undo + detail.
  @State private var lens: BudgetLens = .planned
  @State private var isReordering = false
  @State private var showingAddGroup = false
  @State private var addingToGroup: CategoryGroup?
  @State private var renamingGroup: CategoryGroup?
  @State private var confirmingDeleteGroup: CategoryGroup?
  @State private var groupMenuTarget: CategoryGroup?
  @State private var detailCategory: BudgetCategory?
  @State private var detailHome: (groupID: UUID, index: Int)?
  @State private var deletedBackup: DeletedBackup?
  @State private var collapsedHidden = true
  @State private var draftPreview: RolloverPreview?
  @State private var monthMenuKey = ""

  public init(
    store: BudgetStore, outbox: OutboxStore, coordinator: MonthStore? = nil,
    onSelectMonth: ((String) -> Void)? = nil
  ) {
    self.store = store
    self.outbox = outbox
    self.coordinator = coordinator
    self.onSelectMonth = onSelectMonth
  }

  /// View-level undo payload (plan 11 §4.2): the last deleted group or
  /// category with its home index, restorable via the store's restore APIs.
  enum DeletedBackup {
    case group(CategoryGroup, Int)
    case category(groupID: UUID, index: Int, category: BudgetCategory)
  }

  /// First unsettled failure across the snapshot and outbox stores, if any.
  private var syncErrorMessage: String? {
    store.lastLoadError ?? outbox.lastLoadError ?? outbox.lastPersistError
  }

  public var body: some View {
    NavigationStack {
      homeStack
        .navigationTitle(monthTitle(store.month.monthKey))
        .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Menu {
            Button { showingAddGroup = true } label: {
              Label("Add group", systemImage: "folder.badge.plus")
            }
            Button {
              addingToGroup = store.month.groups.first(where: { !$0.isIncomeGroup })
            } label: {
              Label("Add category", systemImage: "plus.circle")
            }
            .disabled(!store.month.groups.contains(where: { !$0.isIncomeGroup }))
            Button { showingAddIncome = true } label: {
              Label("Add income", systemImage: "dollarsign.circle")
            }
          } label: {
            Image(systemName: "plus")
          }
          .accessibilityLabel("Add to budget")
          .disabled(isLocked)
        }
        ToolbarItem(placement: .secondaryAction) {
          if !store.month.groups.isEmpty {
            Button(isReordering ? "Done" : "Reorder") {
              isReordering.toggle()
            }
            .disabled(isLocked)
            .accessibilityLabel(isReordering ? "Finish reordering" : "Reorder groups and categories")
          }
        }
      }
      .task(id: store.month.monthKey) {
        lens = LensMemory.load(monthKey: store.month.monthKey)
        monthMenuKey = store.month.monthKey
        await loadDraftPreview()
      }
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
      .sheet(item: $fundDetailCategory) { category in
        FundDetailsSheet(store: store, categoryID: category.id)
      }
      .sheet(item: $assignFundsAccount) { account in
        AssignFundsSheet(store: store, accountID: account.id)
      }
      .sheet(isPresented: $showingAddGroup) {
        AddGroupSheet(store: store)
      }
      .sheet(item: $addingToGroup) { group in
        AddCategorySheet(store: store, initialGroupID: group.id)
      }
      .sheet(item: $renamingGroup) { group in
        RenameSheet(title: "Rename group", initialName: group.name) { newName in
          store.renameGroup(id: group.id, name: newName)
        }
      }
      .sheet(item: $detailCategory) { category in
        BudgetItemDetailSheet(store: store, categoryID: category.id) { deleted in
          if let home = detailHome {
            deletedBackup = .category(
              groupID: home.groupID, index: home.index, category: deleted)
          }
        }
      }
      .confirmationDialog(
        "Delete this group?",
        isPresented: deleteGroupDialog,
        titleVisibility: .visible
      ) {
        Button("Delete group", role: .destructive) {
          if let group = confirmingDeleteGroup,
            let idx = store.month.groups.firstIndex(where: { $0.id == group.id })
          {
            BudgetHaptics.light()
            deletedBackup = .group(group, idx)
            store.deleteGroup(id: group.id)
          }
          confirmingDeleteGroup = nil
        }
        Button("Cancel", role: .cancel) { confirmingDeleteGroup = nil }
      } message: {
        Text(
          "Its categories and their planned money go away; past transactions keep their history."
        )
      }
      .confirmationDialog(
        groupMenuTarget?.name ?? "Group actions",
        isPresented: groupMenuDialog,
        titleVisibility: .visible
      ) {
        if let group = groupMenuTarget {
          if !group.isIncomeGroup {
            Button("Add category here") { addingToGroup = group }
          }
          Button("Rename group") { renamingGroup = group }
          Button("Delete group", role: .destructive) {
            confirmingDeleteGroup = group
          }
        }
        Button("Cancel", role: .cancel) {}
      }
    }
  }

  /// Home content without the navigation chrome (plan 11): the body wraps
  /// this in a `NavigationStack`; the screenshot harness renders it inside a
  /// plain `ScrollView` because `ImageRenderer` cannot host navigation
  /// containers. Public for the harness only.
  public var homeStack: some View {
    ScrollViewReader { proxy in
      ScrollView {
        homeVStack {
          withAnimation {
            proxy.scrollTo("overspent", anchor: .top)
          }
        }
      }
    }
  }

  /// The home column without scrolling chrome, for the harness renderer.
  public func homeVStack(scrollToOverspent: @escaping () -> Void = {}) -> some View {
    VStack(spacing: 16) {
      headerBlock
      draftCard
      if let message = syncErrorMessage, !errorBannerDismissed {
        errorBanner(message)
      }
      pendingSyncNote
      LeftToAssignHero(
        left: EnvelopeMath.leftToAssign(store.month),
        hasPlan: hasPlan,
        onAddIncome: { showingAddIncome = true },
        onFixOverspend: scrollToOverspent
      )
      summaryCard
      LensToggle(lens: $lens)
        .padding(.horizontal, 4)
        .onChange(of: lens) { _, newLens in
          LensMemory.save(newLens, monthKey: store.month.monthKey)
        }
      incomeCard
      if store.month.groups.isEmpty {
        emptyPlanCard
      } else {
        overspentCard
          .id("overspent")
        ForEach(store.month.groups) { group in
          groupCard(group)
        }
        hiddenSection
      }
      balancerSection
      if let deletedBackup {
        undoBanner(deletedBackup)
      }
    }
    .padding()
  }

  /// Closed months are read-only (plan 10): no adds, edits, covers, or
  /// deletes — the lock badge explains why.
  private var isLocked: Bool { store.isClosed }

  /// Month switcher header (plan 11 §4.1): dropdown jump + create-next-month
  /// when a coordinator is present; plain title row otherwise.
  @ViewBuilder
  private var headerBlock: some View {
    if let coordinator {
      MonthSwitcherView(
        coordinator: coordinator, monthKey: monthBinding,
        onSelect: { key in onSelectMonth?(key) }
      )
    }
  }

  /// Rollover-draft review card (plan 10 → 11): one-tap confirm for drafts
  /// created from the previous month.
  @ViewBuilder
  private var draftCard: some View {
    if let preview = draftPreview, let coordinator {
      RolloverPreviewCard(preview: preview) {
        try? coordinator.confirmDraft(store.month.monthKey)
        draftPreview = nil
      }
    }
  }

  private var hasPlan: Bool {
    !store.month.groups.isEmpty || store.month.plannedIncome != 0
  }

  private var monthBinding: Binding<String> {
    Binding(
      get: { monthMenuKey.isEmpty ? store.month.monthKey : monthMenuKey },
      set: { monthMenuKey = $0 }
    )
  }

  private func openDetail(_ category: BudgetCategory) {
    if let (groupID, index) = locateHome(of: category.id) {
      detailHome = (groupID, index)
    } else {
      detailHome = nil
    }
    detailCategory = category
  }

  private func locateHome(of categoryID: UUID) -> (UUID, Int)? {
    for group in store.month.groups {
      if let idx = group.categories.firstIndex(where: { $0.id == categoryID }) {
        return (group.id, idx)
      }
    }
    return nil
  }

  private func groupID(containing categoryID: UUID) -> UUID? {
    store.month.groups.first(where: { group in
      group.categories.contains(where: { $0.id == categoryID })
    })?.id
  }

  private var deleteGroupDialog: Binding<Bool> {
    Binding(
      get: { confirmingDeleteGroup != nil },
      set: { if !$0 { confirmingDeleteGroup = nil } }
    )
  }

  private var groupMenuDialog: Binding<Bool> {
    Binding(
      get: { groupMenuTarget != nil },
      set: { if !$0 { groupMenuTarget = nil } }
    )
  }

  /// Draft badge support (plan 10 → 11): when the open month is a rollover
  /// draft, show the reviewable preview with a one-tap confirm.
  private func loadDraftPreview() async {
    draftPreview = nil
    guard let coordinator,
      coordinator.descriptor(for: store.month.monthKey)?.state == .draft,
      let from = coordinator.descriptor(for: store.month.monthKey)?.rolloverFrom
    else { return }
    draftPreview = try? await coordinator.previewRollover(from: from)
  }

  /// Pending-sync state (plan 11 §3.1): surfaces outbox depth, never blocks.
  @ViewBuilder
  private var pendingSyncNote: some View {
    let depth = outbox.pending.count
    if depth > 0 {
      Label(
        "\(depth) change\(depth == 1 ? "" : "s") waiting to sync",
        systemImage: "cloud.fill"
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityLabel("\(depth) changes waiting to sync")
    }
  }

  /// Delete-undo banner (plan 11 §4.2): restores the last deleted group or
  /// category to its home via the store's restore APIs.
  private func undoBanner(_ backup: DeletedBackup) -> some View {
    HStack {
      Image(systemName: "trash")
        .foregroundStyle(.secondary)
      Text(undoMessage(backup))
        .font(.footnote)
      Spacer()
      Button("Undo") {
        switch backup {
        case .group(let group, let idx):
          store.restoreGroup(group, at: idx)
        case .category(let groupID, let idx, let category):
          store.restoreCategory(groupID: groupID, index: idx, category: category)
        }
        deletedBackup = nil
      }
      .font(.footnote.bold())
      Button {
        deletedBackup = nil
      } label: {
        Image(systemName: "xmark")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Dismiss")
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(undoMessage(backup)). Undo available.")
  }

  private func undoMessage(_ backup: DeletedBackup) -> String {
    switch backup {
    case .group(let group, _):
      return "Deleted group “\(group.name)”"
    case .category(_, _, let category):
      return "Deleted category “\(category.name)”"
    }
  }

  /// Hidden categories (plan 11 §6): collapsed by default, always in
  /// totals, unhide inline. Income-group rows never hide here (they have no
  /// hide affordance).
  @ViewBuilder
  private var hiddenSection: some View {
    let hidden = store.month.groups.filter { !$0.isIncomeGroup }.flatMap { group in
      group.categories.filter(\.isHidden).map { (group, $0) }
    }
    if !hidden.isEmpty {
      VStack(alignment: .leading, spacing: 0) {
        Button {
          collapsedHidden.toggle()
        } label: {
          HStack {
            Image(systemName: collapsedHidden ? "chevron.right" : "chevron.down")
              .font(.footnote)
              .foregroundStyle(.secondary)
              .frame(width: 16)
            Text("Hidden (\(hidden.count))")
              .font(.subheadline)
              .foregroundStyle(.secondary)
            Spacer()
          }
          .padding()
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
          "\(collapsedHidden ? "Expand" : "Collapse") hidden categories, \(hidden.count)"
        )
        if !collapsedHidden {
          Divider().padding(.horizontal)
          ForEach(hidden, id: \.1.id) { _, category in
            hiddenRow(category)
            if category.id != hidden.last?.1.id {
              Divider().padding(.leading)
            }
          }
        }
      }
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color.secondary.opacity(0.08))
      )
    }
  }

  private func hiddenRow(_ category: BudgetCategory) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        Text(category.name)
          .font(.subheadline)
          .foregroundStyle(.secondary)
        Text(
          "spent \(Money.string(cents: category.spent)) · \(Money.string(cents: category.remaining)) left"
        )
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
      }
      Spacer()
      Button("Unhide") {
        store.setCategoryHidden(id: category.id, hidden: false)
      }
      .font(.footnote.bold())
      .foregroundStyle(.green)
    }
    .padding(.horizontal)
    .padding(.vertical, 8)
    .accessibilityLabel("\(category.name), hidden")
    .accessibilityHint("Unhide this category")
  }

  // MARK: Account balancer (plan 06 Part C).

  /// Derived balancer (no new server state): step banner while funds lack
  /// homes, per-account Difference cards, balanced success state. Hidden
  /// entirely while no funds exist (ordinary months stay quiet).
  @ViewBuilder
  private var balancerSection: some View {
    if !store.liveFunds.isEmpty {
      let unassigned = store.unassignedFunds
      let accounts = store.balancerAccounts
      let allBalanced = unassigned.isEmpty
        && accounts.allSatisfy { store.difference(accountID: $0.id) == 0 }
      VStack(alignment: .leading, spacing: 12) {
        if unassigned.isEmpty {
          Label(
            allBalanced
              ? "Balanced — every fund has a home and every account reconciles."
              : "Every fund has a home — now match the account balances below.",
            systemImage: allBalanced ? "checkmark.circle" : "info.circle"
          )
          .font(.footnote)
          .foregroundStyle(allBalanced ? .green : .secondary)
        } else {
          VStack(alignment: .leading, spacing: 4) {
            Label(
              "\(unassigned.count) fund\(unassigned.count == 1 ? "" : "s") left to assign",
              systemImage: "tray.and.arrow.down"
            )
            .font(.subheadline.bold())
            .foregroundStyle(.orange)
            Text(
              "Each fund should represent real money saved in bank accounts — assign each fund to the account where it's located! (\(unassigned.map(\.category.name).joined(separator: ", ")))"
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
          }
          .accessibilityLabel(
            "\(unassigned.count) funds left to assign: \(unassigned.map(\.category.name).joined(separator: ", "))"
          )
        }
        ForEach(accounts) { account in
          balancerCard(account)
        }
      }
      .padding()
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color.secondary.opacity(0.12))
      )
    }
  }

  private func balancerCard(_ account: Account) -> some View {
    let assigned = store.liveFunds.filter {
      store.assignedAccountID(for: $0.state.id) == account.id
    }
    let assignedTotal = assigned.reduce(0) { $0 + $1.category.remaining }
    let balance = store.currentBalance(accountID: account.id) ?? 0
    let difference = balance - assignedTotal
    return VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(account.nickname)
          .font(.subheadline.bold())
        if account.closedAt != nil {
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
        Text(Money.string(cents: balance))
          .font(.subheadline)
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }
      HStack {
        Text("Difference")
          .font(.footnote.bold())
        Spacer()
        Text(Money.string(cents: difference))
          .font(.footnote.bold())
          .monospacedDigit()
          .foregroundStyle(difference == 0 ? .green : .orange)
      }
      .accessibilityLabel(
        "\(account.nickname) difference, \(Money.string(cents: difference))")
      Text(
        difference == 0
          ? "This account holds exactly its assigned funds."
          : difference > 0
            ? "\(Money.string(cents: difference)) in this account isn't assigned to a fund yet."
            : "\(Money.string(cents: -difference)) over-assigned — the funds expect more than this account holds."
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 4) {
        Text("Total Funds Balance: \(Money.string(cents: assignedTotal))")
          .font(.caption.bold())
          .foregroundStyle(.secondary)
        ForEach(assigned, id: \.state.id) { entry in
          HStack {
            Button { fundDetailCategory = entry.category } label: {
              Text(entry.category.name)
                .font(.caption)
                .foregroundStyle(.primary)
            }
            .buttonStyle(.plain)
            Spacer()
            Text(Money.string(cents: entry.category.remaining))
              .font(.caption)
              .monospacedDigit()
              .foregroundStyle(.secondary)
            Button {
              store.unassignFund(entry.state.id)
            } label: {
              Image(systemName: "xmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Unassign \(entry.category.name) from \(account.nickname)")
          }
        }
      }
      Button { assignFundsAccount = account } label: {
        Label("Assign Funds", systemImage: "tray.and.arrow.down")
          .font(.footnote.bold())
      }
      .buttonStyle(.plain)
      .foregroundStyle(.green)
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(Color.secondary.opacity(0.08))
    )
  }

  // MARK: Hero banner — the zero-based answer: plannedIncome - totalPlanned.
  // (Hero UI now lives in `LeftToAssignHero` — `Views/Budget/` — with empty,
  // assigned, and over states plus one-tap guidance.)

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
      BudgetProgressBar(progress: progress, tint: .green)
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
        .disabled(isLocked)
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
        .disabled(isLocked)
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
        BudgetProgressBar(progress: progress, tint: .green)
      }
      .padding(.horizontal)
      .padding(.vertical, 8)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .contextMenu {
      if !isLocked {
        Button(
          expectation.heldForNextMonth ? "Unhold for this month" : "Hold for next month"
        ) {
          store.setHeldForNextMonth(id: expectation.id, held: !expectation.heldForNextMonth)
        }
        Button("Delete paycheck", role: .destructive) {
          store.deleteIncomeExpectation(id: expectation.id)
        }
      }
    }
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
              .buttonStyle(.plain)
              .foregroundStyle(.blue)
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
    let visible = group.categories.filter { !$0.isHidden }
    let planned = visible.reduce(0) { $0 + $1.planned }
    let spent = visible.reduce(0) { $0 + $1.spent }
    let collapsed = collapsedGroups.contains(group.id)
    return VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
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
            if group.isIncomeGroup {
              VStack(alignment: .trailing, spacing: 2) {
                Text("received \(Money.string(cents: spent))")
                  .font(.subheadline.bold())
                  .monospacedDigit()
                  .foregroundStyle(.green)
              }
            } else {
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
          }
          .padding()
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(collapsed ? "Expand \(group.name)" : "Collapse \(group.name)")
        if isReordering {
          groupReorderButtons(group)
        } else if !isLocked {
          Button {
            groupMenuTarget = group
          } label: {
            Image(systemName: "ellipsis.circle")
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .padding(.trailing, 12)
              .padding(.vertical, 12)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Actions for \(group.name)")
        }
      }
      .contextMenu {
        if !isLocked {
          // Income categories are created via the Add-income flow (their
          // activity reads as received) — the generic adder stays away.
          if !group.isIncomeGroup {
            Button("Add category here") { addingToGroup = group }
          }
          Button("Rename group") { renamingGroup = group }
          Button("Delete group", role: .destructive) {
            confirmingDeleteGroup = group
          }
        }
      }

      if !collapsed {
        Divider().padding(.horizontal)
        let list = group.isIncomeGroup ? group.categories : visible
        ForEach(list) { category in
          categoryRow(category, income: group.isIncomeGroup, group: group)
          if category.id != list.last?.id {
            Divider().padding(.leading)
          }
        }
        if !group.isIncomeGroup, !isLocked {
          Divider().padding(.horizontal)
          Button {
            addingToGroup = group
          } label: {
            Label("Add category", systemImage: "plus.circle")
              .font(.footnote)
              .foregroundStyle(.green)
              .padding(.horizontal)
              .padding(.vertical, 10)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Add category to \(group.name)")
        }
      }
    }
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
  }

  /// Group up/down movers (edit mode): reorder affordance that works with
  /// VoiceOver where drag handles don't.
  private func groupReorderButtons(_ group: CategoryGroup) -> some View {
    let ids = store.month.groups.map(\.id)
    guard let idx = ids.firstIndex(of: group.id) else { return AnyView(EmptyView()) }
    return AnyView(
      VStack(spacing: 2) {
        Button {
          store.moveGroup(id: group.id, to: idx - 1)
        } label: {
          Image(systemName: "chevron.up")
            .font(.caption)
        }
        .disabled(idx == 0)
        .accessibilityLabel("Move \(group.name) up")
        Button {
          store.moveGroup(id: group.id, to: idx + 1)
        } label: {
          Image(systemName: "chevron.down")
            .font(.caption)
        }
        .disabled(idx == ids.count - 1)
        .accessibilityLabel("Move \(group.name) down")
      }
      .foregroundStyle(.secondary)
      .padding(.trailing, 12)
    )
  }

  /// Income rows (plan 05) show received wording and no assign affordance
  /// (income planned lives on expectations); expense rows keep the
  /// spent/remaining lens with inline assign/cover, plus a Fund pill
  /// (plan 06) opening Fund Details.
  ///
  /// Plan 11 lens readings: Planned edits the goal pill; Spent foregrounds
  /// actuals with a spent ring; Remaining foregrounds leftover math with a
  /// blue progress bar. The hero stays pinned across all three.
  private func categoryRow(
    _ category: BudgetCategory, income: Bool = false, group: CategoryGroup? = nil
  ) -> some View {
    let progress = category.planned > 0 ? Double(category.spent) / Double(category.planned) : 0
    let remaining = category.remaining
    let remainingProgress =
      category.planned > 0 ? Double(remaining) / Double(category.planned) : 0
    return VStack(alignment: .leading, spacing: 6) {
      HStack {
        Button {
          openDetail(category)
        } label: {
          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
              Text(category.name)
                .font(.subheadline)
                .foregroundStyle(.primary)
              if !income, let fund = store.fundState(for: category.id), fund.isAlive {
                if fund.isFavorite {
                  Image(systemName: "star.fill")
                    .font(.caption2)
                    .foregroundStyle(.yellow)
                    .accessibilityLabel("Favorite fund")
                }
              }
              dueChip(for: category)
            }
            lensCaption(category, income: income)
          }
        }
        .buttonStyle(.plain)
        .accessibilityHint("Show details for \(category.name)")
        if isReordering, let group {
          categoryReorderButtons(category, in: group)
        }
        Spacer()
        if !income {
          fundPill(for: category)
        }
        lensValue(category, income: income, progress: progress)
      }
      switch lens {
      case .planned:
        BudgetProgressBar(
          progress: income && category.planned == 0 && category.spent > 0 ? 1 : progress,
          tint: income ? .green : (category.isOverspent ? .red : .green)
        )
      case .spent:
        BudgetProgressBar(
          progress: progress,
          tint: category.isOverspent ? .red : .green
        )
      case .remaining:
        BudgetProgressBar(
          progress: remainingProgress,
          tint: category.isOverspent ? .red : .blue
        )
      }
    }
    .padding(.horizontal)
    .padding(.vertical, 8)
    .contextMenu {
      if !isLocked {
        Button("Details") { openDetail(category) }
        if !income {
          if category.isOverspent {
            Button("Move money to cover") { coveringCategory = category }
          } else {
            Button("Edit planned amount") { editingCategory = category }
          }
          Button(category.isHidden ? "Unhide" : "Hide") {
            store.setCategoryHidden(id: category.id, hidden: !category.isHidden)
          }
          if let group {
            let idx = group.categories.firstIndex(where: { $0.id == category.id })
            Button("Move up") {
              if let idx { store.moveCategory(id: category.id, toGroup: group.id, at: idx - 1) }
            }
            Button("Move down") {
              if let idx { store.moveCategory(id: category.id, toGroup: group.id, at: idx + 1) }
            }
            Menu("Move to group") {
              ForEach(store.month.groups.filter { $0.id != group.id }) { target in
                Button(target.name) {
                  store.moveCategory(
                    id: category.id, toGroup: target.id, at: target.categories.count)
                }
              }
            }
          }
          Button("Rename") { openDetail(category) }
          Button("Delete", role: .destructive) {
            if let home = locateHome(of: category.id) {
              deletedBackup = .category(
                groupID: home.0, index: home.1, category: category)
            }
            store.deleteCategory(id: category.id)
          }
        }
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(
      "\(category.name), \(lensAccessibility(category, income: income))"
    )
  }

  /// Due-date chip for funds (plan 11 §2): quiet countdown next to the name.
  @ViewBuilder
  private func dueChip(for category: BudgetCategory) -> some View {
    if let fund = store.fundState(for: category.id), fund.isAlive,
      let due = fund.dueDate
    {
      Text("Due \(due.formatted(.dateTime.month(.abbreviated).day()))")
        .font(.caption2.bold())
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
          RoundedRectangle(cornerRadius: 6)
            .fill(Color.blue.opacity(0.15))
        )
        .foregroundStyle(.blue)
        .accessibilityLabel(
          "\(category.name) fund due \(due.formatted(.dateTime.month(.wide).day()))")
    }
  }

  /// Category up/down movers (edit mode): reorder affordance that works
  /// with VoiceOver where drag handles don't. Cross-group moves live in the
  /// row's context menu ("Move to group").
  private func categoryReorderButtons(_ category: BudgetCategory, in group: CategoryGroup) -> some View {
    guard let idx = group.categories.firstIndex(where: { $0.id == category.id }) else {
      return AnyView(EmptyView())
    }
    return AnyView(
      VStack(spacing: 2) {
        Button {
          store.moveCategory(id: category.id, toGroup: group.id, at: idx - 1)
        } label: {
          Image(systemName: "chevron.up")
            .font(.caption)
        }
        .disabled(idx == 0)
        .accessibilityLabel("Move \(category.name) up")
        Button {
          store.moveCategory(id: category.id, toGroup: group.id, at: idx + 1)
        } label: {
          Image(systemName: "chevron.down")
            .font(.caption)
        }
        .disabled(idx == group.categories.count - 1)
        .accessibilityLabel("Move \(category.name) down")
      }
      .foregroundStyle(.secondary)
    )
  }

  private func moveCategory(_ category: BudgetCategory, in group: CategoryGroup, by delta: Int) {
    guard let idx = group.categories.firstIndex(where: { $0.id == category.id }) else {
      return
    }
    store.moveCategory(id: category.id, toGroup: group.id, at: idx + delta)
  }

  /// Caption line under the name per lens (plan 11 §2).
  private func lensCaption(_ category: BudgetCategory, income: Bool) -> some View {
    Group {
      if income {
        Text("received \(Money.string(cents: category.spent))")
          .foregroundStyle(.secondary)
      } else {
        switch lens {
        case .planned:
          Text("spent \(Money.string(cents: category.spent)) · \(Money.string(cents: category.remaining)) left")
            .foregroundStyle(category.isOverspent ? .red : .secondary)
        case .spent:
          Text("of \(Money.string(cents: category.planned)) planned")
            .foregroundStyle(.secondary)
        case .remaining:
          Text("spent \(Money.string(cents: category.spent)) of \(Money.string(cents: category.planned))")
            .foregroundStyle(category.isOverspent ? .red : .secondary)
        }
      }
    }
    .font(.caption)
    .monospacedDigit()
  }

  /// Trailing value per lens: planned pill (tap to edit/cover), spent
  /// actual, or remaining math.
  @ViewBuilder
  private func lensValue(
    _ category: BudgetCategory, income: Bool, progress: Double
  ) -> some View {
    if income {
      Text(Money.string(cents: category.spent))
        .font(.subheadline.bold())
        .monospacedDigit()
        .foregroundStyle(.green)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .accessibilityLabel("\(category.name), received \(Money.string(cents: category.spent))")
    } else {
      switch lens {
      case .planned:
        Button {
          if isLocked { return }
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
        .disabled(isLocked)
        .accessibilityHint(category.isOverspent ? "Move money to cover \(category.name)" : "Edit planned amount for \(category.name)")
      case .spent:
        Text(Money.string(cents: category.spent))
          .font(.subheadline.bold())
          .monospacedDigit()
          .foregroundStyle(category.isOverspent ? .red : .primary)
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
      case .remaining:
        Text(Money.string(cents: category.remaining))
          .font(.subheadline.bold())
          .monospacedDigit()
          .foregroundStyle(category.isOverspent ? .red : .blue)
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
      }
    }
  }

  private func lensAccessibility(_ category: BudgetCategory, income: Bool) -> String {
    if income {
      return "received \(Money.string(cents: category.spent))"
    }
    switch lens {
    case .planned:
      return "planned \(Money.string(cents: category.planned)), spent \(Money.string(cents: category.spent)), remaining \(Money.string(cents: category.remaining))"
    case .spent:
      return "spent \(Money.string(cents: category.spent)) of \(Money.string(cents: category.planned)) planned"
    case .remaining:
      return "\(Money.string(cents: category.remaining)) remaining of \(Money.string(cents: category.planned)) planned"
    }
  }

  /// Fund pill (plan 06): green while flagged (opens Fund Details), quiet
  /// outline otherwise (opens the same sheet to make it a fund).
  private func fundPill(for category: BudgetCategory) -> some View {
    let isLive = store.fundState(for: category.id)?.isAlive == true
    return Button { fundDetailCategory = category } label: {
      Text("Fund")
        .font(.caption.bold())
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
          RoundedRectangle(cornerRadius: 8)
            .fill(isLive ? Color.green.opacity(0.2) : Color.secondary.opacity(0.12))
        )
        .foregroundStyle(isLive ? .green : .secondary)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(
      isLive ? "Fund details for \(category.name)" : "Make \(category.name) a fund")
  }

  // MARK: Empty state.

  private var emptyPlanCard: some View {
    VStack(spacing: 10) {
      Image(systemName: "list.bullet.rectangle")
        .font(.largeTitle)
        .foregroundStyle(.secondary)
      Text("Assign your first dollar")
        .font(.headline)
      Text("Set your planned income, add a group, then give every dollar a job.")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      HStack(spacing: 20) {
        Button {
          showingAddIncome = true
        } label: {
          Label("Add income", systemImage: "plus.circle")
        }
        Button {
          showingAddGroup = true
        } label: {
          Label("Add group", systemImage: "folder.badge.plus")
        }
      }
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
          BudgetProgressBar(progress: progress, tint: .green)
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

/// Fund Details sheet (plan 06 §2.3): Current Balance (derived), Target
/// Amount, Due Date, Favorite toggle, fund explainer with the make-a-fund
/// CTA. Save writes one `fund` row; unmaking keeps history.
struct FundDetailsSheet: View {
  @ObservedObject var store: BudgetStore
  let categoryID: UUID
  @Environment(\.dismiss) private var dismiss
  @State private var isFund = false
  @State private var target = ""
  @State private var hasDueDate = false
  @State private var dueDate = Date()
  @State private var isFavorite = false
  @State private var didLoad = false

  private var category: BudgetCategory? {
    store.month.groups.flatMap(\.categories).first(where: { $0.id == categoryID })
  }

  private var targetCents: Int?? {
    let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return .some(nil) }
    guard let cents = centsFromDollars(trimmed), cents >= 0 else { return nil }
    return .some(cents)
  }

  var body: some View {
    NavigationStack {
      Group {
        if let category {
          fundForm(category)
        } else {
          Text("This budget item no longer exists.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle(category?.name ?? "Fund")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            guard let parsed = targetCents else { return }
            store.setFundState(
              categoryID: categoryID, isFund: isFund, targetAmount: parsed,
              dueDate: hasDueDate ? dueDate : nil, isFavorite: isFavorite)
            dismiss()
          }
          .disabled(targetCents == nil)
        }
      }
      .onAppear {
        guard !didLoad else { return }
        didLoad = true
        if let existing = store.fundState(for: categoryID) {
          isFund = existing.isFund
          target = existing.targetAmount.map { dollarsText(cents: $0) } ?? ""
          hasDueDate = existing.dueDate != nil
          dueDate = existing.dueDate ?? Date()
          isFavorite = existing.isFavorite
        }
      }
    }
  }

  private func fundForm(_ category: BudgetCategory) -> some View {
    let balance = category.remaining
    return Form {
      Section {
        Toggle("Fund", isOn: $isFund)
        if !isFund {
          Text(
            "Funds are for saving toward expenses — a bill due in three months, plan a little each month, have the full amount by then. Leftover carries month-to-month. Turn this on to track Current vs Target here and assign its money to an account in the balancer."
          )
          .font(.footnote)
          .foregroundStyle(.secondary)
        }
      }
      Section("Current Balance") {
        HStack {
          Text("In this fund now")
          Spacer()
          Text(Money.string(cents: balance))
            .font(.headline)
            .monospacedDigit()
            .foregroundStyle(balance < 0 ? .red : .primary)
        }
        .accessibilityLabel(
          "Current balance, \(Money.string(cents: balance))")
      }
      Section("Target Amount") {
        TextField("No target", text: $target)
          .decimalKeyboard()
        Text("The total to save (soft progress display — envelope math stays authoritative).")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      Section("Due Date") {
        Toggle("Has due date", isOn: $hasDueDate)
        if hasDueDate {
          DatePicker("Due", selection: $dueDate, displayedComponents: .date)
        }
      }
      Section {
        Toggle("Favorite", isOn: $isFavorite)
      }
    }
  }
}

/// Assign Funds sheet (plan 06 §2.4): account header with balance,
/// multi-select checkboxes over the fund list + Select All (checks every
/// unassigned fund). Save disabled until ≥1 selected; one atomic write.
struct AssignFundsSheet: View {
  @ObservedObject var store: BudgetStore
  let accountID: UUID
  @Environment(\.dismiss) private var dismiss
  @State private var selection = Set<UUID>()
  @State private var didLoad = false

  private var account: Account? { store.account(id: accountID) }

  private var unassignedIDs: Set<UUID> {
    Set(store.unassignedFunds.map(\.state.id))
  }

  var body: some View {
    NavigationStack {
      Group {
        if let account {
          assignForm(account)
        } else {
          Text("This account no longer exists.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Assign Funds")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            if store.setAssignedFunds(accountID: accountID, fundIDs: Array(selection)) {
              dismiss()
            }
          }
          .disabled(selection.isEmpty)
        }
      }
      .onAppear {
        guard !didLoad else { return }
        didLoad = true
        selection = Set(store.liveFunds.filter {
          store.assignedAccountID(for: $0.state.id) == accountID
        }.map(\.state.id))
      }
    }
  }

  private func assignForm(_ account: Account) -> some View {
    let balance = store.currentBalance(accountID: account.id) ?? 0
    return Form {
      Section {
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(account.nickname)
              .font(.headline)
            Text("Assign Funds to")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Spacer()
          Text(Money.string(cents: balance))
            .font(.headline)
            .monospacedDigit()
        }
        .accessibilityLabel(
          "Assign funds to \(account.nickname), balance \(Money.string(cents: balance))")
      }
      Section {
        HStack {
          Spacer()
          Button("Select All") { selection.formUnion(unassignedIDs) }
            .font(.footnote.bold())
            .disabled(unassignedIDs.isEmpty)
        }
        if store.liveFunds.isEmpty {
          Text("No funds yet — flag a budget item as a fund first.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        ForEach(store.liveFunds, id: \.state.id) { entry in
          let location = store.assignedAccountID(for: entry.state.id)
          Button {
            if selection.contains(entry.state.id) {
              selection.remove(entry.state.id)
            } else {
              selection.insert(entry.state.id)
            }
          } label: {
            HStack {
              Image(
                systemName: selection.contains(entry.state.id)
                  ? "checkmark.square.fill" : "square")
                .foregroundStyle(
                  selection.contains(entry.state.id) ? .green : .secondary)
              VStack(alignment: .leading, spacing: 1) {
                Text(entry.category.name)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                Text(locationCaption(location))
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              Spacer()
              Text(Money.string(cents: entry.category.remaining))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.primary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            "\(entry.category.name), \(locationCaption(location)), \(selection.contains(entry.state.id) ? "selected" : "not selected")"
          )
        }
      }
    }
  }

  private func locationCaption(_ location: UUID?) -> String {
    guard let location,
      let name = store.account(id: location)?.nickname
    else { return "Unassigned" }
    return location == accountID ? "Here" : "In \(name)"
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
              BudgetHaptics.success()
              dismiss()
            }
          }
          .disabled(!canMove)
        }
      }
    }
  }
}
