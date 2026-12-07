import Combine
import Foundation

/// Offline-first store: JSON snapshot on disk + outbox of unsynced changes.
///
/// Sync never writes SQLite directly. Local mutations update the snapshot
/// immediately (offline-first) and append an opaque envelope to the outbox;
/// `SyncEngine` drains the outbox through `POST /sync` so the changelog /
/// merkle on the shim stays correct (plan.md §4).
@MainActor
public final class BudgetStore: ObservableObject {
  @Published public private(set) var month: BudgetMonth
  @Published public private(set) var transactions: [BudgetTransaction]
  /// Expunged transaction ids → tombstone time (plan 02). Suppresses
  /// older-or-equal live versions so a delete→restore→delete race converges
  /// and re-delivered deletes never resurrect. Persisted in the snapshot.
  /// Growth: one small entry per expunged id, scoped to the month file (not
  /// global) — a decade of heavy trash is ~KBs next to the snapshot. No cap
  /// by design: evicting an entry while its delete envelope is still live on
  /// peers would resurrect the row, so correctness keeps every entry.
  public private(set) var tombstones: [UUID: Date] = [:]
  /// Tokenized search index over the snapshot (plan 09): word tokens over
  /// payee display/imported/notes/check/amount strings, rebuilt on snapshot
  /// apply and updated incrementally per batch — never a full rescan per
  /// keystroke. `searchIndexVersion` bumps on every index mutation so
  /// queries can assert freshness across sync pages.
  private var searchIndex = TransactionSearchIndex()
  public private(set) var searchIndexVersion: UInt64 = 0
  /// Expunged uncategorized spend (plan 02): `spent` folded into categories
  /// survives emptying the trash (it lives on the category), but unassigned
  /// spend lives ONLY in `transactions` — without this ledger, expunging an
  /// uncategorized row would refund it in the Budget summary. Credited on
  /// every expunge (local `emptyTrash` and remote tombstones alike);
  /// surfaced in the summary as historical spend. Persisted in the snapshot.
  public private(set) var expungedUnassignedCents: Int = 0
  /// Structure clock + per-id delete clocks (plan 11): whole-month LWW for
  /// group/category membership/names/order/planned/hidden. Bumped on every
  /// local structure or planned-amount mutation; remote `.structure` pages
  /// adopt only when newer. Tombstone entries carry their delete time so a
  /// delete→restore→sync race converges instead of flapping (P0-1):
  /// adopting a newer page merges clocks by max and drops locally-held
  /// entries the page no longer carries (restore-wins). Persisted in the
  /// snapshot as mark arrays.
  public private(set) var structureVersion: Date = .distantPast
  public private(set) var deletedGroupIDs: [UUID: Date] = [:]
  public private(set) var deletedCategoryIDs: [UUID: Date] = [:]
  /// Set when the on-disk snapshot fails to decode (file moved aside, see `load()`).
  @Published public private(set) var lastLoadError: String?
  /// Canonical payees + raw-name aliases (plan 03). Household-shared data
  /// tunneled through the blind sync as `payee` / `payee-alias` envelopes;
  /// rows sync by id with LWW on `updatedAt`. Persisted in the HOUSEHOLD
  /// file (`household-payees.json`), not the monthly snapshot — aliases are
  /// shared per-household, so every month store in the directory reads and
  /// writes the same rows.
  @Published public private(set) var payees: [Payee] = []
  @Published public private(set) var aliases: [PayeeAlias] = []

  private let fileURL: URL
  private let outbox: OutboxStore
  /// Forwards `OutboxStore.objectWillChange` so views observing only the
  /// store re-render when the outbox drains: `SyncEngine` removes entries
  /// via `outbox.removeFirst` directly (no store mutation), so without this
  /// the per-row pending-upload dots would never clear after a sync.
  /// Derived `pendingUploadTransactionIDs` reads the outbox live, so the
  /// forward is all the views need.
  private var outboxCancellable: AnyCancellable?

  /// Household directory owning `budget-<monthKey>.json` (also hosts
  /// `outbox.json` and `deferred-<monthKey>.json`). Exposed so `SyncEngine`
  /// can route/replay deferred month payloads without re-deriving paths.
  public let directoryURL: URL

  public init(monthKey: String, directory: URL, outbox: OutboxStore) {
    self.fileURL = directory.appendingPathComponent("budget-\(monthKey).json")
    self.directoryURL = directory
    self.outbox = outbox
    self.month = BudgetMonth(monthKey: monthKey)
    self.transactions = []
    self.tombstones = [:]
    self.expungedUnassignedCents = 0
    self.expectations = []
    self.fundStates = []
    self.fundAssignments = []
    // Views observe the store, not the outbox: forward its publisher so
    // outbox-only changes (sync drain) still drive view updates.
    outboxCancellable = outbox.objectWillChange.sink { [weak self] _ in
      self?.objectWillChange.send()
    }
    load()
    loadPayeeLedger()
    loadAccountLedger()
    if synthesizeMissingPayees() { persistSnapshot() }
    if migrateLegacyIncome() { persistSnapshot() }
    rebuildSearchIndex()
  }

  // MARK: - Budget structure CRUD (plan 11)

  /// Visible groups in order (hidden categories stay on their group; the
  /// list UI sections them separately).
  public var visibleGroups: [CategoryGroup] { month.groups }

  /// Current structure payload for enqueue (tombstone clocks included so
  /// deletes converge; spent rides along but is never authoritative).
  /// Marks sort by id for deterministic envelopes.
  private func currentStructurePayload(clock: Date) -> MonthStructure {
    MonthStructure(
      groups: month.groups,
      deletedGroupIDs: deletedGroupIDs.map { TombstoneMark(id: $0.key, at: $0.value) }
        .sorted(by: { $0.id.uuidString < $1.id.uuidString }),
      deletedCategoryIDs: deletedCategoryIDs.map { TombstoneMark(id: $0.key, at: $0.value) }
        .sorted(by: { $0.id.uuidString < $1.id.uuidString }),
      updatedAt: clock)
  }

  /// Publish a local structure mutation: bump the clock, persist, enqueue
  /// one `.structure` envelope on the shared budget pipeline.
  private func touchStructure(clock: Date = Date()) {
    let at = max(clock, structureVersion.addingTimeInterval(0.001))
    structureVersion = at
    outbox.append(.structure(currentStructurePayload(clock: at)), monthKey: month.monthKey)
    persistSnapshot()
  }

  /// Adopt a remote structure payload (LWW whole-month): newer wins;
  /// ties-or-older are a no-op. Membership/names/order/planned/hidden come
  /// from the payload; `spent` is preserved by id from the current month
  /// (event-sourced, never clobbered by a structure page); ids with live
  /// tombstone entries stay filtered. Categories the payload introduces that
  /// this store has never seen re-fold their spent from local transactions
  /// (a transaction page that arrived before the category must not
  /// under-count). Tombstone clocks merge by max; a locally-held entry the
  /// newer payload no longer carries is dropped (the peer restored it, or
  /// never saw the delete — whole-month LWW). Fund/income rows keyed by
  /// adopted-away ids keep riding (liveFunds/liveExpectations skip missing
  /// categories). Returns whether state mutated.
  @discardableResult
  public func applyStructurePayload(_ payload: MonthStructure) -> Bool {
    guard !isClosed else { return false }
    guard applyStructurePayloadInMemory(payload) else { return false }
    persistSnapshot()
    return true
  }

  /// In-memory core (batch path persists once via `applyRemoteBatch`).
  @discardableResult
  private func applyStructurePayloadInMemory(_ payload: MonthStructure) -> Bool {
    guard payload.updatedAt > structureVersion else { return false }
    let spentByID = Dictionary(
      uniqueKeysWithValues: month.groups.flatMap(\.categories).map { ($0.id, $0.spent) })
    // Per-id clock merge (P0-1): keep the newest delete time per id, then
    // drop locally-held entries the newer page no longer carries.
    for mark in payload.deletedGroupIDs {
      deletedGroupIDs[mark.id] = max(deletedGroupIDs[mark.id] ?? .distantPast, mark.at)
    }
    for id in deletedGroupIDs.keys where !payload.deletedGroupIDs.contains(where: { $0.id == id }) {
      if deletedGroupIDs[id, default: .distantPast] < payload.updatedAt {
        deletedGroupIDs.removeValue(forKey: id)
      }
    }
    for mark in payload.deletedCategoryIDs {
      deletedCategoryIDs[mark.id] = max(deletedCategoryIDs[mark.id] ?? .distantPast, mark.at)
    }
    for id in deletedCategoryIDs.keys
      where !payload.deletedCategoryIDs.contains(where: { $0.id == id })
    {
      if deletedCategoryIDs[id, default: .distantPast] < payload.updatedAt {
        deletedCategoryIDs.removeValue(forKey: id)
      }
    }
    month.groups = payload.groups.compactMap { group in
      guard deletedGroupIDs[group.id] == nil else { return nil }
      var next = group
      next.categories = group.categories.compactMap { cat in
        guard deletedCategoryIDs[cat.id] == nil else { return nil }
        var adopted = cat
        if let known = spentByID[cat.id] {
          adopted.spent = known
        } else {
          // Unknown id (never seen locally): re-fold from the register so
          // a transaction page that landed first is not under-counted.
          adopted.spent = foldedSpent(for: cat.id)
        }
        return adopted
      }
      return next
    }
    structureVersion = payload.updatedAt
    return true
  }

  /// Spend currently attributable to `categoryID` in this month's register
  /// (same exclusions as `bumpSpent`: transfers never bump, opening markers
  /// never bump, split parents fan out per child; trashed rows keep their
  /// folded spend, matching the summary). Used when a structure page
  /// introduces an id this store has never seen.
  private func foldedSpent(for categoryID: UUID) -> Int {
    var total = 0
    for tx in transactions {
      guard tx.transferID == nil, !tx.isOpeningBalance else { continue }
      if let splits = tx.splits, !splits.isEmpty {
        for child in splits where child.categoryID == categoryID {
          total += child.amountCents
        }
        continue
      }
      if tx.categoryID == categoryID { total += tx.amountCents }
    }
    return total
  }

  /// Add a group. Blank names are a no-op (`nil`). The Income name is
  /// reserved by convention (case-insensitive): creating a second income
  /// group is refused so envelope math keeps its single-income-group rule.
  @discardableResult
  public func addGroup(name: String) -> UUID? {
    guard !isClosed else { return nil }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if CategoryGroup.isIncomeGroupName(trimmed),
      month.groups.contains(where: \.isIncomeGroup)
    { return nil }
    let group = CategoryGroup(name: trimmed)
    month.groups.append(group)
    touchStructure()
    return group.id
  }

  /// Rename a group. Unknown ids and blank names are a no-op. Renaming
  /// toward "Income" while another income group exists is refused (same
  /// single-income-group rule as add).
  public func renameGroup(id: UUID, name: String) {
    guard !isClosed else { return }
    guard let idx = month.groups.firstIndex(where: { $0.id == id }) else { return }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, month.groups[idx].name != trimmed else { return }
    if CategoryGroup.isIncomeGroupName(trimmed),
      month.groups.contains(where: { $0.id != id && $0.isIncomeGroup })
    { return }
    month.groups[idx].name = trimmed
    touchStructure()
  }

  /// Delete a group and its categories (spent history stays on transactions;
  /// fund/expectation rows keyed by removed ids go quiet via live-lookups).
  /// Unknown ids are a no-op. Returns the removed group for view-level undo.
  @discardableResult
  public func deleteGroup(id: UUID) -> CategoryGroup? {
    guard !isClosed else { return nil }
    guard let idx = month.groups.firstIndex(where: { $0.id == id }) else { return nil }
    let removed = month.groups.remove(at: idx)
    let at = Date()
    deletedGroupIDs[removed.id] = max(deletedGroupIDs[removed.id] ?? .distantPast, at)
    for cat in removed.categories {
      deletedCategoryIDs[cat.id] = max(deletedCategoryIDs[cat.id] ?? .distantPast, at)
    }
    touchStructure()
    return removed
  }

  /// Restore a group removed via `deleteGroup` (view-level undo): tombstones
  /// clear, the group returns at `index` (clamped). Ids already present are
  /// a no-op (never duplicate).
  public func restoreGroup(_ group: CategoryGroup, at index: Int? = nil) {
    guard !isClosed else { return }
    guard !month.groups.contains(where: { $0.id == group.id }) else { return }
    deletedGroupIDs.removeValue(forKey: group.id)
    for cat in group.categories { deletedCategoryIDs.removeValue(forKey: cat.id) }
    let at = min(max(index ?? month.groups.count, 0), month.groups.count)
    month.groups.insert(group, at: at)
    touchStructure()
  }

  /// Move a group to `index` (clamped). Unknown ids and no-op moves skip
  /// the write. Reorder persistence is covered by structure tests.
  public func moveGroup(id: UUID, to index: Int) {
    guard !isClosed else { return }
    guard let from = month.groups.firstIndex(where: { $0.id == id }) else { return }
    let at = min(max(index, 0), month.groups.count - 1)
    guard from != at else { return }
    let group = month.groups.remove(at: from)
    month.groups.insert(group, at: at)
    touchStructure()
  }

  /// Add a category to a group. Unknown groups and blank names are a no-op
  /// (`nil`). Tombstoned ids never resurrect here (fresh ids only).
  @discardableResult
  public func addCategory(groupID: UUID, name: String, planned: Int = 0) -> UUID? {
    guard !isClosed else { return nil }
    guard let gi = month.groups.firstIndex(where: { $0.id == groupID }) else { return nil }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, planned >= 0 else { return nil }
    let cat = BudgetCategory(name: trimmed, planned: planned)
    month.groups[gi].categories.append(cat)
    touchStructure()
    return cat.id
  }

  /// Rename a category. Unknown ids and blank names are a no-op.
  public func renameCategory(id: UUID, name: String) {
    guard !isClosed else { return }
    guard let (gi, ci) = locateCategory(id: id) else { return }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, month.groups[gi].categories[ci].name != trimmed else { return }
    month.groups[gi].categories[ci].name = trimmed
    touchStructure()
  }

  /// Hide/unhide a category (plan 11 §6: hiding warns but allows a nonzero
  /// balance — the flag never touches totals). Unknown ids and no-op
  /// toggles skip the write.
  public func setCategoryHidden(id: UUID, hidden: Bool) {
    guard !isClosed else { return }
    guard let (gi, ci) = locateCategory(id: id) else { return }
    guard month.groups[gi].categories[ci].isHidden != hidden else { return }
    month.groups[gi].categories[ci].isHidden = hidden
    touchStructure()
  }

  /// Delete a category (spent stays historical on the row's transactions).
  /// Unknown ids are a no-op. Returns the removed row + home for undo.
  @discardableResult
  public func deleteCategory(id: UUID) -> (groupID: UUID, index: Int, category: BudgetCategory)? {
    guard !isClosed else { return nil }
    guard let (gi, ci) = locateCategory(id: id) else { return nil }
    let removed = month.groups[gi].categories.remove(at: ci)
    deletedCategoryIDs[removed.id] = max(
      deletedCategoryIDs[removed.id] ?? .distantPast, Date())
    touchStructure()
    return (month.groups[gi].id, ci, removed)
  }

  /// Restore a category removed via `deleteCategory` (view-level undo):
  /// clears the tombstone, returns the row to its group at `index`
  /// (clamped; falls back to the first group carrying the id, else index 0
  /// of group 0 — never crashes on concurrent structure moves).
  public func restoreCategory(groupID: UUID, index: Int, category: BudgetCategory) {
    guard !isClosed else { return }
    guard locateCategory(id: category.id) == nil else { return }
    let gi =
      month.groups.firstIndex(where: { $0.id == groupID })
      ?? month.groups.startIndex
    guard month.groups.indices.contains(gi) else { return }
    // The tombstone clears only once the row has a home: a restore with
    // nowhere to land (all groups gone) keeps delete-wins instead of
    // losing both the row and its tombstone.
    deletedCategoryIDs.removeValue(forKey: category.id)
    let at = min(max(index, 0), month.groups[gi].categories.count)
    month.groups[gi].categories.insert(category, at: at)
    touchStructure()
  }

  /// Move a category within/across groups (drag reorder). Unknown ids or
  /// groups are a no-op; the index clamps. Cross-group moves keep every
  /// field (spent/fund flags ride the id). Same-spot moves skip the write
  /// (mirrors `moveGroup` — no write, no LWW bump).
  public func moveCategory(id: UUID, toGroup groupID: UUID, at index: Int) {
    guard !isClosed else { return }
    guard let (fromGI, fromCI) = locateCategory(id: id),
      let toGI = month.groups.firstIndex(where: { $0.id == groupID })
    else { return }
    if fromGI == toGI {
      // Same group: clamp against the live count (removal shifts nothing
      // here — the count is final) and no-op when already there. Clamping
      // before comparing also keeps an out-of-range index from trapping
      // `insert(at:)` below.
      let at = min(max(index, 0), month.groups[toGI].categories.count - 1)
      guard fromCI != at else { return }
      let moving = month.groups[fromGI].categories.remove(at: fromCI)
      let insertAt = min(at, month.groups[toGI].categories.count)
      month.groups[toGI].categories.insert(moving, at: insertAt)
    } else {
      let moving = month.groups[fromGI].categories.remove(at: fromCI)
      let at = min(max(index, 0), month.groups[toGI].categories.count)
      month.groups[toGI].categories.insert(moving, at: at)
    }
    touchStructure()
  }

  /// Locate a category: (group index, category index).
  private func locateCategory(id: UUID) -> (Int, Int)? {
    for (gi, group) in month.groups.enumerated() {
      if let ci = group.categories.firstIndex(where: { $0.id == id }) {
        return (gi, ci)
      }
    }
    return nil
  }

  // MARK: - Mutations (offline-first: persist + enqueue)

  public func setPlannedIncome(_ cents: Int) {
    guard !isClosed else { return }
    month.plannedIncome = cents
    var writes: [(change: OutboxChange, monthKey: String)] = [(.income(cents), month.monthKey)]
    // Scalar months graduate to line items (plan 05): with no foreign live
    // rows the scalar becomes/updates the ONE canonical paycheck row
    // (deterministic id per month, so divergent offline scalars converge
    // LWW), announced alongside the scalar. Live line items own the number
    // — reconcile instead of overwriting them.
    let hasForeignLive = liveExpectations.contains(where: { $0.id != canonicalExpectationID })
    if !hasForeignLive {
      if cents > 0 {
        if upsertCanonicalExpectation(amount: cents, clock: Date()),
          let row = expectations.first(where: { $0.id == canonicalExpectationID })
        {
          writes.append((.incomeExpectation(row), month.monthKey))
        }
      } else if let idx = expectations.firstIndex(where: {
        $0.id == canonicalExpectationID && !$0.tombstone
      }) {
        // Clearing the scalar clears a lone canonical row (never touches
        // foreign rows, never resurrects other tombstones).
        expectations[idx].tombstone = true
        expectations[idx].updatedAt = max(Date(), expectations[idx].updatedAt.addingTimeInterval(0.001))
        writes.append((.incomeExpectation(expectations[idx]), month.monthKey))
      }
    }
    reconcileDerivedIncome()
    outbox.append(contentsOf: writes)
    persistSnapshot()
  }

  public func setPlanned(categoryID: UUID, cents: Int) {
    guard !isClosed else { return }
    mutateCategory(id: categoryID) { $0.planned = cents }
    // Planned edits ride the same LWW clock as structure (plan 11): a stale
    // whole-structure page must not clobber a newer planned amount.
    structureVersion = max(Date(), structureVersion.addingTimeInterval(0.001))
    save(enqueue: .plan(categoryID: categoryID, cents: cents))
  }

  /// Move planned money from one category to another (cover overspending).
  ///
  /// Defensive clamp (signature stays non-throwing; UI validates independently):
  /// `amount = max(0, min(cents, source.remaining, max(0, target.spent - target.planned)))`.
  /// Same-category or non-positive results are a no-op (nothing enqueued).
  public func coverOverspending(from sourceID: UUID, to targetID: UUID, cents: Int) {
    guard !isClosed else { return }
    guard sourceID != targetID, cents > 0 else { return }
    guard let source = findCategory(id: sourceID), let target = findCategory(id: targetID)
    else { return }
    let amount = max(0, min(cents, source.remaining, max(0, target.spent - target.planned)))
    guard amount > 0 else { return }
    mutateCategory(id: sourceID) { $0.planned -= amount }
    mutateCategory(id: targetID) { $0.planned += amount }
    structureVersion = max(Date(), structureVersion.addingTimeInterval(0.001))
    save(enqueue: .cover(from: sourceID, to: targetID, cents: amount))
  }

  public func addTransaction(_ tx: BudgetTransaction) {
    // amountCents is positive-outflow; ignore invalid negatives (UI validates separately).
    guard tx.amountCents >= 0 else { return }
    // Split invariant (plan 08): children sum to the parent, cap 20,
    // non-negative children; system rows (opening/transfer) never split.
    guard validatedSplits(tx.splits, amountCents: tx.amountCents) else { return }
    guard (tx.splits ?? []).isEmpty || (!tx.isOpeningBalance && tx.transferID == nil) else {
      return
    }
    var next = tx
    // Canonicalize the payee (plan 03): resolve-or-create the row, link the
    // id, fill the default category when the sheet picked none. New rows
    // enqueue as household-scoped sidecars ("" scope) alongside the
    // month-scoped transaction write — one snapshot + one household write.
    let sidecars = preparePayeeLink(for: &next, fillCategory: true, clock: Date())
    // Parent category forced nil when split (plan 08): AFTER payee fill, so
    // a payee default can never reattach a category to a split parent.
    if next.isSplit { next.categoryID = nil }
    if next.splits?.isEmpty == true { next.splits = nil }
    // No store-level account backfill (plan 04): `nil` is a deliberate
    // "unassigned" (remote legacy rows keep it, and the sheet's explicit
    // "No account" choice must survive). New-entry defaulting (last-used
    // open account) is the entry UI's job via `defaultAccountID()`.
    transactions.append(next)
    bumpSpent(for: next, sign: +1)
    indexUpsert(next)
    if sidecars.isEmpty {
      save(enqueue: .transaction(next))
    } else {
      outbox.append(
        contentsOf: sidecars.map { ($0, "") } + [(.transaction(next), month.monthKey)])
      savePayeeLedger()
      persistSnapshot()
    }
  }

  /// Split gate (plan 08 §3): `nil`/empty = unsplit (valid); otherwise at
  /// most 20 children (`SplitTransactionError`-style cap), non-negative
  /// amounts, Σ children == parent amount exactly. Never silent corruption:
  /// violations refuse the whole mutation (no-op, nothing enqueued).
  private func validatedSplits(_ splits: [TransactionSplit]?, amountCents: Int) -> Bool {
    guard let splits, !splits.isEmpty else { return true }
    guard splits.count <= 20 else { return false }
    guard splits.allSatisfy({ $0.amountCents >= 0 }) else { return false }
    return splits.reduce(0, { $0 + $1.amountCents }) == amountCents
  }

  /// Replace the transaction with `tx.id`, adjusting category `spent` by the
  /// old→new delta (split parents fan out per child; both legs guard missing
  /// categories, like `addTransaction`).
  /// Unknown ids, negative amounts, and split-invariant violations are a
  /// no-op. Bumps `updatedAt` so the edit wins LWW against concurrent remote
  /// versions, and enqueues the full row (plan 01: check-number edits ride
  /// the existing transaction envelope).
  ///
  /// Rows never move month files here (plan 08 §3): a date edit changing
  /// months keeps the row in its file and adjusts spent in-month only — the
  /// entry UI clamps dates to the open month, and cross-month moves are
  /// plan 10's lane. Whole-row LWW keeps concurrent edit/split races
  /// atomic: one winner, never a half-split.
  ///
  /// Opening-balance rows (cubic PR #11) are ledger baselines, never spend:
  /// `isOpeningBalance`, `amountCents`, and `categoryID` (forced nil) are
  /// preserved from the stored row, so editing the visible opening row can
  /// never corrupt totals or the derived balance. Transfer legs (cubic
  /// PR #11) move atomically: linkage pointers and the leg's own account
  /// come from the stored row (a caller cannot detach or re-point a leg), and
  /// the partner leg mirrors date/payee/note/check/amount-magnitude in the
  /// same write with both rows enqueued. System rows never carry splits.
  public func updateTransaction(_ tx: BudgetTransaction) {
    guard let idx = transactions.firstIndex(where: { $0.id == tx.id }) else { return }
    let old = transactions[idx]
    guard tx.amountCents >= 0 || tx.transferID != nil || old.transferID != nil else { return }
    guard validatedSplits(tx.splits, amountCents: tx.amountCents) else { return }
    bumpSpent(for: old, sign: -1)
    var next = tx
    // Monotonic local clock: wall-clock time can tie (or, on clock
    // adjustments, precede) the stored stamp, which would lose the strict
    // LWW comparison downstream and discard a valid edit. Always advance.
    next.updatedAt = max(Date(), old.updatedAt.addingTimeInterval(0.001))
    // Re-canonicalize when the payee text changed (plan 03); never override
    // an explicitly chosen category on edit (the sheet fills at pick time).
    let sidecars = preparePayeeLink(for: &next, fillCategory: false, clock: next.updatedAt)
    if old.isOpeningBalance {
      next.isOpeningBalance = true
      next.amountCents = old.amountCents
      next.accountID = old.accountID
      next.transferID = nil
      next.transferAccountID = nil
      next.categoryID = nil
      next.splits = nil
    } else if old.transferID != nil {
      // Transfer legs carry no category (plan 04/08): movement, not spend.
      // Legs never split (the pair is the atomic unit).
      next.transferID = old.transferID
      next.transferAccountID = old.transferAccountID
      next.accountID = old.accountID
      next.isOpeningBalance = false
      next.categoryID = nil
      next.splits = nil
    } else {
      // Ordinary rows: an edit can never fabricate transfer linkage (cubic
      // PR #11) — pairs are born whole in `createTransfer`, so a foreign
      // `transferID` on an edit is stale/malicious input, not a new leg.
      next.transferID = nil
      next.transferAccountID = nil
      // Split parents never carry a category (plan 08 fan-out owns spend).
      if next.isSplit { next.categoryID = nil }
      if next.splits?.isEmpty == true { next.splits = nil }
    }
    transactions[idx] = next
    bumpSpent(for: next, sign: +1)
    indexUpsert(next)
    var writes: [(change: OutboxChange, monthKey: String)] = [(.transaction(next), month.monthKey)]
    // Mirror the partner leg so the pair stays equal-magnitude opposite-sign
    // with matching descriptors. `cleared` is per-statement state and does
    // NOT propagate; linkage/account pointers are the partner's own.
    if old.transferID != nil, let partnerID = old.transferID,
      let pIdx = transactions.firstIndex(where: { $0.id == partnerID })
    {
      var partner = transactions[pIdx]
      partner.date = next.date
      partner.payee = next.payee
      partner.note = next.note
      partner.checkNumber = next.checkNumber
      partner.amountCents = -next.amountCents
      partner.categoryID = nil
      partner.updatedAt = max(Date(), partner.updatedAt.addingTimeInterval(0.001))
      transactions[pIdx] = partner
      indexUpsert(partner)
      writes.append((.transaction(partner), month.monthKey))
    }
    if sidecars.isEmpty {
      outbox.append(contentsOf: writes)
      persistSnapshot()
    } else {
      outbox.append(
        contentsOf: sidecars.map { ($0, "") } + writes)
      savePayeeLedger()
      persistSnapshot()
    }
  }

  /// Fold one row into its category (spent rule, plan 04/08): transfers never
  /// bump (movement, not spend) and opening-balance markers never bump (the
  /// starting balance is the baseline, not spend). Split parents fan out
  /// per child category (plan 08 §3.2) instead of bumping the parent row.
  /// Unknown categories no-op, like the original `addTransaction` inline
  /// logic this replaces.
  private func bumpSpent(for tx: BudgetTransaction, sign: Int) {
    guard tx.transferID == nil, !tx.isOpeningBalance else { return }
    if let splits = tx.splits, !splits.isEmpty {
      for child in splits {
        if let categoryID = child.categoryID {
          mutateCategory(id: categoryID) { $0.spent += sign * child.amountCents }
        }
      }
      return
    }
    if let categoryID = tx.categoryID {
      mutateCategory(id: categoryID) { $0.spent += sign * tx.amountCents }
    }
  }

  /// Set (or clear) a transaction's split children (plan 08 phase 2):
  /// `nil`/empty unsplits (the row keeps `categoryID == nil` — recategorize
  /// via edit). Unknown ids, trashed rows, opening rows, and transfer legs
  /// are a no-op; sum/cap/sign violations are a no-op (nothing enqueued).
  /// Spent re-fans-out by old→new delta; the whole row enqueues as one
  /// `transaction` envelope (atomic by construction). Returns whether the
  /// row changed.
  @discardableResult
  public func setTransactionSplits(id: UUID, splits: [TransactionSplit]?) -> Bool {
    guard let idx = transactions.firstIndex(where: { $0.id == id }) else { return false }
    let old = transactions[idx]
    guard old.deletedAt == nil, !old.isOpeningBalance, old.transferID == nil else {
      return false
    }
    let norm = splits?.isEmpty == true ? nil : splits
    guard validatedSplits(norm, amountCents: old.amountCents) else { return false }
    guard old.splits != norm else { return false }
    bumpSpent(for: old, sign: -1)
    var next = old
    next.splits = norm
    // Split parents never carry a category; unsplit rows keep whatever the
    // split left behind (nil — recategorize via edit).
    if next.isSplit { next.categoryID = nil }
    next.updatedAt = max(Date(), old.updatedAt.addingTimeInterval(0.001))
    transactions[idx] = next
    bumpSpent(for: next, sign: +1)
    indexUpsert(next)
    save(enqueue: .transaction(next))
    return true
  }

  // MARK: - Local query engine (plan 09)

  /// Household payee-ledger generation. Bumped whenever payee/alias rows
  /// mutate (local edits, merges, remote batches): resolved display names
  /// feed index tokens, so `runQuery` rebuilds when the index generation
  /// lags. Alias evaluation order itself never affects existing rows.
  private var payeeLedgerVersion: UInt64 = 0
  /// Value-only generation (plan 09): favorite/default-category edits change
  /// no resolution, so they skip the ledger version (no alias-cache or
  /// index rebuild) — but the query lookup's favorites table must still
  /// refresh. Bumped only here.
  private var payeeValuesVersion: UInt64 = 0
  private var indexedPayeeVersion: UInt64 = 0

  /// Cached query lookup base tables (plan 09 perf): id-keyed payees +
  /// favorites, rebuilt only when the payee ledger generation advances —
  /// never per keystroke. The per-run resolved cache stays per-run.
  /// Sentinel start (see `aliasLookupVersion`): disk-loaded rows predate
  /// any bump, so the first query must always build.
  private var cachedQueryLookup = TransactionQueryEngine.Lookup(payees: [])
  private var cachedQueryLookupLedgerVersion: UInt64 = .max
  private var cachedQueryLookupValuesVersion: UInt64 = .max

  /// Cached id→row map for the indexed query path (never rebuilt per
  /// keystroke — only when the snapshot content moves, tracked via the
  /// search-index + payee-ledger versions). Same sentinel rule: the first
  /// query always builds.
  private var cachedTxByID: [UUID: BudgetTransaction] = [:]
  private var cachedTxByIDIndexVersion: UInt64 = .max
  private var cachedTxByIDPayeeVersion: UInt64 = .max

  private func currentQueryLookup() -> TransactionQueryEngine.Lookup {
    if cachedQueryLookupLedgerVersion != payeeLedgerVersion
      || cachedQueryLookupValuesVersion != payeeValuesVersion
    {
      cachedQueryLookup = TransactionQueryEngine.Lookup(payees: payees)
      cachedQueryLookupLedgerVersion = payeeLedgerVersion
      cachedQueryLookupValuesVersion = payeeValuesVersion
    }
    return cachedQueryLookup
  }

  private func bumpPayeeLedgerVersion() { payeeLedgerVersion &+= 1 }

  /// Full index rebuild over the snapshot (load + drift recovery).
  private func rebuildSearchIndex() {
    searchIndex.rebuild(transactions: transactions, payees: payees)
    indexedPayeeVersion = payeeLedgerVersion
    searchIndexVersion &+= 1
  }

  /// Display name after merge-forwarding (same rule the engine queries by).
  /// Display name after merge-forwarding (same rule as `payee(id:)` and the
  /// engine: the resolved row's spelling). Dict-backed — safe per row in
  /// batch/index paths, unlike the engine's linear resolver. Values read
  /// through indices, so unbumped edits (favorite/default) never stale it.
  private func indexedPayeeName(for tx: BudgetTransaction) -> String {
    guard let pid = tx.payeeID else { return tx.payee }
    let table = cachedAliasLookup().all
    var seen: Set<UUID> = []
    var current: UUID? = pid
    while let id = current, seen.insert(id).inserted {
      guard let i = table[id], i < payees.count else { return tx.payee }
      let row = payees[i]
      if !row.tombstone { return row.name }
      current = row.mergedInto
    }
    if let i = table[pid], i < payees.count { return payees[i].name }
    return tx.payee
  }

  private func indexUpsert(_ tx: BudgetTransaction) {
    searchIndex.upsert(tx, payeeName: indexedPayeeName(for: tx))
    searchIndexVersion &+= 1
  }

  private func indexRemove(id: UUID) {
    searchIndex.remove(id: id)
    searchIndexVersion &+= 1
  }

  private func indexNoteApplied(change: OutboxChange) {
    switch change {
    case .transaction(let tx):
      indexUpsert(tx)
    case .deleteTransaction(let id, _):
      indexRemove(id: id)
    default:
      break
    }
  }

  private func ensureSearchIndexFresh() {
    if indexedPayeeVersion != payeeLedgerVersion
      || searchIndex.rowCount != transactions.count
    {
      rebuildSearchIndex()
    }
  }

  /// Run a query against this month's snapshot (tombstone + merge-forwarding
  /// applied before filtering; index reused across keystrokes, rebuilt on
  /// snapshot apply).
  ///
  /// `includeExclusionReasons` gates the empty-state reason computation (up
  /// to 8 extra scope scans): the list passes false per keystroke and
  /// re-queries with true only when the result is empty and the empty state
  /// displays. The id→row map for the indexed path is cached across
  /// keystrokes and rebuilt only when the snapshot content moves.
  public func runQuery(
    _ query: TransactionQuery, now: Date = Date(), calendar: Calendar = .current,
    includeExclusionReasons: Bool = true
  ) -> TransactionQueryResult {
    ensureSearchIndexFresh()
    if cachedTxByIDIndexVersion != searchIndexVersion
      || cachedTxByIDPayeeVersion != payeeLedgerVersion
    {
      cachedTxByID = Dictionary(
        transactions.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
      cachedTxByIDIndexVersion = searchIndexVersion
      cachedTxByIDPayeeVersion = payeeLedgerVersion
    }
    let context = TransactionQueryContext(
      transactions: transactions, payees: payees, month: month,
      accounts: accounts, tombstones: tombstones, now: now, calendar: calendar)
    return TransactionQueryEngine.run(
      query: query, context: context, index: searchIndex,
      baseLookup: currentQueryLookup(),
      includeExclusionReasons: includeExclusionReasons,
      txByID: cachedTxByID)
  }

  // MARK: - Cleared lifecycle + trash (plan 02)

  /// Alive (non-trashed) transactions — the register's working set.
  public var aliveTransactions: [BudgetTransaction] {
    transactions.filter(\.isAlive)
  }

  /// Alive but uncleared: entered, not yet confirmed against the statement.
  public var pendingTransactions: [BudgetTransaction] {
    transactions.filter(\.isPending)
  }

  /// Trashed (restorable) transactions, most-recently-trashed first.
  public var trashedTransactions: [BudgetTransaction] {
    transactions.filter { !isAlive($0) }
      .sorted(by: { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) })
  }

  private func isAlive(_ tx: BudgetTransaction) -> Bool { tx.deletedAt == nil }

  /// Register header totals over ALIVE transactions only (trash lives on its
  /// own screen). Spent accounting is historical: trashing never refunds
  /// `spent`, so flags cannot move any budget total.
  public var clearedTotal: Int {
    aliveTransactions.filter(\.cleared).reduce(0) { $0 + $1.amountCents }
  }

  public var unclearedTotal: Int {
    aliveTransactions.filter { !$0.cleared }.reduce(0) { $0 + $1.amountCents }
  }

  /// Transactions with an unsent `.transaction` envelope in the outbox
  /// (plan 12 §3.1): per-row pending-upload dots surface sync state without
  /// blocking. Tombstone-only rows (`.deleteTransaction`) are not included.
  public var pendingUploadTransactionIDs: Set<UUID> {
    Set(
      outbox.pending.compactMap { change in
        if case .transaction(let tx) = change { return tx.id }
        return nil
      })
  }

  /// Mark a transaction cleared/uncleared. Unknown ids are a no-op. The
  /// stamp is monotonic (never ties or steps back — see `updateTransaction`).
  public func setCleared(id: UUID, cleared: Bool) {
    guard let idx = transactions.firstIndex(where: { $0.id == id }) else { return }
    guard transactions[idx].cleared != cleared else { return }
    var next = transactions[idx]
    next.cleared = cleared
    next.updatedAt = max(Date(), next.updatedAt.addingTimeInterval(0.001))
    transactions[idx] = next
    indexUpsert(next)
    save(enqueue: .transaction(next))
  }

  /// Move a transaction to the trash (restorable; syncs as a field edit).
  /// Already-trashed or unknown ids are a no-op. Trash-time doubles as the
  /// mutation clock and advances monotonically (see `updateTransaction`).
  ///
  /// Folded spend stays historical (never unbumped): the Budget summary
  /// keeps it, while the Insights pace curve excludes trashed rows — the
  /// third documented divergence (`curve.last + trashedSpend ==
  /// summarySpent`, see `Insights.swift`).
  ///
  /// Transfer pairs trash atomically (cubic PR #11): trashing one leg trashes
  /// the partner in the same write, so `emptyTrash`/expunge can never strand
  /// half a transfer.
  public func trashTransaction(id: UUID) {
    guard let idx = transactions.firstIndex(where: { $0.id == id }) else { return }
    var targets = [idx]
    if let partnerID = transactions[idx].transferID,
      let pIdx = transactions.firstIndex(where: { $0.id == partnerID }), pIdx != idx
    {
      targets.append(pIdx)
    }
    var writes: [(change: OutboxChange, monthKey: String)] = []
    for i in targets {
      guard transactions[i].deletedAt == nil else { continue }
      var next = transactions[i]
      next.deletedAt = max(Date(), next.updatedAt.addingTimeInterval(0.001))
      next.updatedAt = next.deletedAt!
      transactions[i] = next
      indexUpsert(next)
      writes.append((.transaction(next), month.monthKey))
    }
    guard !writes.isEmpty else { return }
    outbox.append(contentsOf: writes)
    persistSnapshot()
  }

  /// Restore a trashed transaction. Unknown ids, alive rows, and expunged
  /// (tombstoned) ids are a no-op — expunged rows are gone for good.
  ///
  /// Transfer pairs restore atomically (cubic PR #11): restoring one leg
  /// restores a trashed partner in the same write.
  public func restoreTransaction(id: UUID) {
    guard let idx = transactions.firstIndex(where: { $0.id == id }) else { return }
    var targets = [idx]
    if let partnerID = transactions[idx].transferID,
      let pIdx = transactions.firstIndex(where: { $0.id == partnerID }), pIdx != idx
    {
      targets.append(pIdx)
    }
    var writes: [(change: OutboxChange, monthKey: String)] = []
    for i in targets {
      guard transactions[i].deletedAt != nil else { continue }
      var next = transactions[i]
      next.deletedAt = nil
      next.updatedAt = max(Date(), next.updatedAt.addingTimeInterval(0.001))
      transactions[i] = next
      indexUpsert(next)
      writes.append((.transaction(next), month.monthKey))
    }
    guard !writes.isEmpty else { return }
    outbox.append(contentsOf: writes)
    persistSnapshot()
  }

  /// Trash many (plan 08 phase 4 — the multi-select contract): skips unknown
  /// and already-trashed ids; transfer legs drag their partners (same
  /// atomicity as the singular path). Writes go out in 200-row chunks
  /// (plan 09 bulk contract: one outbox batch per chunk, one snapshot write
  /// for the whole call). Returns how many rows moved.
  @discardableResult
  public func trashTransactions(ids: [UUID]) -> Int {
    bulkTrashRestore(ids: ids, trash: true)
  }

  /// Restore many (plan 08 phase 4): skips unknown, alive, and expunged ids;
  /// transfer legs restore their trashed partners. Chunked like the trash
  /// path (one outbox batch per 200-row chunk, one snapshot write total).
  /// Returns how many rows moved.
  @discardableResult
  public func restoreTransactions(ids: [UUID]) -> Int {
    bulkTrashRestore(ids: ids, trash: false)
  }

  /// Shared chunked trash/restore worker (plan 09 bulk contract): resolves
  /// transfer partners, then applies in 200-row chunks with one outbox batch
  /// per chunk and a single snapshot write for the whole call.
  @discardableResult
  private func bulkTrashRestore(ids: [UUID], trash: Bool) -> Int {
    var txs = transactions
    var targets = Set<Int>()
    for id in ids {
      guard let idx = txs.firstIndex(where: { $0.id == id }) else { continue }
      targets.insert(idx)
      if let partnerID = txs[idx].transferID,
        let pIdx = txs.firstIndex(where: { $0.id == partnerID }), pIdx != idx
      {
        targets.insert(pIdx)
      }
    }
    let ordered = targets.sorted()
    var moved = 0
    for chunk in ordered.chunked(into: Self.bulkChunkSize) {
      var writes: [(change: OutboxChange, monthKey: String)] = []
      for i in chunk {
        if trash {
          guard txs[i].deletedAt == nil else { continue }
          var next = txs[i]
          next.deletedAt = max(Date(), next.updatedAt.addingTimeInterval(0.001))
          next.updatedAt = next.deletedAt!
          txs[i] = next
          indexUpsert(next)
          writes.append((.transaction(next), month.monthKey))
        } else {
          guard txs[i].deletedAt != nil else { continue }
          var next = txs[i]
          next.deletedAt = nil
          next.updatedAt = max(Date(), next.updatedAt.addingTimeInterval(0.001))
          txs[i] = next
          indexUpsert(next)
          writes.append((.transaction(next), month.monthKey))
        }
      }
      guard !writes.isEmpty else { continue }
      outbox.append(contentsOf: writes)
      moved += writes.count
    }
    transactions = txs
    if moved > 0 { persistSnapshot() }
    return moved
  }

  // MARK: - Bulk edits (plan 09 phase 3)

  /// Max rows per bulk write chunk: one outbox batch + one snapshot write
  /// per chunk, so a 10k-row select-all never builds a giant batch.
  public static let bulkChunkSize = 200

  /// Bulk delete (trash) with undo. `BulkUndo.restoreIDs` holds exactly the
  /// rows this call trashed — including transfer partners dragged in by the
  /// trash path — so undo restores everything the call moved.
  @discardableResult
  public func bulkDelete(ids: [UUID]) -> BulkUndo {
    let aliveBefore = Set(transactions.filter { $0.deletedAt == nil }.map(\.id))
    let moved = trashTransactions(ids: ids)
    var undo = BulkUndo()
    // Diff the alive set (not the named ids): the trash path drags transfer
    // partners, and undoing only the named rows would strand trashed halves.
    undo.restoreIDs = Array(aliveBefore.subtracting(
      transactions.filter { $0.deletedAt == nil }.map(\.id)))
    undo.appliedCount = moved
    return undo
  }

  /// Bulk restore with undo (inverse of `bulkDelete`).
  @discardableResult
  public func bulkRestore(ids: [UUID]) -> BulkUndo {
    let trashedBefore = Set(transactions.filter { $0.deletedAt != nil }.map(\.id))
    let moved = restoreTransactions(ids: ids)
    var undo = BulkUndo()
    // Diff the trashed set (see `bulkDelete`): dragged partners restore
    // alongside, so undo must re-trash everything the call moved.
    undo.trashIDs = Array(trashedBefore.subtracting(
      transactions.filter { $0.deletedAt != nil }.map(\.id)))
    undo.appliedCount = moved
    return undo
  }

  /// Bulk clear/unclear over alive rows: skips unknown, trashed, and
  /// already-matching rows. Chunked at 200. Returns undo with prior flags.
  @discardableResult
  public func bulkSetCleared(ids: [UUID], cleared: Bool) -> BulkUndo {
    var undo = BulkUndo()
    var txs = transactions
    var targets: [Int] = []
    for id in ids {
      guard let idx = txs.firstIndex(where: { $0.id == id }),
        txs[idx].deletedAt == nil,
        txs[idx].cleared != cleared
      else { continue }
      targets.append(idx)
    }
    for chunk in targets.chunked(into: Self.bulkChunkSize) {
      var writes: [(change: OutboxChange, monthKey: String)] = []
      for idx in chunk {
        undo.cleared[txs[idx].id] = txs[idx].cleared
        txs[idx].cleared = cleared
        txs[idx].updatedAt = max(
          Date(), txs[idx].updatedAt.addingTimeInterval(0.001))
        indexUpsert(txs[idx])
        writes.append((.transaction(txs[idx]), month.monthKey))
      }
      outbox.append(contentsOf: writes)
    }
    transactions = txs
    if !undo.cleared.isEmpty { persistSnapshot() }
    undo.appliedCount = undo.cleared.count
    return undo
  }

  /// Bulk recategorize ordinary rows: skips unknown/trashed rows, split
  /// parents (their category is forced nil — fan-out owns spend), opening
  /// markers, and transfer legs (movement, never spend). An unknown target
  /// (unless `nil` = unassigned) refuses the whole call. Chunked at 200.
  @discardableResult
  public func bulkRecategorize(ids: [UUID], categoryID: UUID?) -> BulkUndo {
    var undo = BulkUndo()
    if let categoryID, findCategory(id: categoryID) == nil { return undo }
    var txs = transactions
    var targets: [Int] = []
    for id in ids {
      guard let idx = txs.firstIndex(where: { $0.id == id }) else { continue }
      let tx = txs[idx]
      guard tx.deletedAt == nil, !tx.isSplit, !tx.isOpeningBalance,
        tx.transferID == nil, tx.categoryID != categoryID
      else { continue }
      targets.append(idx)
    }
    for chunk in targets.chunked(into: Self.bulkChunkSize) {
      var writes: [(change: OutboxChange, monthKey: String)] = []
      for idx in chunk {
        undo.categories[txs[idx].id] = txs[idx].categoryID
        bumpSpent(for: txs[idx], sign: -1)
        txs[idx].categoryID = categoryID
        txs[idx].updatedAt = max(
          Date(), txs[idx].updatedAt.addingTimeInterval(0.001))
        bumpSpent(for: txs[idx], sign: +1)
        indexUpsert(txs[idx])
        writes.append((.transaction(txs[idx]), month.monthKey))
      }
      outbox.append(contentsOf: writes)
    }
    transactions = txs
    if !undo.categories.isEmpty { persistSnapshot() }
    undo.appliedCount = undo.categories.count
    return undo
  }

  /// Bulk reassign rows to another account: skips unknown/trashed rows,
  /// opening markers (the opening balance IS the account baseline), and
  /// transfer legs (their accounts are the pair linkage). An unknown target
  /// (unless `nil` = unassigned) refuses the whole call. Chunked at 200.
  @discardableResult
  public func bulkReassignAccount(ids: [UUID], accountID: UUID?) -> BulkUndo {
    var undo = BulkUndo()
    if let accountID, account(id: accountID) == nil { return undo }
    var txs = transactions
    var targets: [Int] = []
    for id in ids {
      guard let idx = txs.firstIndex(where: { $0.id == id }) else { continue }
      let tx = txs[idx]
      guard tx.deletedAt == nil, !tx.isOpeningBalance, tx.transferID == nil,
        tx.accountID != accountID
      else { continue }
      targets.append(idx)
    }
    for chunk in targets.chunked(into: Self.bulkChunkSize) {
      var writes: [(change: OutboxChange, monthKey: String)] = []
      for idx in chunk {
        undo.accounts[txs[idx].id] = txs[idx].accountID
        txs[idx].accountID = accountID
        txs[idx].updatedAt = max(
          Date(), txs[idx].updatedAt.addingTimeInterval(0.001))
        indexUpsert(txs[idx])
        writes.append((.transaction(txs[idx]), month.monthKey))
      }
      outbox.append(contentsOf: writes)
    }
    transactions = txs
    if !undo.accounts.isEmpty { persistSnapshot() }
    undo.appliedCount = undo.accounts.count
    return undo
  }

  /// Apply the inverse of one bulk edit as chunked multi-batch writes (each
  /// dimension walks its undo map in 200-row chunks with one outbox batch
  /// per chunk; the snapshot persists once at the end). Returns how many
  /// rows were restored.
  @discardableResult
  public func applyBulkUndo(_ undo: BulkUndo) -> Int {
    var restored = 0
    if !undo.restoreIDs.isEmpty {
      restored += restoreTransactions(ids: undo.restoreIDs)
    }
    if !undo.trashIDs.isEmpty {
      restored += trashTransactions(ids: undo.trashIDs)
    }
    // Local working copy (see `synthesizeMissingPayees`): one CoW copy for
    // the flag/category/account lanes; each lane persists the snapshot when
    // it mutates rows (the restore/trash lanes above persist their own).
    // Outbox writes stay chunked at 200 rows per batch throughout.
    var txs = transactions
    var touched = false
    if !undo.cleared.isEmpty {
      for chunk in Array(undo.cleared.keys).chunked(into: Self.bulkChunkSize) {
        var writes: [(change: OutboxChange, monthKey: String)] = []
        for id in chunk {
          guard let idx = txs.firstIndex(where: { $0.id == id }),
            txs[idx].deletedAt == nil,
            let before = undo.cleared[id],
            txs[idx].cleared != before
          else { continue }
          txs[idx].cleared = before
          txs[idx].updatedAt = max(
            Date(), txs[idx].updatedAt.addingTimeInterval(0.001))
          indexUpsert(txs[idx])
          writes.append((.transaction(txs[idx]), month.monthKey))
        }
        guard !writes.isEmpty else { continue }
        outbox.append(contentsOf: writes)
        touched = true
        restored += writes.count
      }
    }
    if !undo.categories.isEmpty {
      for chunk in Array(undo.categories.keys).chunked(into: Self.bulkChunkSize) {
        var writes: [(change: OutboxChange, monthKey: String)] = []
        for id in chunk {
          guard let idx = txs.firstIndex(where: { $0.id == id }),
            txs[idx].deletedAt == nil,
            !txs[idx].isOpeningBalance,
            // Undo must never put a category on a split parent (recategorize
            // skips them — the fan-out owns spend, and a parent category
            // would double-count intent).
            !txs[idx].isSplit,
            txs[idx].transferID == nil
          else { continue }
          let before = undo.categories[id] ?? nil
          guard txs[idx].categoryID != before else { continue }
          bumpSpent(for: txs[idx], sign: -1)
          txs[idx].categoryID = before
          txs[idx].updatedAt = max(
            Date(), txs[idx].updatedAt.addingTimeInterval(0.001))
          bumpSpent(for: txs[idx], sign: +1)
          indexUpsert(txs[idx])
          writes.append((.transaction(txs[idx]), month.monthKey))
        }
        guard !writes.isEmpty else { continue }
        outbox.append(contentsOf: writes)
        touched = true
        restored += writes.count
      }
    }
    if !undo.accounts.isEmpty {
      for chunk in Array(undo.accounts.keys).chunked(into: Self.bulkChunkSize) {
        var writes: [(change: OutboxChange, monthKey: String)] = []
        for id in chunk {
          guard let idx = txs.firstIndex(where: { $0.id == id }),
            txs[idx].deletedAt == nil,
            !txs[idx].isOpeningBalance,
            txs[idx].transferID == nil
          else { continue }
          let before = undo.accounts[id] ?? nil
          guard txs[idx].accountID != before else { continue }
          txs[idx].accountID = before
          txs[idx].updatedAt = max(
            Date(), txs[idx].updatedAt.addingTimeInterval(0.001))
          indexUpsert(txs[idx])
          writes.append((.transaction(txs[idx]), month.monthKey))
        }
        guard !writes.isEmpty else { continue }
        outbox.append(contentsOf: writes)
        touched = true
        restored += writes.count
      }
    }
    if touched {
      // Assign back ONLY when the undo maps mutated rows: the restore/trash
      // paths above persist their own writes, and assigning back this
      // function's (now stale) working copy would clobber them.
      transactions = txs
      persistSnapshot()
    }
    return restored
  }

  /// Permanently remove every trashed transaction. Each removal enqueues a
  /// `.deleteTransaction` tombstone write (no-op when the trash is empty).
  /// One outbox batch + one snapshot write no matter the trash size.
  /// `spent` is historical and untouched — emptying the trash cannot move
  /// any budget total (documented divergence: the web register stops
  /// counting tombstoned rows, iOS keeps the historical spent; unassigned
  /// spend is preserved via `expungedUnassignedCents`).
  public func emptyTrash() {
    let trashed = transactions.filter { !isAlive($0) }
    guard !trashed.isEmpty else { return }
    let at = Date()
    for tx in trashed { _ = expunge(id: tx.id, at: at) }
    outbox.append(
      contentsOf: trashed.map { (.deleteTransaction(id: $0.id, at: at), month.monthKey) })
    persistSnapshot()
  }

  /// Drop the row for `id`, recording the tombstone and crediting any
  /// unassigned spend to the expunge ledger (its only source is the row).
  /// Opening-balance markers are never spend, and transfer legs are movement
  /// rather than spend (cubic PR #11) — neither credits the ledger, so a
  /// partially applied or malformed single leg can never inflate the summary.
  /// A transfer pair expunges as one unit: the partner leg cascades in the
  /// same call (terminates — the partner points back at the removed row).
  /// Returns true when state mutated (row removed and/or tombstone
  /// recorded). Shared by local `emptyTrash` and remote tombstone apply so
  /// both paths preserve historical totals identically.
  @discardableResult
  private func expunge(id: UUID, at: Date) -> Bool {
    var mutated = false
    if let idx = transactions.firstIndex(where: { $0.id == id }) {
      let tx = transactions[idx]
      let partnerID = tx.transferID
      if tx.categoryID == nil && !tx.isOpeningBalance && tx.transferID == nil {
        expungedUnassignedCents += tx.amountCents
      }
      transactions.remove(at: idx)
      indexRemove(id: id)
      mutated = true
      if let partnerID, partnerID != id,
        transactions.contains(where: { $0.id == partnerID })
      {
        mutated = expunge(id: partnerID, at: at) || mutated
      }
    }
    if tombstones[id].map({ at > $0 }) ?? true {
      tombstones[id] = at
      mutated = true
    }
    return mutated
  }

  // MARK: - Canonical payees (plan 03)

  /// Household payee ledger file: `household-payees.json` next to the monthly
  /// snapshots. Missing or corrupt files start empty (corrupt files move aside
  /// for forensics, mirroring the snapshot path).
  private var payeeLedgerURL: URL {
    directoryURL.appendingPathComponent("household-payees.json")
  }

  private struct PayeeLedger: Codable {
    var payees: [Payee]
    var aliases: [PayeeAlias]

    private enum CodingKeys: String, CodingKey { case payees, aliases }

    init(payees: [Payee] = [], aliases: [PayeeAlias] = []) {
      self.payees = payees
      self.aliases = aliases
    }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      payees = try c.decodeIfPresent([Payee].self, forKey: .payees) ?? []
      aliases = try c.decodeIfPresent([PayeeAlias].self, forKey: .aliases) ?? []
    }
  }

  private func loadPayeeLedger() {
    guard let data = try? Data(contentsOf: payeeLedgerURL) else { return }
    do {
      let ledger = try JSONDecoder().decode(PayeeLedger.self, from: data)
      payees = ledger.payees
      aliases = ledger.aliases
    } catch {
      lastLoadError =
        "Could not read \(payeeLedgerURL.lastPathComponent): \(error.localizedDescription)"
      moveAside(payeeLedgerURL)
    }
  }

  private func savePayeeLedger() {
    do {
      try savePayeeLedgerThrowing()
    } catch {
      // Offline-first: keep in-memory state, matching the snapshot path.
    }
  }

  /// Shared-file write with LWW merge (cubic PR #10): the ledger file is
  /// shared across month stores (and transient replay stores) in this
  /// directory. A stale in-memory copy must never clobber a peer's rows, so
  /// every write reloads the file first and keeps the newer row per id
  /// (strictly newer disk rows win; ties keep memory, preserving local
  /// intent — sync LWW converges the rest on exchange). Tombstones ride
  /// in-row, so the union is lossless.
  private func savePayeeLedgerThrowing() throws {
    var mergedPayees = payees
    var mergedAliases = aliases
    if let data = try? Data(contentsOf: payeeLedgerURL),
      let disk = try? JSONDecoder().decode(PayeeLedger.self, from: data)
    {
      var payeeIndex = Dictionary(
        uniqueKeysWithValues: mergedPayees.enumerated().map { ($1.id, $0) })
      for row in disk.payees {
        if let i = payeeIndex[row.id] {
          if row.updatedAt > mergedPayees[i].updatedAt { mergedPayees[i] = row }
        } else {
          payeeIndex[row.id] = mergedPayees.count
          mergedPayees.append(row)
        }
      }
      var aliasIndex = Dictionary(
        uniqueKeysWithValues: mergedAliases.enumerated().map { ($1.id, $0) })
      for row in disk.aliases {
        if let i = aliasIndex[row.id] {
          if row.updatedAt > mergedAliases[i].updatedAt { mergedAliases[i] = row }
        } else {
          aliasIndex[row.id] = mergedAliases.count
          mergedAliases.append(row)
        }
      }
      // A peer's newer disk rows change resolution: advance the generation
      // so alias caches and the search index rebuild (plan 09 freshness).
      // Pure local writes skip the bump — incremental index upserts stay.
      if mergedPayees != payees || mergedAliases != aliases {
        bumpPayeeLedgerVersion()
      }
    }
    payees = mergedPayees
    aliases = mergedAliases
    let data = try JSONEncoder().encode(PayeeLedger(payees: payees, aliases: aliases))
    try data.write(to: payeeLedgerURL, options: .atomic)
  }

  /// Live payee by id, following merge forwarding (plan 03 §4.2): a
  /// tombstoned row with `mergedInto` resolves to its winner, so rows in
  /// OTHER month files — which merges never rewrite — still land on the live
  /// payee through the shared ledger. Chains (A→B→C) resolve transitively;
  /// cycles fall back to the named row.
  public func payee(id: UUID) -> Payee? {
    var seen: Set<UUID> = []
    var current: UUID? = id
    while let pid = current, seen.insert(pid).inserted {
      guard let row = payees.first(where: { $0.id == pid }) else { return nil }
      if !row.tombstone { return row }
      current = row.mergedInto
    }
    return payees.first(where: { $0.id == id })
  }

  /// Autocomplete query (plan 03 §2): favorites first, then recency (latest
  /// transaction referencing the payee), then name. Empty queries list every
  /// live payee; tombstoned rows never suggest.
  public func autocompletePayees(_ query: String) -> [Payee] {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    var lastUsed: [UUID: Date] = [:]
    for tx in transactions {
      guard let pid = tx.payeeID else { continue }
      if let seen = lastUsed[pid] {
        if tx.date > seen { lastUsed[pid] = tx.date }
      } else {
        lastUsed[pid] = tx.date
      }
    }
    return payees.filter { p in
      guard !p.tombstone else { return false }
      return q.isEmpty || p.name.localizedCaseInsensitiveContains(q)
    }.sorted { a, b in
      if a.favorite != b.favorite { return a.favorite && !b.favorite }
      let da = lastUsed[a.id] ?? .distantPast
      let db = lastUsed[b.id] ?? .distantPast
      if da != db { return da > db }
      return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }
  }

  /// Ordered resolution (plan 03 §3): exact aliases first (case-insensitive),
  /// then `contains` aliases in `position` order. Tombstoned rows and aliases
  /// targeting tombstoned payees never win.
  public func matchPayee(raw: String) -> Payee? {
    let needle = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !needle.isEmpty else { return nil }
    let lookup = cachedAliasLookup()
    // Values read fresh through indices (never cached copies): favorite /
    // default-category edits don't bump the generation, but their values
    // must still read current.
    if let hitID = lookup.exact[needle.lowercased()],
      let i = lookup.live[hitID], !payees[i].tombstone
    {
      return payees[i]
    }
    // Folding edge-case fallback: `lowercased()` keys miss pairs that only
    // full case-folding equates. Linear scan preserves exact semantics —
    // against the cached index table, never a per-alias ledger scan.
    for alias in aliases where !alias.tombstone && alias.match == .exact {
      guard let i = lookup.live[alias.payeeID], !payees[i].tombstone else { continue }
      if alias.pattern.compare(needle, options: .caseInsensitive) == .orderedSame {
        return payees[i]
      }
    }
    for rule in lookup.contains {
      guard let i = lookup.live[rule.payeeID], !payees[i].tombstone else { continue }
      if needle.localizedCaseInsensitiveContains(rule.pattern) { return payees[i] }
    }
    return nil
  }

  /// Cached alias resolution tables (perf): live/all rows by INDEX into
  /// `payees` (never value copies — favorite/default edits read fresh
  /// without a rebuild), exact map (alias-array order, first wins),
  /// contains list (`position` order). Rebuilt lazily whenever the payee
  /// ledger generation advances, so entry/sync/batch paths share one build
  /// per generation instead of scanning per row. A rebuild is linear
  /// (hashed); the pre-cache code was quadratic per row (linear scan per
  /// alias). Tombstones recheck at use (belt-and-suspenders: every
  /// tombstone path bumps, so the check never fires).
  private struct AliasLookup {
    var live: [UUID: Int] = [:]
    /// All rows by index (tombstoned included): backs merge-forwarding
    /// walks without linear scans.
    var all: [UUID: Int] = [:]
    var exact: [String: UUID] = [:]
    var contains: [(pattern: String, payeeID: UUID)] = []
  }

  private var aliasLookupCache = AliasLookup()
  // Sentinel: the ledger loads pre-existing rows from disk (no mutation,
  // no version bump), so the first lookup must always build.
  private var aliasLookupVersion: UInt64 = .max

  private func cachedAliasLookup() -> AliasLookup {
    if aliasLookupVersion != payeeLedgerVersion {
      // Last-wins on (shouldn't-happen) duplicate ids: stored arrays keep
      // the one-row-per-id invariant, so this only fires on corrupt state —
      // never crash derived caches on it.
      var live: [UUID: Int] = [:]
      var all: [UUID: Int] = [:]
      for (i, row) in payees.enumerated() {
        if all[row.id] == nil { all[row.id] = i }
        if !row.tombstone, live[row.id] == nil { live[row.id] = i }
      }
      var lookup = AliasLookup()
      lookup.live = live
      lookup.all = all
      for alias in aliases where !alias.tombstone && alias.match == .exact {
        guard live[alias.payeeID] != nil else { continue }
        if lookup.exact[alias.pattern.lowercased()] == nil {
          lookup.exact[alias.pattern.lowercased()] = alias.payeeID
        }
      }
      lookup.contains = aliases
        .filter { !$0.tombstone && $0.match == .contains && !$0.pattern.isEmpty }
        .sorted { $0.position < $1.position }
        .map { ($0.pattern, $0.payeeID) }
      aliasLookupCache = lookup
      aliasLookupVersion = payeeLedgerVersion
    }
    return aliasLookupCache
  }

  /// Resolve-or-create (plan 03 §3): a hit returns the canonical row with no
  /// side effects; a miss creates the payee plus an exact alias for the typed
  /// text. Ids are deterministic on the lowercased name, so two offline
  /// devices synthesize the SAME row without sync traffic (see
  /// `DeterministicID`); the `clock` stamps creation (`.distantPast` for
  /// silent synthesis so any real edit wins LWW, `now` for explicit entry).
  /// Returns the row plus any outbox sidecars (empty for silent synthesis).
  @discardableResult
  private func resolvePayee(raw: String, clock: Date, silent: Bool) -> (Payee, [OutboxChange]) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if let hit = matchPayee(raw: trimmed) { return (hit, []) }
    let id = DeterministicID.uuid(domain: "payee", key: trimmed.lowercased())
    let aliasID = DeterministicID.uuid(domain: "payee-alias", key: "\(id.uuidString):exact")
    var sidecars: [OutboxChange] = []
    // Existence via the cached table (O(1)); the linear index scan runs
    // only on the rare explicit-resurrection path.
    if cachedAliasLookup().all[id] == nil {
      let row = Payee(id: id, name: trimmed, updatedAt: clock)
      payees.append(row)
      sidecars.append(.payee(row))
    } else if let idx = payees.firstIndex(where: { $0.id == id }), !silent,
      payees[idx].tombstone
    {
      // Resurrect a tombstoned row explicitly (merge undo path reuses
      // `restorePayee`; silent synthesis meeting a tombstone keeps the
      // tombstone — history stays deleted).
      // Monotonic clock (see `setPayeeFavorite`).
      payees[idx].tombstone = false
      payees[idx].name = trimmed
      payees[idx].updatedAt = max(clock, payees[idx].updatedAt.addingTimeInterval(0.001))
      sidecars.append(.payee(payees[idx]))
    }
    if aliases.firstIndex(where: { $0.id == aliasID }) == nil {
      let alias = PayeeAlias(
        id: aliasID, payeeID: id, pattern: trimmed, match: .exact, position: 0,
        updatedAt: clock)
      aliases.append(alias)
      sidecars.append(.payeeAlias(alias))
    }
    // No persistence here: callers batch the ledger write with their
    // snapshot write (single write per mutation, matching `save(enqueue:)`).
    if !sidecars.isEmpty { bumpPayeeLedgerVersion() }
    return (payees.first(where: { $0.id == id })!, silent ? [] : sidecars)
  }

  /// Link `tx` to its canonical payee (plan 03 §3): resolve-or-create from the
  /// entered/imported text, stamp the link, keep the canonical display
  /// spelling, and fill the default category when asked and the sheet picked
  /// none. System rows (opening markers, transfer legs) never link — their
  /// display strings are ledger-generated, not merchants, and both sides
  /// apply this same rule so convergence needs no traffic. The resolution
  /// key is the CURRENT display text (falling back to `importedName` when it
  /// is blank): a link survives only while the text still names it, so
  /// rename-by-edit drops the stale link and resolves fresh instead of
  /// silently reverting. `importedName` tracks the latest entered/imported
  /// text for audit. Returns household sidecars (empty for silent synthesis).
  @discardableResult
  private func preparePayeeLink(
    for tx: inout BudgetTransaction, fillCategory: Bool, clock: Date, silent: Bool = false
  ) -> [OutboxChange] {
    guard !tx.isOpeningBalance, tx.transferID == nil else { return [] }
    let display = tx.payee.trimmingCharacters(in: .whitespacesAndNewlines)
    let raw = display.isEmpty
      ? (tx.importedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      : display
    guard !raw.isEmpty else { return [] }
    if let pid = tx.payeeID, let linked = payee(id: pid), linked.name == raw {
      tx.payee = linked.name
      if fillCategory, tx.categoryID == nil,
        let fill = linked.defaultCategoryID, findCategory(id: fill) != nil
      {
        tx.categoryID = fill
      }
      return []
    }
    tx.payeeID = nil
    let (row, sidecars) = resolvePayee(raw: raw, clock: clock, silent: silent)
    tx.payeeID = row.id
    tx.payee = row.name
    tx.importedName = raw
    if fillCategory, tx.categoryID == nil,
      let fill = row.defaultCategoryID, findCategory(id: fill) != nil
    {
      tx.categoryID = fill
    }
    return sidecars
  }

  /// Synthesize rows for legacy strings (plan 03 §4.1): every transaction
  /// with an empty link resolves silently (deterministic, no enqueue).
  /// Batched: one exact-pattern map + one ordered contains list serve all
  /// rows, so a 10k-row first open stays linear instead of quadratic.
  /// Resolution semantics match `matchPayee`/`resolvePayee` exactly (exact
  /// aliases in array order with a linear fallback for folding edge cases,
  /// then `contains` in `position` order, then deterministic creation —
  /// tombstoned deterministic rows stay tombstoned under silent synthesis).
  /// Returns true when state mutated (caller persists).
  @discardableResult
  private func synthesizeMissingPayees() -> Bool {
    var mutated = false
    // Last-wins on (shouldn't-happen) duplicate ids: stored arrays keep
    // the one-row-per-id invariant, so this only fires on corrupt state —
    // never crash derived caches on it.
    var live = Dictionary(
      payees.filter { !$0.tombstone }.map { ($0.id, $0) },
      uniquingKeysWith: { _, new in new })
    var exact: [String: UUID] = [:]
    for alias in aliases where !alias.tombstone && alias.match == .exact {
      guard live[alias.payeeID] != nil else { continue }
      exact[alias.pattern.lowercased()] = exact[alias.pattern.lowercased()] ?? alias.payeeID
    }
    let containsRules = aliases
      .filter { !$0.tombstone && $0.match == .contains && !$0.pattern.isEmpty }
      .sorted { $0.position < $1.position }
    var byID = Dictionary(payees.map { ($0.id, $0) },
        uniquingKeysWith: { _, new in new })
    var createdPayees: [Payee] = []
    var aliasIDs = Set(aliases.map(\.id))
    var createdAliases: [PayeeAlias] = []
    // Local working copy: element-wise mutation of the stored array would
    // trip copy-on-write on EVERY row (the snapshot buffer is shared), so
    // mutate locally and assign back once — one copy total, not N.
    var txs = transactions
    for i in txs.indices {
      guard txs[i].payeeID == nil else { continue }
      let tx = txs[i]
      let raw = (tx.payee.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? (tx.importedName ?? "") : tx.payee)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !raw.isEmpty else { continue }
      var row: Payee? = nil
      if let hitID = exact[raw.lowercased()] {
        row = live[hitID] ?? byID[hitID]
      }
      if row == nil {
        // Folding edge-case fallback: linear exact scan in alias-array
        // order (first wins), like `matchPayee` — but against the LOCAL
        // tables, never a per-row ledger scan.
        for alias in aliases where !alias.tombstone && alias.match == .exact {
          guard live[alias.payeeID] != nil else { continue }
          if alias.pattern.compare(raw, options: .caseInsensitive) == .orderedSame {
            row = live[alias.payeeID]
            break
          }
        }
      }
      if row == nil {
        for rule in containsRules {
          guard let target = live[rule.payeeID] else { continue }
          if raw.localizedCaseInsensitiveContains(rule.pattern) {
            row = target
            break
          }
        }
      }
      if row == nil {
        let id = DeterministicID.uuid(domain: "payee", key: raw.lowercased())
        if let existing = byID[id] {
          // Deterministic resurrection stays silent: a tombstoned row keeps
          // its tombstone (history stays deleted), like `resolvePayee`.
          row = existing
        } else {
          let fresh = Payee(id: id, name: raw, updatedAt: .distantPast)
          byID[id] = fresh
          live[id] = fresh
          if exact[raw.lowercased()] == nil { exact[raw.lowercased()] = id }
          createdPayees.append(fresh)
          let aliasID = DeterministicID.uuid(
            domain: "payee-alias", key: "\(id.uuidString):exact")
          if !aliasIDs.contains(aliasID) {
            aliasIDs.insert(aliasID)
            createdAliases.append(
              PayeeAlias(
                id: aliasID, payeeID: id, pattern: raw, match: .exact,
                position: 0, updatedAt: .distantPast))
          }
          row = fresh
        }
      }
      guard let resolved = row else { continue }
      txs[i].payeeID = resolved.id
      txs[i].payee = resolved.name
      txs[i].importedName = raw
      mutated = true
    }
    transactions = txs
    if !createdPayees.isEmpty {
      payees.append(contentsOf: createdPayees)
      aliases.append(contentsOf: createdAliases)
    }
    if mutated {
      // Silent synthesis still changes resolution: publish the generation
      // so alias caches and the search index observe the new rows.
      bumpPayeeLedgerVersion()
      savePayeeLedger()
    }
    return mutated
  }

  /// Favorite flag (plan 03 §2). Unknown or unchanged ids are a no-op. The
  /// clock advances monotonically past the stored stamp (cubic PR #10):
  /// wall-clock ties or skew must never let peers discard the edit.
  public func setPayeeFavorite(id: UUID, favorite: Bool) {
    guard let idx = payees.firstIndex(where: { $0.id == id && !$0.tombstone }) else { return }
    guard payees[idx].favorite != favorite else { return }
    payees[idx].favorite = favorite
    payees[idx].updatedAt = max(Date(), payees[idx].updatedAt.addingTimeInterval(0.001))
    outbox.append(.payee(payees[idx]), monthKey: "")
    // Value-only: refreshes query favorites, never the index or alias tables.
    payeeValuesVersion &+= 1
    savePayeeLedger()
  }

  /// Per-payee default category (plan 03 §2): auto-filled on entry when the
  /// sheet has none selected. Unknown payees are a no-op; `nil` clears; the
  /// target must exist unless clearing. Monotonic clock (see
  /// `setPayeeFavorite`).
  public func setPayeeDefaultCategory(id: UUID, categoryID: UUID?) {
    guard let idx = payees.firstIndex(where: { $0.id == id && !$0.tombstone }) else { return }
    if let categoryID, findCategory(id: categoryID) == nil { return }
    guard payees[idx].defaultCategoryID != categoryID else { return }
    payees[idx].defaultCategoryID = categoryID
    payees[idx].updatedAt = max(Date(), payees[idx].updatedAt.addingTimeInterval(0.001))
    outbox.append(.payee(payees[idx]), monthKey: "")
    // Value-only (see `setPayeeFavorite`).
    payeeValuesVersion &+= 1
    savePayeeLedger()
  }

  /// Merge duplicates (plan 03 §4.2): reassign every transaction link in THIS
  /// month to the winner (display spelling follows), tombstone the loser with
  /// a `mergedInto` forward, repoint the loser's live aliases at the winner.
  /// Rows in other month files keep the loser's id but resolve to the winner
  /// through `payee(id:)` forwarding — no cross-file surgery, history intact
  /// byte-wise. Alias repoints are idempotent; transaction reassignments
  /// converge per-transaction LWW. One household batch + one month batch +
  /// one snapshot write + one ledger write.
  public func mergePayees(winnerID: UUID, loserID: UUID) {
    guard winnerID != loserID,
      let winner = payee(id: winnerID),
      payees.contains(where: { $0.id == loserID && !$0.tombstone })
    else { return }
    let at = Date()
    var household: [OutboxChange] = []
    var txWrites: [OutboxChange] = []
    // Local working copy (see `synthesizeMissingPayees`): one CoW copy
    // total instead of one per reassigned row.
    var txs = transactions
    for i in txs.indices where txs[i].payeeID == loserID {
      txs[i].payeeID = winnerID
      txs[i].payee = winner.name
      txs[i].updatedAt = max(at, txs[i].updatedAt.addingTimeInterval(0.001))
      indexUpsert(txs[i])
      txWrites.append(.transaction(txs[i]))
    }
    transactions = txs
    for i in aliases.indices
    where aliases[i].payeeID == loserID && !aliases[i].tombstone {
      aliases[i].payeeID = winnerID
      aliases[i].updatedAt = max(at, aliases[i].updatedAt.addingTimeInterval(0.001))
      household.append(.payeeAlias(aliases[i]))
    }
    if let li = payees.firstIndex(where: { $0.id == loserID }) {
      payees[li].tombstone = true
      payees[li].mergedInto = winnerID
      payees[li].updatedAt = max(at, payees[li].updatedAt.addingTimeInterval(0.001))
      household.append(.payee(payees[li]))
    }
    if !household.isEmpty {
      outbox.append(contentsOf: household.map { ($0, "") })
    }
    if !txWrites.isEmpty {
      outbox.append(contentsOf: txWrites.map { ($0, month.monthKey) })
    }
    bumpPayeeLedgerVersion()
    savePayeeLedger()
    persistSnapshot()
  }

  /// Undo a merge/delete (plan 03 §4.2): un-tombstone the row and clear any
  /// merge forwarding, so the id resolves to itself again. Transaction
  /// history stays reassigned (nothing is lost either way). Monotonic clock
  /// (see `setPayeeFavorite`).
  public func restorePayee(id: UUID) {
    guard let idx = payees.firstIndex(where: { $0.id == id && $0.tombstone }) else { return }
    payees[idx].tombstone = false
    payees[idx].mergedInto = nil
    payees[idx].updatedAt = max(Date(), payees[idx].updatedAt.addingTimeInterval(0.001))
    outbox.append(.payee(payees[idx]), monthKey: "")
    bumpPayeeLedgerVersion()
    savePayeeLedger()
  }

  /// LWW upsert for one payee row (synced tombstone + `mergedInto` ride
  /// in-row). Newer wins; ties keep the stored row so re-delivery is a
  /// no-op — EXCEPT synthesized-tie rows (both `.distantPast`, same
  /// deterministic id, different first-seen spelling): those break
  /// deterministically toward the lexicographically smaller name, so two
  /// devices that synthesized different casings converge without traffic
  /// (cubic PR #10). Unknown ids append.
  @discardableResult
  private func applyPayeeInMemory(_ row: Payee) -> Bool {
    if let idx = payees.firstIndex(where: { $0.id == row.id }) {
      let stored = payees[idx]
      if row.updatedAt > stored.updatedAt {
        payees[idx] = row
        bumpPayeeLedgerVersion()
        return true
      }
      if row.updatedAt == stored.updatedAt, row != stored,
        row.updatedAt == .distantPast, row.name < stored.name
      {
        payees[idx] = row
        bumpPayeeLedgerVersion()
        return true
      }
      return false
    }
    payees.append(row)
    bumpPayeeLedgerVersion()
    return true
  }

  /// LWW upsert for one alias row. Same rules as payees (synthesis ties
  /// break toward the smaller pattern).
  @discardableResult
  private func applyPayeeAliasInMemory(_ row: PayeeAlias) -> Bool {
    if let idx = aliases.firstIndex(where: { $0.id == row.id }) {
      let stored = aliases[idx]
      if row.updatedAt > stored.updatedAt {
        aliases[idx] = row
        bumpPayeeLedgerVersion()
        return true
      }
      if row.updatedAt == stored.updatedAt, row != stored,
        row.updatedAt == .distantPast, row.pattern < stored.pattern
      {
        aliases[idx] = row
        bumpPayeeLedgerVersion()
        return true
      }
      return false
    }
    aliases.append(row)
    bumpPayeeLedgerVersion()
    return true
  }

  /// Household batch applier for `entity: "payee"` (plan 03 §4.3): LWW-upsert
  /// every row, then persist the ledger ONCE. Idempotent under full
  /// re-application (ties skip), satisfying the engine's at-least-once
  /// contract. Month scope is ignored — payees are household-shared.
  /// Returns the number of newly-applied envelopes.
  @discardableResult
  public func applyPayeeBatch(_ items: [(monthKey: String?, change: OutboxChange)]) throws -> Int {
    var applied = 0
    for (_, change) in items {
      if case .payee(let row) = change {
        if applyPayeeInMemory(row) { applied += 1 }
      }
    }
    guard applied > 0 else { return 0 }
    try savePayeeLedgerThrowing()
    return applied
  }

  /// Household batch applier for `entity: "payee-alias"`. Same contract as
  /// `applyPayeeBatch`.
  @discardableResult
  public func applyPayeeAliasBatch(_ items: [(monthKey: String?, change: OutboxChange)]) throws -> Int {
    var applied = 0
    for (_, change) in items {
      if case .payeeAlias(let row) = change {
        if applyPayeeAliasInMemory(row) { applied += 1 }
      }
    }
    guard applied > 0 else { return 0 }
    try savePayeeLedgerThrowing()
    return applied
  }

  /// Registry appliers for this store (plan 07 §3 + plan 03 §4.3). The app
  /// root calls this whenever it builds a fresh engine/store pair so household
  /// entities dispatch to the CURRENT store (never a stale rebuild).
  /// Weak captures: the engine outlives single-month stores under a
  /// coordinator, so a strong capture would retain a stale snapshot and let
  /// last-registration-wins diverge household ledgers (plan 10 P1-3 — the
  /// coordinator re-registers its fan-out appliers after every store call).
  public func registerSyncEntities(on engine: SyncEngine) {
    engine.registerEntityApplier(SyncEntity.payee) { [weak self] items in
      guard let self else { return 0 }
      return try self.applyPayeeBatch(items)
    }
    engine.registerEntityApplier(SyncEntity.payeeAlias) { [weak self] items in
      guard let self else { return 0 }
      return try self.applyPayeeAliasBatch(items)
    }
    engine.registerEntityApplier(SyncEntity.account) { [weak self] items in
      guard let self else { return 0 }
      return try self.applyAccountBatch(items)
    }
  }

  // MARK: - Manual accounts (plan 04)

  /// Household account ledger file: `household-accounts.json` next to the
  /// monthly snapshots. Accounts are household-shared; transactions link by
  /// `accountID` and balances derive per month store (plan 10 extends this
  /// to multi-month history).
  @Published public private(set) var accounts: [Account] = []

  private var accountLedgerURL: URL {
    directoryURL.appendingPathComponent("household-accounts.json")
  }

  private struct AccountLedger: Codable {
    var accounts: [Account]

    private enum CodingKeys: String, CodingKey { case accounts }

    init(accounts: [Account] = []) { self.accounts = accounts }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      accounts = try c.decodeIfPresent([Account].self, forKey: .accounts) ?? []
    }
  }

  private func loadAccountLedger() {
    guard let data = try? Data(contentsOf: accountLedgerURL) else { return }
    do {
      accounts = try JSONDecoder().decode(AccountLedger.self, from: data).accounts
    } catch {
      lastLoadError =
        "Could not read \(accountLedgerURL.lastPathComponent): \(error.localizedDescription)"
      moveAside(accountLedgerURL)
    }
  }

  private func saveAccountLedger() {
    do {
      try saveAccountLedgerThrowing()
    } catch {
      // Offline-first: keep in-memory state, matching the snapshot path.
    }
  }

  private func saveAccountLedgerThrowing() throws {
    let data = try JSONEncoder().encode(AccountLedger(accounts: accounts))
    try data.write(to: accountLedgerURL, options: .atomic)
  }

  /// Live (non-tombstoned) account by id, open or closed.
  public func account(id: UUID) -> Account? {
    accounts.first(where: { $0.id == id && !$0.tombstone })
  }

  /// Display name for a transaction's account link.
  public func accountName(for tx: BudgetTransaction) -> String? {
    guard let id = tx.accountID else { return nil }
    return account(id: id)?.nickname
  }

  /// Open accounts (default list; closed rows live under their own section).
  public var openAccounts: [Account] {
    accounts.filter { !$0.tombstone && $0.closedAt == nil }
  }

  /// Closed (reopenable) accounts.
  public var closedAccounts: [Account] {
    accounts.filter { !$0.tombstone && $0.closedAt != nil }
  }

  /// Derived balance (plan 04 §3): `startingBalance − Σ month spend` over
  /// linked rows, with transfer legs signed (out negative, in positive).
  /// Opening entries are markers, never deltas. `nil` for unknown or deleted
  /// accounts. Never stored — same rule as category leftovers.
  public func currentBalance(accountID: UUID) -> Int? {
    guard let acct = account(id: accountID) else { return nil }
    var balance = acct.startingBalance
    for tx in transactions
    where tx.accountID == accountID && !tx.isOpeningBalance {
      balance -= tx.amountCents
    }
    return balance
  }

  /// Sensible default for new entries (plan 04 §6): last-used open account
  /// (most recent linked transaction), else the first open account.
  /// Deterministic — no stored pointer, no cross-device churn. Same-dated
  /// transactions tie-break on `id.uuidString` (cubic PR #11) so synced
  /// devices choose the same account.
  public func defaultAccountID() -> UUID? {
    let open = openAccounts
    guard !open.isEmpty else { return nil }
    let openIDs = Set(open.map(\.id))
    if let last = transactions
      .filter({ $0.accountID.map(openIDs.contains) ?? false })
      .max(by: {
        if $0.date != $1.date { return $0.date < $1.date }
        return $0.id.uuidString < $1.id.uuidString
      })?.accountID
    {
      return last
    }
    return open.first?.id
  }

  /// Create a manual account (plan 04 §4.1): validated taxonomy, opening
  /// entry, household + month envelopes in one batch. Returns `nil` (no-op)
  /// when the nickname is blank — the only invalid input (taxonomy
  /// normalizes in `Account.init`, never rejects).
  @discardableResult
  public func addAccount(
    kind: AccountKind, subtype: BankingSubtype? = nil, institutionName: String = "",
    nickname: String, startingBalance: Int = 0, offBudget: Bool = false
  ) -> UUID? {
    let name = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return nil }
    let row = Account(
      kind: kind, subtype: subtype, institutionName: institutionName,
      nickname: name, startingBalance: startingBalance, offBudget: offBudget)
    accounts.append(row)
    // Opening entry (ordinary transaction otherwise): markers ride the
    // existing transaction path with zero special handling, so history,
    // search, and math see one consistent ledger.
    var opening = BudgetTransaction(
      date: Date(), payee: name, amountCents: startingBalance,
      note: "Starting balance", accountID: row.id, isOpeningBalance: true)
    _ = preparePayeeLink(for: &opening, fillCategory: false, clock: Date(), silent: true)
    opening.accountID = row.id
    transactions.append(opening)
    indexUpsert(opening)
    outbox.append(
      contentsOf: [(.account(row), ""), (.transaction(opening), month.monthKey)])
    saveAccountLedger()
    persistSnapshot()
    return row.id
  }

  /// Shared nickname-uniqueness rule (Add sheet + rename): trimmed,
  /// case-insensitive, live accounts only (tombstoned names are reusable).
  /// `excluding` lets rename keep its own name. Remote apply stays lenient
  /// (no validation — LWW convergence must not drop synced rows).
  public func isNicknameTaken(_ nickname: String, excluding ignoredID: UUID? = nil) -> Bool {
    let needle = nickname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !needle.isEmpty else { return false }
    return accounts.contains(where: {
      !$0.tombstone && $0.id != ignoredID
        && $0.nickname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == needle
    })
  }

  /// Rename edits `nickname` only (plan 04 §3); blank names are a no-op and
  /// `institutionName` never changes implicitly. Metadata edits are allowed
  /// on closed accounts (the row stays visible under Closed); only fund
  /// placement refuses closed accounts (see `setAssignedFunds`). Duplicate
  /// (case-insensitive, trimmed) nicknames are refused — same rule as the
  /// Add sheet via `isNicknameTaken`.
  public func renameAccount(id: UUID, nickname: String) {
    guard let idx = accounts.firstIndex(where: { $0.id == id && !$0.tombstone }) else {
      return
    }
    let name = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, accounts[idx].nickname != name, !isNicknameTaken(name, excluding: id) else {
      return
    }
    accounts[idx].nickname = name
    accounts[idx].updatedAt = max(Date(), accounts[idx].updatedAt.addingTimeInterval(0.001))
    outbox.append(.account(accounts[idx]), monthKey: "")
    saveAccountLedger()
  }

  /// Explicit institution edit (plan 13 — "edit nickname/institution"):
  /// cash rows have no institution (the field is hidden, never written).
  /// Same validated envelope path as renames; blank clears to "".
  /// Metadata edits are allowed on closed accounts (the Closed section
  /// still shows the institution); only fund placement refuses closed
  /// accounts (see `setAssignedFunds`), since funds must live somewhere
  /// reconcilable.
  public func setInstitutionName(id: UUID, institutionName: String) {
    guard let idx = accounts.firstIndex(where: { $0.id == id && !$0.tombstone }) else {
      return
    }
    guard accounts[idx].kind == .banking else { return }
    let trimmed = institutionName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard accounts[idx].institutionName != trimmed else { return }
    accounts[idx].institutionName = trimmed
    accounts[idx].updatedAt = max(Date(), accounts[idx].updatedAt.addingTimeInterval(0.001))
    outbox.append(.account(accounts[idx]), monthKey: "")
    saveAccountLedger()
  }

  /// Reopen a closed account (clear the date; plan 04 §3). Unknown, open, or
  /// deleted rows are a no-op.
  public func reopenAccount(id: UUID) {
    guard let idx = accounts.firstIndex(where: { $0.id == id && !$0.tombstone }),
      accounts[idx].closedAt != nil
    else { return }
    accounts[idx].closedAt = nil
    accounts[idx].updatedAt = max(Date(), accounts[idx].updatedAt.addingTimeInterval(0.001))
    outbox.append(.account(accounts[idx]), monthKey: "")
    saveAccountLedger()
  }

  /// Banking subtype correction (plan 13 review P2-6): edits `subtype`
  /// only; cash rows and unknown/deleted rows are a no-op (cash has no
  /// subtype — the field is hidden, never written). Like renames, metadata
  /// edits are allowed on closed accounts.
  public func setBankingSubtype(id: UUID, subtype: BankingSubtype) {
    guard let idx = accounts.firstIndex(where: { $0.id == id && !$0.tombstone }),
      accounts[idx].kind == .banking
    else { return }
    guard accounts[idx].subtype != subtype else { return }
    accounts[idx].subtype = subtype
    accounts[idx].updatedAt = max(Date(), accounts[idx].updatedAt.addingTimeInterval(0.001))
    outbox.append(.account(accounts[idx]), monthKey: "")
    saveAccountLedger()
  }

  /// Close an account (plan 04 §3): leaves the default list, stays visible
  /// under closed, reopenable. A nonzero balance must move to an open
  /// receiving account first (transfer pair, mirroring upstream); without
  /// a receiver — or with an invalid one — close is a clean no-op and no money
  /// strands. A supplied receiver is always validated (even at zero balance),
  /// and the closing account's funds follow the money to the receiver
  /// whenever one is supplied — including zero-balance closes, so a retry
  /// after a crash can still pin stray placements. Returns whether the
  /// account closed.
  @discardableResult
  public func closeAccount(id: UUID, receivingAccountID: UUID? = nil) -> Bool {
    guard let idx = accounts.firstIndex(where: { $0.id == id && !$0.tombstone }),
      accounts[idx].closedAt == nil,
      let balance = currentBalance(accountID: id)
    else { return false }
    // Any supplied receiver must be a distinct open account — validated even
    // at zero balance so a tombstoned/closed pick fails loudly (caller can
    // repair the pick) instead of silently dropping fund placement.
    if let recv = receivingAccountID {
      guard recv != id,
        accounts.contains(where: { $0.id == recv && !$0.tombstone && $0.closedAt == nil })
      else { return false }
    }
    if balance != 0 {
      guard let recv = receivingAccountID else { return false }
      // Direction follows the sign: a positive balance leaves the closing
      // account; a negative (overdrawn) balance is covered from the receiver.
      let ok =
        balance > 0
        ? createTransfer(
          from: id, to: recv, cents: balance, date: Date(), payee: "Account close")
        : createTransfer(
          from: recv, to: id, cents: -balance, date: Date(), payee: "Account close")
      guard ok else { return false }
    }
    // Fund assignments follow the money (plan 13 review P2-1): snapshot the
    // closing account's funds BEFORE the flag flips (afterwards the closed
    // account no longer resolves as an assignee). The snapshot moves whenever
    // a valid receiver was supplied — regardless of balance — so zero-balance
    // closes still pin placement instead of stranding funds.
    let moving: Set<UUID> =
      receivingAccountID != nil
      ? Set(
        liveFunds.filter { assignedAccountID(for: $0.state.id) == id }.map(\.state.id))
      : []
    accounts[idx].closedAt = Date()
    accounts[idx].updatedAt = max(Date(), accounts[idx].updatedAt.addingTimeInterval(0.001))
    outbox.append(.account(accounts[idx]), monthKey: "")
    saveAccountLedger()
    persistSnapshot()
    // On a close-with-receiver, the closing account's funds move to the
    // receiver (unioned with its current set) so nothing strands and the
    // receiver's balancer difference nets to zero. If the receiver is
    // somehow ineligible, the call no-ops and the funds fall back to the
    // worklist for manual reassignment.
    if let recv = receivingAccountID, !moving.isEmpty {
      let receiverHas = Set(
        liveFunds.filter { assignedAccountID(for: $0.state.id) == recv }.map(\.state.id))
      _ = setAssignedFunds(accountID: recv, fundIDs: Array(receiverHas.union(moving)))
    }
    return true
  }

  /// Explicit destructive delete (plan 04 §3): only when the derived balance
  /// is zero (close/transfer first). Tombstone only — history rows keep their
  /// `accountID`. Returns whether the row was tombstoned.
  @discardableResult
  public func deleteAccount(id: UUID) -> Bool {
    guard let idx = accounts.firstIndex(where: { $0.id == id && !$0.tombstone }),
      currentBalance(accountID: id) == 0
    else { return false }
    accounts[idx].tombstone = true
    accounts[idx].updatedAt = max(Date(), accounts[idx].updatedAt.addingTimeInterval(0.001))
    outbox.append(.account(accounts[idx]), monthKey: "")
    saveAccountLedger()
    return true
  }

  /// Linked transfer pair (plan 04 §3 close flow, generalized in plan 08):
  /// equal-magnitude opposite-sign legs in two distinct live accounts,
  /// category-free (movement, never spend), mutual `transferID` pointers.
  /// One month batch + one snapshot write. Returns whether the pair posted.
  @discardableResult
  public func createTransfer(
    from: UUID, to: UUID, cents: Int, date: Date, payee: String, note: String = ""
  ) -> Bool {
    guard from != to, cents > 0,
      accounts.contains(where: { $0.id == from && !$0.tombstone }),
      accounts.contains(where: { $0.id == to && !$0.tombstone })
    else { return false }
    let name = payee.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return false }
    let outID = UUID(), inID = UUID()
    var out = BudgetTransaction(
      id: outID, date: date, payee: name, amountCents: cents, note: note,
      accountID: from, transferID: inID, transferAccountID: to)
    var inn = BudgetTransaction(
      id: inID, date: date, payee: name, amountCents: -cents, note: note,
      accountID: to, transferID: outID, transferAccountID: from)
    _ = preparePayeeLink(for: &out, fillCategory: false, clock: Date(), silent: true)
    _ = preparePayeeLink(for: &inn, fillCategory: false, clock: Date(), silent: true)
    out.accountID = from
    inn.accountID = to
    out.categoryID = nil
    inn.categoryID = nil
    transactions.append(out)
    transactions.append(inn)
    indexUpsert(out)
    indexUpsert(inn)
    outbox.append(
      contentsOf: [(.transaction(out), month.monthKey), (.transaction(inn), month.monthKey)])
    savePayeeLedger()
    persistSnapshot()
    return true
  }

  /// Delete a transfer pair (plan 08 generalizes): both legs expunged with
  /// tombstones in one batch. Unknown ids, non-transfer rows, and half-pairs
  /// (partner already gone deletes the remainder) are handled; returns
  /// whether anything was removed.
  @discardableResult
  public func deleteTransfer(id: UUID) -> Bool {
    guard let idx = transactions.firstIndex(where: { $0.id == id }),
      transactions[idx].transferID != nil
    else { return false }
    let partnerID = transactions[idx].transferID!
    let at = Date()
    var removed = false
    // Partner first so indices stay valid (re-lookup each expunge).
    if transactions.contains(where: { $0.id == partnerID }) {
      removed = expunge(id: partnerID, at: at) || removed
    }
    removed = expunge(id: id, at: at) || removed
    guard removed else { return false }
    var writes: [(change: OutboxChange, monthKey: String)] = [
      (.deleteTransaction(id: id, at: at), month.monthKey)
    ]
    if partnerID != id {
      writes.append((.deleteTransaction(id: partnerID, at: at), month.monthKey))
    }
    outbox.append(contentsOf: writes)
    persistSnapshot()
    return true
  }

  /// LWW upsert for one account row (tombstone rides in-row). Ties keep the
  /// stored row so re-delivery is a no-op. Unknown ids append. Close/reopen/
  /// delete are all field edits on this same envelope — no new cases.
  @discardableResult
  private func applyAccountInMemory(_ row: Account) -> Bool {
    if let idx = accounts.firstIndex(where: { $0.id == row.id }) {
      guard row.updatedAt > accounts[idx].updatedAt else { return false }
      accounts[idx] = row
      return true
    }
    accounts.append(row)
    return true
  }

  /// Household batch applier for `entity: "account"` (plan 04 §4.2). Same
  /// contract as the payee appliers: LWW-upsert, single ledger write,
  /// idempotent under full re-application. Month scope is ignored.
  /// Returns the number of newly-applied envelopes.
  @discardableResult
  public func applyAccountBatch(_ items: [(monthKey: String?, change: OutboxChange)]) throws -> Int {
    var applied = 0
    for (_, change) in items {
      if case .account(let row) = change {
        if applyAccountInMemory(row) { applied += 1 }
      }
    }
    guard applied > 0 else { return 0 }
    try saveAccountLedgerThrowing()
    return applied
  }

  // MARK: - Planned income (plan 05)

  /// Expected-paycheck rows for this month (tombstoned rows included;
  /// `liveExpectations` is the UI working set).
  @Published public private(set) var expectations: [IncomeExpectation] = []

  /// Live (non-deleted) expectations, in creation order.
  public var liveExpectations: [IncomeExpectation] {
    expectations.filter(\.isAlive)
  }

  /// Derived planned income (plan 05 §3.3): live non-held expected sum once
  /// any row exists (scalar path otherwise — see `reconcileDerivedIncome`).
  public var effectivePlannedIncome: Int {
    liveExpectations.filter { !$0.heldForNextMonth }.reduce(0) { $0 + $1.expectedAmount }
  }

  /// Whether an income category already backs a live expectation (cubic
  /// PR #12: one category per row — each row sums its category). Powers the
  /// Add sheet's occupied hint.
  public func expectationExists(forCategory categoryID: UUID) -> Bool {
    liveExpectations.contains(where: { $0.incomeCategoryID == categoryID })
  }

  /// Live held sum: excluded from this month's derived income, surfaced for
  /// next month's pickup (cross-month carry is plan 10's lane).
  public var heldForNextMonthTotal: Int {
    liveExpectations.filter(\.heldForNextMonth).reduce(0) { $0 + $1.expectedAmount }
  }

  /// Zero-based answer off the (scalar-synced) month: income − assigned.
  public var leftToBudget: Int { EnvelopeMath.leftToAssign(month) }

  /// Actuals for one expectation (plan row excluded — this is the register
  /// side of the paycheck detail): alive, non-baseline, non-transfer rows
  /// in the linked category, newest first. Upstream `sum-amount` semantics:
  /// income arrives as positive amounts in income categories.
  public func incomeTransactions(for expectation: IncomeExpectation) -> [BudgetTransaction] {
    transactions.filter {
      $0.categoryID == expectation.incomeCategoryID && $0.deletedAt == nil
        && !$0.isOpeningBalance && $0.transferID == nil
    }.sorted(by: { $0.date > $1.date })
  }

  /// Derived received (never stored): sum of month transactions in the
  /// linked income category. Missing/trashed actuals read as 0, so a missed
  /// paycheck is visible (expected ≠ received).
  public func receivedAmount(for expectation: IncomeExpectation) -> Int {
    transactions.filter {
      $0.categoryID == expectation.incomeCategoryID && $0.deletedAt == nil
        && !$0.isOpeningBalance && $0.transferID == nil
    }.reduce(0) { $0 + $1.amountCents }
  }

  /// Derived remaining (never stored): expected − received.
  public func remainingAmount(for expectation: IncomeExpectation) -> Int {
    expectation.expectedAmount - receivedAmount(for: expectation)
  }

  /// Scalar's canonical row id (plan 05 §4): deterministic per month so
  /// every offline device synthesizes the SAME row and LWW converges
  /// divergent scalars without traffic.
  private var canonicalExpectationID: UUID {
    DeterministicID.uuid(domain: "income-expectation", key: month.monthKey)
  }

  /// First category of an "Income"-named group, else `nil` (cubic PR #12:
  /// no fallback to arbitrary expense categories — a paycheck linked to
  /// Groceries would count grocery activity as income received).
  private func defaultIncomeCategoryID() -> UUID? {
    month.groups.first(where: { CategoryGroup.isIncomeGroupName($0.name) })?
      .categories.first?.id
  }

  /// Whether the category lives in an income group. Expectations may only
  /// link income categories (cubic PR #12) — otherwise spending activity
  /// would read as income received.
  private func isIncomeCategory(id: UUID) -> Bool {
    month.groups.contains(where: { group in
      CategoryGroup.isIncomeGroupName(group.name)
        && group.categories.contains(where: { $0.id == id })
    })
  }

  private func validatedExpectation(
    name: String, incomeCategoryID: UUID, expectedAmount: Int,
    excluding ignoredID: UUID? = nil
  ) -> (name: String, incomeCategoryID: UUID, expectedAmount: Int)? {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, expectedAmount > 0,
      isIncomeCategory(id: incomeCategoryID)
    else { return nil }
    // One category backs at most one live expectation (cubic PR #12): each
    // row sums its category, so a shared category would show one deposit as
    // received on every paycheck linked to it.
    let clash = liveExpectations.contains(where: {
      $0.id != ignoredID && $0.incomeCategoryID == incomeCategoryID
    })
    guard !clash else { return nil }
    return (trimmed, incomeCategoryID, expectedAmount)
  }

  /// Clamp an expected date into the owning month (cubic PR #12): out-of-month
  /// dates degrade to `nil` (any time this month) instead of lying on a
  /// month-scoped row. Remote rows bypass this (their month scope already
  /// matched); the sheet constrains its picker to the same range.
  private func clampedExpectedDate(_ date: Date?) -> Date? {
    guard let date else { return nil }
    return Self.monthRange(monthKey: month.monthKey)?.contains(date) == true ? date : nil
  }

  /// ClosedRange of days in "2026-12" (`nil` for malformed keys).
  private static func monthRange(monthKey: String) -> ClosedRange<Date>? {
    let parts = monthKey.split(separator: "-").compactMap { Int($0) }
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

  /// Create an expected-paycheck line item. Returns `nil` (no-op) for blank
  /// names, non-positive amounts, non-income or unknown categories, and
  /// categories already backing another live expectation (1:1 — each row
  /// sums its category).
  ///
  /// First-row scalar preservation (cubic PR #12): when the month still
  /// carries a legacy scalar (no rows at all) and a valid income category
  /// just became available, the scalar migrates to the canonical row
  /// alongside the new one — unless the new row already covers it (same
  /// amount, or same category, where the explicit new input wins and the
  /// canonical id is absorbed instead of duplicated).
  @discardableResult
  public func addIncomeExpectation(
    name: String, incomeCategoryID: UUID, expectedAmount: Int,
    expectedDate: Date? = nil, scheduleID: UUID? = nil
  ) -> UUID? {
    guard !isClosed else { return nil }
    guard
      let valid = validatedExpectation(
        name: name, incomeCategoryID: incomeCategoryID, expectedAmount: expectedAmount)
    else { return nil }
    var writes: [(change: OutboxChange, monthKey: String)] = []
    let legacyScalar = expectations.isEmpty ? month.plannedIncome : 0
    let rowID: UUID
    if legacyScalar > 0, valid.expectedAmount == legacyScalar {
      // The new row IS the scalar, user-named: absorb the canonical id.
      rowID = canonicalExpectationID
    } else {
      if legacyScalar > 0,
        upsertCanonicalExpectation(amount: legacyScalar, clock: Date()),
        let canonical = expectations.first(where: { $0.id == canonicalExpectationID })
      {
        if canonical.incomeCategoryID == valid.incomeCategoryID {
          // Same category: the explicit new input wins — absorb the id
          // instead of stacking a duplicate link.
          rowID = canonicalExpectationID
          expectations.removeAll(where: { $0.id == canonicalExpectationID })
        } else {
          writes.append((.incomeExpectation(canonical), month.monthKey))
          rowID = UUID()
        }
      } else {
        rowID = UUID()
      }
    }
    let row = IncomeExpectation(
      id: rowID, incomeCategoryID: valid.incomeCategoryID,
      monthKey: month.monthKey, name: valid.name,
      expectedAmount: valid.expectedAmount,
      expectedDate: clampedExpectedDate(expectedDate), scheduleID: scheduleID)
    if let idx = expectations.firstIndex(where: { $0.id == row.id }) {
      expectations[idx] = row
    } else {
      expectations.append(row)
    }
    writes.append((.incomeExpectation(row), month.monthKey))
    reconcileDerivedIncome()
    outbox.append(contentsOf: writes)
    persistSnapshot()
    return row.id
  }

  /// Replace an expectation wholesale (name/amount/date/hold/category).
  /// Unknown ids and invalid rows (blank name, non-positive amount, unknown
  /// or non-income category, category backing another live row) are a no-op
  /// — nothing enqueued. `monthKey` and the tombstone are immutable here
  /// (rows never move months; delete owns the tombstone). Out-of-month dates
  /// clamp to `nil`. Bumps `updatedAt` monotonically so the edit wins LWW.
  public func updateIncomeExpectation(_ row: IncomeExpectation) {
    guard !isClosed else { return }
    guard let idx = expectations.firstIndex(where: { $0.id == row.id }) else { return }
    guard
      let valid = validatedExpectation(
        name: row.name, incomeCategoryID: row.incomeCategoryID,
        expectedAmount: row.expectedAmount, excluding: row.id)
    else { return }
    var next = row
    next.monthKey = expectations[idx].monthKey
    next.tombstone = expectations[idx].tombstone
    next.name = valid.name
    next.incomeCategoryID = valid.incomeCategoryID
    next.expectedAmount = valid.expectedAmount
    next.expectedDate = clampedExpectedDate(row.expectedDate)
    next.updatedAt = max(Date(), expectations[idx].updatedAt.addingTimeInterval(0.001))
    expectations[idx] = next
    reconcileDerivedIncome()
    outbox.append(.incomeExpectation(next), monthKey: month.monthKey)
    persistSnapshot()
  }

  /// Soft-delete an expectation (tombstone rides in-row). Unknown ids and
  /// already-deleted rows are a no-op.
  public func deleteIncomeExpectation(id: UUID) {
    guard !isClosed else { return }
    guard let idx = expectations.firstIndex(where: { $0.id == id && !$0.tombstone })
    else { return }
    expectations[idx].tombstone = true
    expectations[idx].updatedAt = max(Date(), expectations[idx].updatedAt.addingTimeInterval(0.001))
    reconcileDerivedIncome()
    outbox.append(.incomeExpectation(expectations[idx]), monthKey: month.monthKey)
    persistSnapshot()
  }

  /// Hold (or unhold) one item for next month. Unknown ids are a no-op.
  public func setHeldForNextMonth(id: UUID, held: Bool) {
    guard !isClosed else { return }
    guard let idx = expectations.firstIndex(where: { $0.id == id && !$0.tombstone })
    else { return }
    guard expectations[idx].heldForNextMonth != held else { return }
    var next = expectations[idx]
    next.heldForNextMonth = held
    updateIncomeExpectation(next)
  }

  /// Find-or-create an income category for the Add sheet (plan 05 UI):
  /// reuses a same-named (case-insensitive) category in the "Income" group,
  /// else creates the group and/or category. Month-snapshot mutation only
  /// (no outbox — group/category sync is a follow-up; the expectation
  /// envelope carries everything peers need for math).
  @discardableResult
  public func ensureIncomeCategory(named name: String) -> UUID? {
    guard !isClosed else { return nil }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let group = month.groups.first(where: {
      CategoryGroup.isIncomeGroupName($0.name)
    }), let cat = group.categories.first(where: {
      $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
    }) {
      return cat.id
    }
    if let gi = month.groups.firstIndex(where: {
      CategoryGroup.isIncomeGroupName($0.name)
    }) {
      let cat = BudgetCategory(name: trimmed)
      month.groups[gi].categories.append(cat)
      touchStructure()
      return cat.id
    }
    var group = CategoryGroup(name: "Income")
    let cat = BudgetCategory(name: trimmed)
    group.categories.append(cat)
    month.groups.insert(group, at: 0)
    touchStructure()
    return cat.id
  }

  /// Create-or-update the scalar's canonical row. Returns whether state
  /// mutated (caller enqueues on true). `clock` is the LWW stamp: `.distantPast`
  /// for load-time migration (any real edit wins), wall-clock for user intent.
  @discardableResult
  private func upsertCanonicalExpectation(amount: Int, clock: Date) -> Bool {
    guard amount > 0 else { return false }
    if let idx = expectations.firstIndex(where: { $0.id == canonicalExpectationID }) {
      let storedValid = findCategory(id: expectations[idx].incomeCategoryID) != nil
      let catID =
        storedValid
        ? expectations[idx].incomeCategoryID : defaultIncomeCategoryID()
      guard let catID else { return false }
      guard expectations[idx].tombstone || expectations[idx].expectedAmount != amount
        || expectations[idx].incomeCategoryID != catID
      else { return false }
      expectations[idx].tombstone = false
      expectations[idx].expectedAmount = amount
      expectations[idx].incomeCategoryID = catID
      expectations[idx].updatedAt = max(clock, expectations[idx].updatedAt.addingTimeInterval(0.001))
      return true
    }
    guard let catID = defaultIncomeCategoryID() else { return false }
    expectations.append(
      IncomeExpectation(
        id: canonicalExpectationID, incomeCategoryID: catID,
        monthKey: month.monthKey, name: "Paycheck", expectedAmount: amount,
        updatedAt: clock))
    return true
  }

  /// Derived scalar (plan 05 §3.3): once expectation rows exist, `plannedIncome`
  /// is their live non-held sum (held rides next month). Legacy months with
  /// no rows keep the scalar path untouched.
  private func reconcileDerivedIncome() {
    guard !expectations.isEmpty else { return }
    month.plannedIncome = effectivePlannedIncome
  }

  /// Legacy scalar migration (plan 05 phase 1): months whose income lives
  /// only in `plannedIncome` get one synthesized "Paycheck" row (canonical
  /// deterministic id) so derived math equals the scalar. Silent (no outbox):
  /// every device derives the same row locally; user edits announce via the
  /// normal upsert path. Tombstoned rows suppress re-synthesis (delete wins).
  /// Returns whether state mutated.
  private func migrateLegacyIncome() -> Bool {
    guard expectations.isEmpty, month.plannedIncome != 0 else { return false }
    guard upsertCanonicalExpectation(amount: month.plannedIncome, clock: .distantPast)
    else { return false }
    reconcileDerivedIncome()
    return true
  }

  // MARK: - Funds + assignment map + balancer (plan 06)

  /// Fund flag/target rows for this month (`id` = category id, 1:1;
  /// tombstoned rows included).
  @Published public private(set) var fundStates: [FundState] = []
  /// Fund→account location rows (`id` = fund id, 1:1; tombstone = unassigned).
  @Published public private(set) var fundAssignments: [FundAssignment] = []

  /// Live funds with their categories: flagged, not deleted, category still
  /// in the month. The balancer/worklist/Place UI working set.
  public var liveFunds: [(category: BudgetCategory, state: FundState)] {
    fundStates.compactMap { state in
      guard state.isAlive, let category = findCategory(id: state.id) else { return nil }
      return (category, state)
    }
  }

  public func fundState(for categoryID: UUID) -> FundState? {
    fundStates.first(where: { $0.id == categoryID })
  }

  /// Current Balance (plan 06 §3.1): the category leftover (`remaining`),
  /// derived never stored. `nil` for unknown categories.
  public func fundBalance(categoryID: UUID) -> Int? {
    findCategory(id: categoryID)?.remaining
  }

  /// The live account a fund is assigned to: a live mapping to a
  /// non-tombstoned account. Dangling mappings (deleted account, tombstoned
  /// row) read as unassigned — the fund falls back to the worklist, so
  /// every fund is counted 0× or 1×, never stranded.
  public func assignedAccountID(for fundID: UUID) -> UUID? {
    guard
      let mapping = fundAssignments.first(where: { $0.id == fundID && !$0.tombstone }),
      accounts.contains(where: { $0.id == mapping.accountID && !$0.tombstone })
    else { return nil }
    return mapping.accountID
  }

  /// Step-1 worklist (plan 06 §2.5): live funds with no live mapping.
  public var unassignedFunds: [(category: BudgetCategory, state: FundState)] {
    liveFunds.filter { assignedAccountID(for: $0.state.id) == nil }
  }

  /// Placed balance (plan 06 §3.3): Σ fund balances mapped to the account.
  public func assignedBalance(accountID: UUID) -> Int {
    liveFunds
      .filter { assignedAccountID(for: $0.state.id) == accountID }
      .reduce(0) { $0 + $1.category.remaining }
  }

  /// Balancer difference (plan 06 §2.5): `balance − assigned`. `nil` for
  /// unknown/deleted accounts. Positive = the account holds more than the
  /// assigned funds (room); negative = funds over-assigned.
  public func difference(accountID: UUID) -> Int? {
    guard let balance = currentBalance(accountID: accountID) else { return nil }
    return balance - assignedBalance(accountID: accountID)
  }

  /// Accounts with balancer cards: open accounts plus closed ones still
  /// holding assigned funds.
  public var balancerAccounts: [Account] {
    accounts.filter { account in
      guard !account.tombstone else { return false }
      if account.closedAt == nil { return true }
      return liveFunds.contains(where: { assignedAccountID(for: $0.state.id) == account.id })
    }
  }

  /// Flag/unflag a budget item as a fund (plan 06 phase 1). Creates or
  /// updates the row (`id` = category id); re-flagging revives a tombstoned
  /// row. Unknown categories and negative targets are a no-op. Flagging
  /// forces the category's carryover marker on (leftover carries
  /// month-to-month); unflagging flips only the flag — target/due/favorite
  /// stay as history, and the marker stays.
  public func setFundState(
    categoryID: UUID, isFund: Bool, targetAmount: Int? = nil,
    dueDate: Date? = nil, isFavorite: Bool = false
  ) {
    guard !isClosed else { return }
    guard findCategory(id: categoryID) != nil else { return }
    if let targetAmount, targetAmount < 0 { return }
    let clock = Date()
    if let idx = fundStates.firstIndex(where: { $0.id == categoryID }) {
      let cur = fundStates[idx]
      if isFund {
        guard
          !cur.isFund || cur.targetAmount != targetAmount
            || cur.dueDate != dueDate || cur.isFavorite != isFavorite || cur.tombstone
        else { return }
        fundStates[idx].isFund = true
        fundStates[idx].targetAmount = targetAmount
        fundStates[idx].dueDate = dueDate
        fundStates[idx].isFavorite = isFavorite
        fundStates[idx].tombstone = false
      } else {
        // Unmake: flag off only (history preserved by construction).
        guard cur.isFund || cur.tombstone else { return }
        fundStates[idx].isFund = false
        fundStates[idx].tombstone = false
      }
      fundStates[idx].updatedAt = max(clock, cur.updatedAt.addingTimeInterval(0.001))
    } else {
      guard isFund else { return }
      fundStates.append(FundState(
        id: categoryID, isFund: true, targetAmount: targetAmount,
        dueDate: dueDate, isFavorite: isFavorite, updatedAt: clock))
    }
    if isFund {
      mutateCategory(id: categoryID) { $0.carryover = true }
    }
    outbox.append(.fund(fundStates.first(where: { $0.id == categoryID })!), monthKey: month.monthKey)
    persistSnapshot()
  }

  /// Save one account's fund set atomically (plan 06 phase 2 — the Assign
  /// Funds sheet contract): the EXACT `fundIDs` set (intersected with live
  /// funds) becomes assigned here; funds previously here but now missing
  /// unassign. One outbox batch + one snapshot write no matter the count.
  /// Unknown/closed/deleted accounts are a no-op. Returns whether anything
  /// changed.
  @discardableResult
  public func setAssignedFunds(accountID: UUID, fundIDs: [UUID]) -> Bool {
    guard !isClosed else { return false }
    guard accounts.contains(where: {
      $0.id == accountID && !$0.tombstone && $0.closedAt == nil
    }) else { return false }
    let liveIDs = Set(liveFunds.map(\.state.id))
    let wanted = Set(fundIDs).intersection(liveIDs)
    let here = Set(fundAssignments.filter {
      $0.accountID == accountID && !$0.tombstone
    }.map(\.id))
    // Re-pointing a fund mapped elsewhere moves it (1:1 — one owner).
    var changed: [FundAssignment] = []
    let clock = Date()
    for id in wanted where !here.contains(id) {
      if let idx = fundAssignments.firstIndex(where: { $0.id == id }) {
        fundAssignments[idx].accountID = accountID
        fundAssignments[idx].tombstone = false
        fundAssignments[idx].updatedAt = max(
          clock, fundAssignments[idx].updatedAt.addingTimeInterval(0.001))
      } else {
        fundAssignments.append(FundAssignment(id: id, accountID: accountID, updatedAt: clock))
      }
      changed.append(fundAssignments.first(where: { $0.id == id })!)
    }
    for id in here where !wanted.contains(id) {
      if let idx = fundAssignments.firstIndex(where: { $0.id == id }) {
        fundAssignments[idx].tombstone = true
        fundAssignments[idx].updatedAt = max(
          clock, fundAssignments[idx].updatedAt.addingTimeInterval(0.001))
        changed.append(fundAssignments[idx])
      }
    }
    guard !changed.isEmpty else { return false }
    outbox.append(
      contentsOf: changed.map { (.fundAssignment($0), month.monthKey) })
    persistSnapshot()
    return true
  }

  /// Unassign one fund (back to the worklist). Unknown ids and already
  /// unassigned funds are a no-op. Returns whether anything changed.
  @discardableResult
  public func unassignFund(_ fundID: UUID) -> Bool {
    guard !isClosed else { return false }
    guard let idx = fundAssignments.firstIndex(where: { $0.id == fundID && !$0.tombstone })
    else { return false }
    fundAssignments[idx].tombstone = true
    fundAssignments[idx].updatedAt = max(
      Date(), fundAssignments[idx].updatedAt.addingTimeInterval(0.001))
    outbox.append(.fundAssignment(fundAssignments[idx]), monthKey: month.monthKey)
    persistSnapshot()
    return true
  }

  // MARK: - Remote apply (v2 blind sync: no outbox append)

  /// Apply a change received from the blind relay WITHOUT re-enqueueing it
  /// (remote changes are already acknowledged by the relay). Idempotent:
  /// - `.income` sets absolute (last-writer-wins, v1).
  /// - `.plan` sets absolute when the category exists (unknown ids ignored).
  /// - `.cover` reuses the local defensive clamp; already-applied moves
  ///   clamp to a no-op naturally. Cover idempotency across re-delivery is
  ///   guaranteed by the engine's applied version-map — each envelope id
  ///   applies once, so a re-delivered cover never double-moves.
  /// - `.transaction` upserts by id, last-writer-wins on `updatedAt` (ties
  ///   keep the stored row, so a re-delivered envelope never double-counts
  ///   `spent`). A newer remote version replaces the row with a spent-delta
  ///   adjustment; an older-or-equal one is skipped. Two devices editing the
  ///   same transaction offline converge on the single newest version.
  ///   A live version older-or-equal to a recorded tombstone is skipped
  ///   (delete wins); a strictly newer one resurrects the row (restore wins)
  ///   and clears the tombstone. Concurrent clear/trash/restore therefore
  ///   converge deterministically on both devices.
  /// - `.deleteTransaction` records a tombstone and drops the row (idempotent;
  ///   `spent` is historical and untouched — flags never move totals).
  /// - `.structure` adopts the whole-month payload when newer than
  ///   `structureVersion` (ties keep stored), preserving local `spent` by id
  ///   and filtering tombstoned ids — same idempotent contract as above.
  /// A `monthKey` that does not match this store's month is ignored (each
  /// `BudgetStore` owns one month file; cross-month payloads go to the
  /// engine's deferred queue).
  /// A `monthKey` that does not match this store's month is ignored (each
  /// `BudgetStore` owns one month file; cross-month payloads go to the
  /// engine's deferred queue).
  public func applyRemoteChange(monthKey: String, change: OutboxChange) {
    var noHint: BatchIndex? = nil
    guard applyOneInMemory(monthKey: monthKey, change: change, indexHint: &noHint) else {
      return
    }
    persistSnapshot()
  }

  /// Apply a batch of remote changes for `monthKey` in memory, then persist
  /// the snapshot ONCE. Only entries matching `monthKey` (and this store's
  /// month) mutate state; others are skipped. Throws on snapshot-write
  /// failure — the caller (engine) must then retain the envelopes and NOT
  /// advance its cursor/applied map, so the batch retries intact.
  /// Returns the number of newly-applied envelopes (row-level LWW ties that
  /// converge without mutating still count — the relay will not resend them).
  @discardableResult
  public func applyRemoteBatch(
    _ batch: [(monthKey: String, change: OutboxChange)], monthKey: String
  ) throws -> Int {
    // Force a uniquely-referenced buffer once: per-row appends/replaces
    // below must not trip copy-on-write per envelope (the snapshot buffer
    // is shared with the decoded snapshot), or a 500-envelope page pays
    // 500 full-array copies. Likewise the id→index hint below keeps the
    // LWW existence check O(1) per envelope instead of a linear scan.
    transactions = Array(transactions)
    var hint: BatchIndex? = BatchIndex(transactions: transactions)
    var applied = 0
    for (scope, change) in batch {
      guard scope == monthKey else { continue }
      if applyOneInMemory(monthKey: scope, change: change, indexHint: &hint) {
        applied += 1
      }
    }
    guard applied > 0 else { return 0 }
    try persistSnapshotThrowing()
    return applied
  }

  /// Id→index hint for batch applies (plan 09 perf): keeps the LWW
  /// existence check O(1) per envelope. Entries are verified against the
  /// live array on use (`transactions[i].id == id`), so appends, replaces,
  /// and index-shifting deletes stay correct — a stale entry just falls
  /// back to a linear scan and refreshes.
  private struct BatchIndex {
    var byID: [UUID: Int]
    /// Whether a miss is authoritatively absent. An index-shifting delete
    /// (expunge) clears this: later lookups fall back to a linear scan and
    /// refresh until the map is rebuilt. Appends/replaces never shift.
    var authoritative: Bool

    init(transactions: [BudgetTransaction]) {
      // Last-wins, like the other derived caches (see `synthesizeMissingPayees`).
      byID = Dictionary(
        transactions.indices.map { (transactions[$0].id, $0) },
        uniquingKeysWith: { _, new in new })
      authoritative = true
    }

    mutating func index(of id: UUID, in transactions: [BudgetTransaction]) -> Int? {
      if let i = byID[id], i < transactions.count, transactions[i].id == id {
        return i
      }
      // Complete map + verified miss = authoritatively absent (no scan).
      if authoritative { return nil }
      if let i = transactions.firstIndex(where: { $0.id == id }) {
        byID[id] = i
        return i
      }
      return nil
    }

    mutating func noteAppended(id: UUID, at index: Int) {
      byID[id] = index
    }

    mutating func noteRemoved(id: UUID) {
      byID.removeValue(forKey: id)
      authoritative = false
    }
  }

  /// Single transaction lookup for a batch: the hint when present
  /// (authoritative, O(1)), else a linear scan.
  private func batchLookup(id: UUID, hint: inout BatchIndex?) -> Int? {
    if hint != nil { return hint?.index(of: id, in: transactions) }
    return transactions.firstIndex(where: { $0.id == id })
  }

  /// In-memory apply without persistence. Returns true when state mutated
  /// (caller decides whether to persist). Wrong-month entries return false.
  @discardableResult
  private func applyOneInMemory(
    monthKey: String, change: OutboxChange, indexHint: inout BatchIndex?
  ) -> Bool {
    guard monthKey == month.monthKey else { return false }
    // Closed months are immutable (plan 10 §4.3 / plan 11 P0-2): remote
    // month-scoped writes no-op here. Household rows (payee/alias/account)
    // still converge — shared ledgers are not month data. The engine parks
    // these envelopes in the deferred queue for a later reopen (see
    // `SyncEngine.applyRemoteEnvelopes`), so nothing is silently lost.
    if isClosed {
      switch change {
      case .payee, .payeeAlias, .account:
        break
      default:
        return false
      }
    }
    switch change {
    case .income(let cents):
      month.plannedIncome = cents
      // Derived wins when rows exist (a legacy scalar must not clobber
      // line items); pure-scalar months keep the absolute set. Income-only
      // writes never advance `structureVersion`: planned-amount coherence
      // (P1-1) is the structure envelope's job, so a paycheck edit cannot
      // steal a newer structure page's win.
      reconcileDerivedIncome()
      return true
    case .plan(let categoryID, let cents):
      guard findCategory(id: categoryID) != nil else { return false }
      mutateCategory(id: categoryID) { $0.planned = cents }
      structureVersion = max(Date(), structureVersion.addingTimeInterval(0.001))
      return true
    case .cover(let from, let to, let cents):
      guard from != to, cents > 0 else { return false }
      guard let source = findCategory(id: from), let target = findCategory(id: to)
      else { return false }
      let amount = max(0, min(cents, source.remaining, max(0, target.spent - target.planned)))
      guard amount > 0 else { return false }
      mutateCategory(id: from) { $0.planned -= amount }
      mutateCategory(id: to) { $0.planned += amount }
      structureVersion = max(Date(), structureVersion.addingTimeInterval(0.001))
      return true
    case .structure(let payload):
      return applyStructurePayloadInMemory(payload)
    case .transaction(var tx):
      // Transfer in-legs carry negative amounts (signed pair, plan 04/08);
      // ordinary rows stay non-negative.
      guard tx.amountCents >= 0 || tx.transferID != nil else { return false }
      // Split gate, same as the local boundary (plan 08): malformed remote
      // rows (sum/cap/sign, or splits on system rows) never materialize.
      guard validatedSplits(tx.splits, amountCents: tx.amountCents) else { return false }
      if !(tx.splits ?? []).isEmpty {
        guard !tx.isOpeningBalance, tx.transferID == nil else { return false }
        tx.categoryID = nil
      } else if tx.splits?.isEmpty == true {
        tx.splits = nil
      }
      // Acceptance first (cubic PR #10): a tombstoned or LWW-stale payload
      // is rejected BEFORE synthesis, so a stale legacy row can never leave
      // a phantom payee in autocomplete.
      // A tombstone at-or-newer than the live version wins (delete holds);
      // a strictly newer live version resurrects (restore wins) and clears it.
      if let buried = tombstones[tx.id], buried >= tx.updatedAt { return false }
      // Single lookup per envelope (plan 09 perf): synthesis below never
      // moves transaction indices, so the replace site reuses this.
      let existingIdx = batchLookup(id: tx.id, hint: &indexHint)
      if let idx = existingIdx {
        // LWW: stored ties-or-newer win (re-delivery is a no-op).
        guard tx.updatedAt > transactions[idx].updatedAt else { return false }
      }
      // Plan 03 §4.3 old-string synthesis: a payload carrying only a display
      // name attaches its deterministic row silently (no enqueue — remote
      // changes are already acknowledged; ids converge without traffic).
      // A linked-but-unknown id stubs the row from the display string; the
      // real row LWW-wins when its envelope arrives.
      let payeesBefore = payees.count
      let aliasesBefore = aliases.count
      if tx.payeeID == nil {
        var probe = tx
        _ = preparePayeeLink(for: &probe, fillCategory: false, clock: .distantPast, silent: true)
        tx = probe
      } else if tx.payeeID.flatMap({ cachedAliasLookup().all[$0] }) == nil {
        payees.append(Payee(id: tx.payeeID!, name: tx.payee, updatedAt: .distantPast))
        // Ledger mutated: publish the generation, or a later silent
        // lookup in the same batch misses this row and appends a duplicate.
        bumpPayeeLedgerVersion()
      }
      if payees.count != payeesBefore || aliases.count != aliasesBefore {
        savePayeeLedger()
      }
      if let idx = existingIdx, idx < transactions.count,
        transactions[idx].id == tx.id
      {
        // A strictly newer remote row replaces with a spent-delta adjustment.
        let old = transactions[idx]
        bumpSpent(for: old, sign: -1)
        transactions[idx] = tx
        bumpSpent(for: tx, sign: +1)
        indexUpsert(tx)
        if tombstones[tx.id] != nil { tombstones.removeValue(forKey: tx.id) }
        return true
      }
      transactions.append(tx)
      indexHint?.noteAppended(id: tx.id, at: transactions.count - 1)
      bumpSpent(for: tx, sign: +1)
      indexUpsert(tx)
      if tombstones[tx.id] != nil { tombstones.removeValue(forKey: tx.id) }
      return true
    case .deleteTransaction(let id, let at):
      // LWW on the tombstone clock: a newer-or-equal stored row wins (a
      // delayed older delete must never erase a newer edit or restore) —
      // ignore it without recording, so the concurrent newer version is not
      // clobbered when it arrives. Otherwise drop the row via `expunge`
      // (tombstone recorded, unassigned spend preserved).
      if let idx = batchLookup(id: id, hint: &indexHint) {
        guard at > transactions[idx].updatedAt else { return false }
      }
      let removed = expunge(id: id, at: at)
      if removed { indexHint?.noteRemoved(id: id) }
      return removed
    case .payee(let row):
      // Household rows applied at store level (the engine routes them through
      // the registered batch appliers instead). Same LWW rule; the caller
      // persists the snapshot while the ledger write happens here.
      let mutated = applyPayeeInMemory(row)
      if mutated { savePayeeLedger() }
      return mutated
    case .payeeAlias(let row):
      let mutated = applyPayeeAliasInMemory(row)
      if mutated { savePayeeLedger() }
      return mutated
    case .account(let row):
      // Household row applied at store level (the engine routes it through
      // the registered batch applier instead). Same LWW rule.
      let mutated = applyAccountInMemory(row)
      if mutated { saveAccountLedger() }
      return mutated
    case .incomeExpectation(let row):
      // Month-scoped LWW upsert (plan 05 §3.2): a strictly newer row wins
      // (ties keep the stored row, so re-delivery is a no-op); the tombstone
      // rides in-row, so delete-vs-edit converges on the newest clock and a
      // newer edit resurrects. Malformed rows (blank name, non-positive
      // amount — cubic PR #12) never materialize, while dangling categories
      // stay tolerated (received sums transactions, not the category row).
      // Scalar follows derived.
      guard row.monthKey == month.monthKey else { return false }
      guard !row.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        row.expectedAmount > 0
      else { return false }
      if let idx = expectations.firstIndex(where: { $0.id == row.id }) {
        guard row.updatedAt > expectations[idx].updatedAt else { return false }
        expectations[idx] = row
      } else {
        expectations.append(row)
      }
      reconcileDerivedIncome()
      return true
    case .fund(let row):
      // Month-scoped LWW upsert (plan 06 §3.4): ties keep the stored row;
      // the tombstone rides in-row. Dangling rows (category gone from this
      // month file) store harmlessly — derived views skip them.
      // Flagging forces carryover (plan 06 phase 1): a winning live fund row
      // flips the local category marker too, so remote-only flags still
      // carry through rollover previews.
      if let idx = fundStates.firstIndex(where: { $0.id == row.id }) {
        guard row.updatedAt > fundStates[idx].updatedAt else { return false }
        fundStates[idx] = row
      } else {
        fundStates.append(row)
      }
      if row.isFund && !row.tombstone {
        mutateCategory(id: row.id) { $0.carryover = true }
      }
      return true
    case .fundAssignment(let row):
      // Same LWW contract; the 1:1 invariant is structural (`id` = fund id,
      // so a fund can only ever name one account per winning row).
      if let idx = fundAssignments.firstIndex(where: { $0.id == row.id }) {
        guard row.updatedAt > fundAssignments[idx].updatedAt else { return false }
        fundAssignments[idx] = row
      } else {
        fundAssignments.append(row)
      }
      return true
    case .month:
      // Month descriptors apply at the coordinator (`MonthStore`), never
      // the month store: a batch routed here ignores them (the engine only
      // delivers `month` to the registered coordinator applier anyway).
      return false
    }
  }

  // MARK: - Coordinator (plan 10)

  /// Closed-month marker (plan 10): persisted in the snapshot, set by
  /// `MonthStore` on open/close/reopen. Drives the locked badge; edit
  /// rejection is enforced by the coordinator gateway (`MonthStore.edit`),
  /// by every structure/budget mutation's `isClosed` no-op guard, and by
  /// the remote-apply gate in `applyOneInMemory` — so the single-month
  /// layer stays immutable once closed. Published so locked affordances
  /// (`disabled`, hidden actions) react live.
  @Published public private(set) var isClosed: Bool = false

  func setClosedFlag(_ closed: Bool) {
    guard isClosed != closed else { return }
    isClosed = closed
    persistSnapshot()
  }

  /// Replace month structure wholesale (rollover draft creation): groups
  /// (ids preserved for merge-by-id convergence), planned income, zero
  /// actuals handled by the caller (fresh spent). No persist — the caller
  /// persists once at the end of draft creation (single snapshot write);
  /// the caller enqueues sync envelopes.
  func coordinatorReplaceStructure(groups: [CategoryGroup], plannedIncome: Int) {
    month.groups = groups
    month.plannedIncome = plannedIncome
    expectations = []
    fundStates = []
    fundAssignments = []
    structureVersion = Date()
    deletedGroupIDs = [:]
    deletedCategoryIDs = [:]
    persistSnapshot()
  }

  /// Append month-scoped rows without envelopes (rollover cloning): the
  /// caller enqueues the matching `income-expectation` writes. No persist —
  /// see `coordinatorReplaceStructure`.
  func coordinatorAppendExpectations(_ rows: [IncomeExpectation]) {
    expectations.append(contentsOf: rows)
    reconcileDerivedIncome()
  }

  /// Append fund flag rows without envelopes (rollover cloning): the caller
  /// enqueues the matching `fund` writes. Assignments never clone
  /// (locations are month-local). No persist — see above.
  func coordinatorAppendFundStates(_ rows: [FundState]) {
    fundStates.append(contentsOf: rows)
  }

  /// Current structure payload for the coordinator (rollover draft
  /// announce): the draft's groups + tombstone clocks at its
  /// `structureVersion` — the same bytes a later edit would enqueue, so a
  /// peer opening the draft converges without waiting for one. No persist,
  /// no clock bump (the draft's clock is already fresh from
  /// `coordinatorReplaceStructure`).
  func coordinatorCurrentStructurePayload() -> MonthStructure {
    currentStructurePayload(clock: structureVersion)
  }

  /// Materialize a legacy scalar as the draft's canonical expectation row
  /// (P0-2 row-consistency): scalar-only sources carry no rows, so the draft
  /// synthesizes the ONE canonical row (deterministic id per month) against
  /// the draft's first income category when one exists. No-op when the
  /// amount is non-positive, rows already exist, or the draft has no income
  /// category (the scalar path stays — same as the source). Returns the new
  /// row for envelope enqueue, or nil.
  func coordinatorMaterializeScalarIncome(amount: Int) -> IncomeExpectation? {
    guard amount > 0, expectations.isEmpty else { return nil }
    guard let catID = month.groups.first(where: {
      CategoryGroup.isIncomeGroupName($0.name)
    })?.categories.first?.id else { return nil }
    let row = IncomeExpectation(
      id: DeterministicID.uuid(domain: "income-expectation", key: month.monthKey),
      incomeCategoryID: catID, monthKey: month.monthKey, name: "Paycheck",
      expectedAmount: amount, updatedAt: .distantPast)
    expectations.append(row)
    reconcileDerivedIncome()
    return row
  }

  /// Persist for the coordinator (draft creation writes outside any single
  /// mutation helper).
  func saveSnapshotForCoordinator() {
    persistSnapshot()
  }

  // MARK: - Persistence

  private func persistSnapshot() {
    do {
      try persistSnapshotThrowing()
    } catch {
      // Offline-first: keep in-memory state; a production build would
      // surface this via logging/telemetry.
    }
  }

  private func persistSnapshotThrowing() throws {
    let data = try JSONEncoder().encode(
      Snapshot(
        month: month, transactions: transactions, tombstones: tombstones,
        expungedUnassignedCents: expungedUnassignedCents,
        expectations: expectations, fundStates: fundStates,
        fundAssignments: fundAssignments, closed: isClosed,
        structureVersion: structureVersion,
        deletedGroupIDs: deletedGroupIDs.map { TombstoneMark(id: $0.key, at: $0.value) }
          .sorted(by: { $0.id.uuidString < $1.id.uuidString }),
        deletedCategoryIDs: deletedCategoryIDs.map { TombstoneMark(id: $0.key, at: $0.value) }
          .sorted(by: { $0.id.uuidString < $1.id.uuidString })))
    try data.write(to: fileURL, options: .atomic)
  }

  private struct Snapshot: Codable {
    var month: BudgetMonth
    var transactions: [BudgetTransaction]
    /// Added in plan 02; missing in older files → empty (no tombstones yet).
    var tombstones: [UUID: Date]
    /// Added in plan 02; missing in older files → 0 (nothing expunged yet).
    var expungedUnassignedCents: Int
    /// Added in plan 05; missing in older files → [] (migration synthesizes).
    var expectations: [IncomeExpectation]
    /// Added in plan 06; missing in older files → [] (absence = not a fund).
    var fundStates: [FundState]
    /// Added in plan 06; missing in older files → [] (all funds unassigned).
    var fundAssignments: [FundAssignment]
    /// Added in plan 10; missing in older files → false (open).
    var closed: Bool
    /// Added in plan 11; missing in older files → distantPast (any structure
    /// page wins once) with empty tombstone sets.
    var structureVersion: Date
    var deletedGroupIDs: [TombstoneMark]
    var deletedCategoryIDs: [TombstoneMark]

    init(
      month: BudgetMonth, transactions: [BudgetTransaction],
      tombstones: [UUID: Date] = [:], expungedUnassignedCents: Int = 0,
      expectations: [IncomeExpectation] = [],
      fundStates: [FundState] = [], fundAssignments: [FundAssignment] = [],
      closed: Bool = false, structureVersion: Date = .distantPast,
      deletedGroupIDs: [TombstoneMark] = [], deletedCategoryIDs: [TombstoneMark] = []
    ) {
      self.month = month
      self.transactions = transactions
      self.tombstones = tombstones
      self.expungedUnassignedCents = expungedUnassignedCents
      self.expectations = expectations
      self.fundStates = fundStates
      self.fundAssignments = fundAssignments
      self.closed = closed
      self.structureVersion = structureVersion
      self.deletedGroupIDs = deletedGroupIDs
      self.deletedCategoryIDs = deletedCategoryIDs
    }

    private enum CodingKeys: String, CodingKey {
      case month, transactions, tombstones, expungedUnassignedCents, expectations,
        fundStates, fundAssignments, closed, structureVersion, deletedGroupIDs,
        deletedCategoryIDs
    }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      month = try c.decode(BudgetMonth.self, forKey: .month)
      transactions = try c.decode([BudgetTransaction].self, forKey: .transactions)
      tombstones = try c.decodeIfPresent([UUID: Date].self, forKey: .tombstones) ?? [:]
      expungedUnassignedCents =
        try c.decodeIfPresent(Int.self, forKey: .expungedUnassignedCents) ?? 0
      expectations =
        try c.decodeIfPresent([IncomeExpectation].self, forKey: .expectations) ?? []
      fundStates =
        try c.decodeIfPresent([FundState].self, forKey: .fundStates) ?? []
      fundAssignments =
        try c.decodeIfPresent([FundAssignment].self, forKey: .fundAssignments) ?? []
      closed = try c.decodeIfPresent(Bool.self, forKey: .closed) ?? false
      structureVersion =
        try c.decodeIfPresent(Date.self, forKey: .structureVersion) ?? .distantPast
      deletedGroupIDs = try c.decodeTombstoneMarks(forKey: .deletedGroupIDs)
      deletedCategoryIDs = try c.decodeTombstoneMarks(forKey: .deletedCategoryIDs)
    }
  }

  /// Ordinary local save: enqueue + persist the FULL snapshot (including
  /// tombstones and the expunge ledger — a partial encode here would discard
  /// them and let old transactions resurrect after restart).
  private func save(enqueue change: OutboxChange) {
    outbox.append(change, monthKey: month.monthKey)
    persistSnapshot()
  }

  private func load() {
    guard let data = try? Data(contentsOf: fileURL) else { return }
    do {
      let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
      month = snapshot.month
      transactions = snapshot.transactions
      tombstones = snapshot.tombstones
      expungedUnassignedCents = snapshot.expungedUnassignedCents
      expectations = snapshot.expectations
      fundStates = snapshot.fundStates
      fundAssignments = snapshot.fundAssignments
      isClosed = snapshot.closed
      structureVersion = snapshot.structureVersion
      deletedGroupIDs = Dictionary(
        snapshot.deletedGroupIDs.map { ($0.id, $0.at) },
        uniquingKeysWith: { max($0, $1) })
      deletedCategoryIDs = Dictionary(
        snapshot.deletedCategoryIDs.map { ($0.id, $0.at) },
        uniquingKeysWith: { max($0, $1) })
    } catch {
      // Preserve the corrupt file for forensics; the next successful save
      // replaces only the live file, never the `.corrupt-*` copy.
      lastLoadError = "Could not read \(fileURL.lastPathComponent): \(error.localizedDescription)"
      moveAside(fileURL)
    }
  }

  private func findCategory(id: UUID) -> BudgetCategory? {
    month.groups.flatMap(\.categories).first { $0.id == id }
  }

  private func mutateCategory(id: UUID, _ f: (inout BudgetCategory) -> Void) {
    for gi in month.groups.indices {
      if let ci = month.groups[gi].categories.firstIndex(where: { $0.id == id }) {
        f(&month.groups[gi].categories[ci])
        return
      }
    }
  }
}

/// Canonical entity names for the generic blind sync (plan 07).
///
/// Entities ride INSIDE the sealed payload — the plaintext envelope always
/// says `legacyOutbox`, so the relay learns nothing new (blindness
/// preserved). The store derives an entry's entity from its change at
/// `append`; the engine dispatches sealed payloads through its applier
/// registry by that same name.
public enum SyncEntity {
  /// One row per transaction id; tombstones included.
  public static let transaction = "transaction"
  /// Month-plan singletons (income/plan/cover share one snapshot).
  public static let budget = "budget"
  /// Canonical payee rows (plan 03). Household-scoped (monthKey nil).
  public static let payee = "payee"
  /// Raw-name → payee alias rows (plan 03). Household-scoped.
  public static let payeeAlias = "payee-alias"
  /// Manual account rows (plan 04). Household-scoped (monthKey nil).
  public static let account = "account"
  /// Planned-income rows (plan 05). Month-scoped like transactions.
  public static let incomeExpectation = "income-expectation"
  /// Fund flag/target rows (plan 06). Month-scoped like transactions.
  public static let fund = "fund"
  /// Fund→account map rows (plan 06). Month-scoped like transactions.
  public static let fundAssignment = "fund-assignment"
  /// Month descriptors (plan 10). Household-scoped (monthKey nil): the
  /// registry route only (unregistered peers preserve without applying).
  public static let month = "month"

  /// Month-scoped entities (plan 07 + plan 05 + plan 06): default to the
  /// current-month store routing (and the off-month deferred queue) with no
  /// registration needed. Household entities route only through registered
  /// appliers.
  public static func isMonthScoped(_ entity: String) -> Bool {
    entity == transaction || entity == budget || entity == incomeExpectation
      || entity == fund || entity == fundAssignment
  }
  /// Legacy marker: v1 payloads predate entities, so the engine derives the
  /// entity from the change instead (see `entity(for:)`).
  public static let legacyOutbox = "outbox"

  public static func entity(for change: OutboxChange) -> String {
    switch change {
    case .transaction, .deleteTransaction:
      return transaction
    case .income, .plan, .cover, .structure:
      return budget
    case .payee:
      return payee
    case .payeeAlias:
      return payeeAlias
    case .account:
      return account
    case .incomeExpectation:
      return incomeExpectation
    case .fund:
      return fund
    case .fundAssignment:
      return fundAssignment
    case .month:
      return month
    }
  }
}

/// Durable FIFO of changes not yet acknowledged by the shim (plan 07).
///
/// Generic entries: stable envelope `id` (assigned at `append`, so a retry
/// re-sends identical ids instead of minting dupes), `entity` for applier
/// dispatch, optional `monthKey` (`nil` = household-scoped; every current
/// entity is month-scoped), and the opaque `change`. `pending` derives the
/// plain changes so callers that drain `[OutboxChange]` are unaffected.
public final class OutboxStore: ObservableObject {
  @Published private var stored: [OutboxEntry] = []
  /// Set when persisting the outbox fails; the mutation stays in memory.
  @Published public private(set) var lastPersistError: String?
  /// Set when the on-disk outbox fails to decode (file moved aside, see `load()`).
  @Published public private(set) var lastLoadError: String?

  /// Plain changes in FIFO order (derived from the stored entries).
  public var pending: [OutboxChange] { stored.map(\.change) }
  /// Month scope parallel to `pending` (same indices; `nil` = household).
  public var monthKeys: [String?] { stored.map(\.monthKey) }
  /// Stable envelope ids parallel to `pending` (same indices).
  /// `SyncEngine.seal` reuses them so a retry is idempotent (no server dupes).
  public var envelopeIds: [UUID] { stored.map(\.id) }
  /// Full generic entries in FIFO order.
  public var entries: [OutboxEntry] { stored }

  private let fileURL: URL

  public init(directory: URL) {
    self.fileURL = directory.appendingPathComponent("outbox.json")
    load()
  }

  public func append(_ change: OutboxChange) {
    append(change, monthKey: "")
  }

  public func append(_ change: OutboxChange, monthKey: String) {
    stored.append(
      OutboxEntry(
        entity: SyncEntity.entity(for: change),
        monthKey: monthKey.isEmpty ? nil : monthKey,
        change: change))
    persist()
  }

  /// Append a batch of changes with ONE file write (plan 02: emptying the
  /// trash enqueues one tombstone per trashed row without N rewrites).
  public func append(contentsOf batch: [(change: OutboxChange, monthKey: String)]) {
    for item in batch {
      stored.append(
        OutboxEntry(
          entity: SyncEntity.entity(for: item.change),
          monthKey: item.monthKey.isEmpty ? nil : item.monthKey,
          change: item.change))
    }
    persist()
  }

  public func removeFirst(_ count: Int) {
    stored.removeFirst(min(count, stored.count))
    persist()
  }

  private func persist() {
    do {
      let data = try JSONEncoder().encode(stored)
      try data.write(to: fileURL, options: .atomic)
      lastPersistError = nil
    } catch {
      lastPersistError = error.localizedDescription
    }
  }

  private func load() {
    guard let data = try? Data(contentsOf: fileURL) else { return }
    do {
      // Current shape first; v1 `[EnvelopedChange]` rows map in (ids minted
      // for rows missing them, entities derived, `""` scope → household).
      // Migrated rows persist immediately: minted ids must survive a
      // restart before the first sync, or a reseal would mint fresh ids and
      // create duplicate relay entries.
      if let current = try? JSONDecoder().decode([OutboxEntry].self, from: data) {
        stored = current
        return
      }
      let v1 = try JSONDecoder().decode([EnvelopedChange].self, from: data)
      stored = v1.map { row in
        OutboxEntry(
          id: row.envelopeId ?? UUID(),
          entity: SyncEntity.entity(for: row.change),
          monthKey: row.monthKey.isEmpty ? nil : row.monthKey,
          change: row.change,
          updatedAt: .distantPast)
      }
      if v1.contains(where: { $0.envelopeId == nil }) { persist() }
    } catch {
      // Legacy `[OutboxChange]` files also land here; acceptable for the
      // skeleton — start empty and preserve the file for forensics.
      lastLoadError = "Could not read \(fileURL.lastPathComponent): \(error.localizedDescription)"
      stored = []
      moveAside(fileURL)
    }
  }
}

/// One generic outbox entry (plan 07 §3): stable envelope `id`, dispatch
/// `entity`, optional `monthKey` (`nil` = household-scoped), opaque change,
/// and local mutation time. Monotonic `Codable`: decoders tolerate the shape
/// they know; the engine derives anything older.
public struct OutboxEntry: Codable, Equatable, Identifiable {
  public let id: UUID
  public var entity: String
  public var monthKey: String?
  public var change: OutboxChange
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), entity: String, monthKey: String? = nil,
    change: OutboxChange, updatedAt: Date = Date()
  ) {
    self.id = id
    self.entity = entity
    self.monthKey = monthKey
    self.change = change
    self.updatedAt = updatedAt
  }
}

public enum OutboxChange: Codable, Equatable {
  case income(Int)
  case plan(categoryID: UUID, cents: Int)
  case cover(from: UUID, to: UUID, cents: Int)
  /// Whole-month structure upsert (plan 11): group/category membership,
  /// names, order, planned amounts, hidden flags. LWW on the payload's
  /// `updatedAt` against the snapshot's `structureVersion`; spent is
  /// preserved by id on adopt (never authoritative here). Deletes converge
  /// via the in-payload tombstone id sets. Month-scoped, `budget` entity —
  /// same pipeline as income/plan/cover, no new sync machinery.
  case structure(MonthStructure)
  case transaction(BudgetTransaction)
  /// Tombstone write from `emptyTrash` (plan 02): permanently drop `id`.
  /// `at` is the tombstone clock — LWW against concurrent live versions.
  case deleteTransaction(id: UUID, at: Date)
  /// Canonical payee row upsert (plan 03): tombstone rides in-row, LWW on
  /// the row's `updatedAt`. Household-scoped (monthKey nil).
  case payee(Payee)
  /// Raw-name → payee alias upsert (plan 03). Household-scoped.
  case payeeAlias(PayeeAlias)
  /// Manual account row upsert (plan 04): close/reopen/delete are field
  /// edits on this same envelope. Household-scoped (monthKey nil).
  case account(Account)
  /// Planned-income row upsert (plan 05): create/update/delete/hold are
  /// field edits on this same envelope; the tombstone rides in-row, LWW on
  /// the row's `updatedAt`. Month-scoped (monthKey = owning month).
  case incomeExpectation(IncomeExpectation)
  /// Fund flag/target row upsert (plan 06): flag/target/due/favorite edits
  /// are field edits on this same envelope; the tombstone rides in-row, LWW
  /// on the row's `updatedAt`. Month-scoped.
  case fund(FundState)
  /// Fund→account map row upsert (plan 06): assign/reassign/unassign are
  /// field edits on this same envelope (unassign = tombstoned row), LWW on
  /// the row's `updatedAt`. Month-scoped. (Single cases rather than the
  /// plan's `setFundState / assignFund / unassignFund` trio — same pattern
  /// as 03/04/05: fewer envelopes, same semantics.)
  case fundAssignment(FundAssignment)
  /// Month descriptor upsert (plan 10): draft/open/closed transitions,
  /// LWW on the row's `updatedAt` with closed-wins-on-tie (closes are
  /// never lost). Household-scoped (monthKey nil): descriptors are
  /// household state, not month-file state.
  case month(MonthDescriptor)
}

/// V1 outbox file shape (pre-plan-07): month scope + change + optional stable
/// id. `OutboxStore.load` maps these into generic `OutboxEntry` rows; the
/// type stays so old files keep decoding.
public struct EnvelopedChange: Codable, Equatable {
  public var monthKey: String
  public var change: OutboxChange
  public var envelopeId: UUID?

  public init(monthKey: String, change: OutboxChange, envelopeId: UUID? = nil) {
    self.monthKey = monthKey
    self.change = change
    self.envelopeId = envelopeId
  }

  /// Stable id, defaulting to a fresh UUID only for in-memory v1 rows
  /// decoded without one (migration mints a replacement at load instead).
  var envelopeIdValue: UUID {
    envelopeId ?? UUID()
  }

  private enum CodingKeys: String, CodingKey {
    case monthKey, change, envelopeId
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    monthKey = try c.decode(String.self, forKey: .monthKey)
    change = try c.decode(OutboxChange.self, forKey: .change)
    envelopeId = try c.decodeIfPresent(UUID.self, forKey: .envelopeId)
  }
}

/// Move a corrupt file aside as `<name>.corrupt-<epoch>` for forensics.
/// Callers keep serving fresh/empty state from the live path.
func moveAside(_ url: URL) {
  let stamp = Int(Date().timeIntervalSince1970)
  let dst = url.deletingLastPathComponent()
    .appendingPathComponent("\(url.lastPathComponent).corrupt-\(stamp)")
  try? FileManager.default.moveItem(at: url, to: dst)
}

extension Array {
  /// Fixed-size slices (last slice may be short). Empty input → no slices.
  /// Backs the plan-09 200-cap chunked bulk writes. File-local: the only
  /// caller is `BudgetStore`.
  fileprivate func chunked(into size: Int) -> [[Element]] {
    guard size > 0, !isEmpty else { return [] }
    return stride(from: 0, to: count, by: size).map {
      Array(self[$0..<Swift.min($0 + size, count)])
    }
  }
}
