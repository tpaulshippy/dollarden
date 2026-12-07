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
  public private(set) var tombstones: [UUID: Date] = [:]
  /// Expunged uncategorized spend (plan 02): `spent` folded into categories
  /// survives emptying the trash (it lives on the category), but unassigned
  /// spend lives ONLY in `transactions` — without this ledger, expunging an
  /// uncategorized row would refund it in the Budget summary. Credited on
  /// every expunge (local `emptyTrash` and remote tombstones alike);
  /// surfaced in the summary as historical spend. Persisted in the snapshot.
  public private(set) var expungedUnassignedCents: Int = 0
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
    load()
    loadPayeeLedger()
    loadAccountLedger()
    if synthesizeMissingPayees() { persistSnapshot() }
    if migrateLegacyIncome() { persistSnapshot() }
  }

  // MARK: - Mutations (offline-first: persist + enqueue)

  public func setPlannedIncome(_ cents: Int) {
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
    mutateCategory(id: categoryID) { $0.planned = cents }
    save(enqueue: .plan(categoryID: categoryID, cents: cents))
  }

  /// Move planned money from one category to another (cover overspending).
  ///
  /// Defensive clamp (signature stays non-throwing; UI validates independently):
  /// `amount = max(0, min(cents, source.remaining, max(0, target.spent - target.planned)))`.
  /// Same-category or non-positive results are a no-op (nothing enqueued).
  public func coverOverspending(from sourceID: UUID, to targetID: UUID, cents: Int) {
    guard sourceID != targetID, cents > 0 else { return }
    guard let source = findCategory(id: sourceID), let target = findCategory(id: targetID)
    else { return }
    let amount = max(0, min(cents, source.remaining, max(0, target.spent - target.planned)))
    guard amount > 0 else { return }
    mutateCategory(id: sourceID) { $0.planned -= amount }
    mutateCategory(id: targetID) { $0.planned += amount }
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
    save(enqueue: .transaction(next))
    return true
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

  /// Mark a transaction cleared/uncleared. Unknown ids are a no-op. The
  /// stamp is monotonic (never ties or steps back — see `updateTransaction`).
  public func setCleared(id: UUID, cleared: Bool) {
    guard let idx = transactions.firstIndex(where: { $0.id == id }) else { return }
    guard transactions[idx].cleared != cleared else { return }
    var next = transactions[idx]
    next.cleared = cleared
    next.updatedAt = max(Date(), next.updatedAt.addingTimeInterval(0.001))
    transactions[idx] = next
    save(enqueue: .transaction(next))
  }

  /// Move a transaction to the trash (restorable; syncs as a field edit).
  /// Already-trashed or unknown ids are a no-op. Trash-time doubles as the
  /// mutation clock and advances monotonically (see `updateTransaction`).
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
      writes.append((.transaction(next), month.monthKey))
    }
    guard !writes.isEmpty else { return }
    outbox.append(contentsOf: writes)
    persistSnapshot()
  }

  /// Trash many (plan 08 phase 4 — the multi-select contract): skips unknown
  /// and already-trashed ids; transfer legs drag their partners (same
  /// atomicity as the singular path). One outbox batch + one snapshot write
  /// no matter the count. Returns how many rows moved.
  @discardableResult
  public func trashTransactions(ids: [UUID]) -> Int {
    var targets = Set<Int>()
    for id in ids {
      guard let idx = transactions.firstIndex(where: { $0.id == id }) else { continue }
      targets.insert(idx)
      if let partnerID = transactions[idx].transferID,
        let pIdx = transactions.firstIndex(where: { $0.id == partnerID }), pIdx != idx
      {
        targets.insert(pIdx)
      }
    }
    var writes: [(change: OutboxChange, monthKey: String)] = []
    for i in targets.sorted() {
      guard transactions[i].deletedAt == nil else { continue }
      var next = transactions[i]
      next.deletedAt = max(Date(), next.updatedAt.addingTimeInterval(0.001))
      next.updatedAt = next.deletedAt!
      transactions[i] = next
      writes.append((.transaction(next), month.monthKey))
    }
    guard !writes.isEmpty else { return 0 }
    outbox.append(contentsOf: writes)
    persistSnapshot()
    return writes.count
  }

  /// Restore many (plan 08 phase 4): skips unknown, alive, and expunged ids;
  /// transfer legs restore their trashed partners. One outbox batch + one
  /// snapshot write. Returns how many rows moved.
  @discardableResult
  public func restoreTransactions(ids: [UUID]) -> Int {
    var targets = Set<Int>()
    for id in ids {
      guard let idx = transactions.firstIndex(where: { $0.id == id }) else { continue }
      targets.insert(idx)
      if let partnerID = transactions[idx].transferID,
        let pIdx = transactions.firstIndex(where: { $0.id == partnerID }), pIdx != idx
      {
        targets.insert(pIdx)
      }
    }
    var writes: [(change: OutboxChange, monthKey: String)] = []
    for i in targets.sorted() {
      guard transactions[i].deletedAt != nil else { continue }
      var next = transactions[i]
      next.deletedAt = nil
      next.updatedAt = max(Date(), next.updatedAt.addingTimeInterval(0.001))
      transactions[i] = next
      writes.append((.transaction(next), month.monthKey))
    }
    guard !writes.isEmpty else { return 0 }
    outbox.append(contentsOf: writes)
    persistSnapshot()
    return writes.count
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
    let live = Dictionary(
      uniqueKeysWithValues: payees.filter { !$0.tombstone }.map { ($0.id, $0) })
    for alias in aliases where !alias.tombstone && alias.match == .exact {
      guard live[alias.payeeID] != nil else { continue }
      if alias.pattern.compare(needle, options: .caseInsensitive) == .orderedSame {
        return live[alias.payeeID]
      }
    }
    let contains = aliases.filter { !$0.tombstone && $0.match == .contains }
      .sorted { $0.position < $1.position }
    for alias in contains {
      guard let target = live[alias.payeeID], !alias.pattern.isEmpty else { continue }
      if needle.localizedCaseInsensitiveContains(alias.pattern) { return target }
    }
    return nil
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
    if let idx = payees.firstIndex(where: { $0.id == id }) {
      // Resurrect a tombstoned row explicitly (merge undo path reuses
      // `restorePayee`; this only fires when silent synthesis meets a
      // tombstone, which keeps the tombstone — history stays deleted).
      // Monotonic clock (see `setPayeeFavorite`).
      if !silent, payees[idx].tombstone {
        payees[idx].tombstone = false
        payees[idx].name = trimmed
        payees[idx].updatedAt = max(clock, payees[idx].updatedAt.addingTimeInterval(0.001))
        sidecars.append(.payee(payees[idx]))
      }
    } else {
      let row = Payee(id: id, name: trimmed, updatedAt: clock)
      payees.append(row)
      sidecars.append(.payee(row))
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
  /// Returns true when state mutated (caller persists).
  @discardableResult
  private func synthesizeMissingPayees() -> Bool {
    var mutated = false
    for i in transactions.indices {
      guard transactions[i].payeeID == nil else { continue }
      let raw = (transactions[i].importedName ?? transactions[i].payee)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !raw.isEmpty else { continue }
      var tx = transactions[i]
      _ = preparePayeeLink(for: &tx, fillCategory: false, clock: .distantPast, silent: true)
      transactions[i] = tx
      mutated = true
    }
    if mutated { savePayeeLedger() }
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
    for i in transactions.indices where transactions[i].payeeID == loserID {
      transactions[i].payeeID = winnerID
      transactions[i].payee = winner.name
      transactions[i].updatedAt = max(at, transactions[i].updatedAt.addingTimeInterval(0.001))
      txWrites.append(.transaction(transactions[i]))
    }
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
        return true
      }
      if row.updatedAt == stored.updatedAt, row != stored,
        row.updatedAt == .distantPast, row.name < stored.name
      {
        payees[idx] = row
        return true
      }
      return false
    }
    payees.append(row)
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
        return true
      }
      if row.updatedAt == stored.updatedAt, row != stored,
        row.updatedAt == .distantPast, row.pattern < stored.pattern
      {
        aliases[idx] = row
        return true
      }
      return false
    }
    aliases.append(row)
    return true
  }

  /// Household batch applier for `entity: "payee"` (plan 03 §4.3): LWW-upsert
  /// every row, then persist the ledger ONCE. Idempotent under full
  /// re-application (ties skip), satisfying the engine's at-least-once
  /// contract. Month scope is ignored — payees are household-shared.
  public func applyPayeeBatch(_ items: [(monthKey: String?, change: OutboxChange)]) throws {
    var mutated = false
    for (_, change) in items {
      if case .payee(let row) = change {
        mutated = applyPayeeInMemory(row) || mutated
      }
    }
    guard mutated else { return }
    try savePayeeLedgerThrowing()
  }

  /// Household batch applier for `entity: "payee-alias"`. Same contract as
  /// `applyPayeeBatch`.
  public func applyPayeeAliasBatch(_ items: [(monthKey: String?, change: OutboxChange)]) throws {
    var mutated = false
    for (_, change) in items {
      if case .payeeAlias(let row) = change {
        mutated = applyPayeeAliasInMemory(row) || mutated
      }
    }
    guard mutated else { return }
    try savePayeeLedgerThrowing()
  }

  /// Registry appliers for this store (plan 07 §3 + plan 03 §4.3). The app
  /// root calls this whenever it builds a fresh engine/store pair so household
  /// entities dispatch to the CURRENT store (never a stale rebuild).
  public func registerSyncEntities(on engine: SyncEngine) {
    engine.registerEntityApplier(SyncEntity.payee) { [self] items in
      try self.applyPayeeBatch(items)
    }
    engine.registerEntityApplier(SyncEntity.payeeAlias) { [self] items in
      try self.applyPayeeAliasBatch(items)
    }
    engine.registerEntityApplier(SyncEntity.account) { [self] items in
      try self.applyAccountBatch(items)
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
    outbox.append(
      contentsOf: [(.account(row), ""), (.transaction(opening), month.monthKey)])
    saveAccountLedger()
    persistSnapshot()
    return row.id
  }

  /// Rename edits `nickname` only (plan 04 §3); blank names are a no-op and
  /// `institutionName` never changes implicitly.
  public func renameAccount(id: UUID, nickname: String) {
    guard let idx = accounts.firstIndex(where: { $0.id == id && !$0.tombstone }) else {
      return
    }
    let name = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, accounts[idx].nickname != name else { return }
    accounts[idx].nickname = name
    accounts[idx].updatedAt = Date()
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
    accounts[idx].updatedAt = Date()
    outbox.append(.account(accounts[idx]), monthKey: "")
    saveAccountLedger()
  }

  /// Close an account (plan 04 §3): leaves the default list, stays visible
  /// under closed, reopenable. A nonzero balance must move to an open
  /// receiving account first (transfer pair, mirroring upstream); without a
  /// receiver — or with an invalid one — close is a clean no-op and no money
  /// strands. Returns whether the account closed.
  @discardableResult
  public func closeAccount(id: UUID, receivingAccountID: UUID? = nil) -> Bool {
    guard let idx = accounts.firstIndex(where: { $0.id == id && !$0.tombstone }),
      accounts[idx].closedAt == nil,
      let balance = currentBalance(accountID: id)
    else { return false }
    if balance != 0 {
      guard let recv = receivingAccountID, recv != id,
        accounts.contains(where: { $0.id == recv && !$0.tombstone && $0.closedAt == nil })
      else { return false }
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
    accounts[idx].closedAt = Date()
    accounts[idx].updatedAt = Date()
    outbox.append(.account(accounts[idx]), monthKey: "")
    saveAccountLedger()
    persistSnapshot()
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
    accounts[idx].updatedAt = Date()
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
  public func applyAccountBatch(_ items: [(monthKey: String?, change: OutboxChange)]) throws {
    var mutated = false
    for (_, change) in items {
      if case .account(let row) = change {
        mutated = applyAccountInMemory(row) || mutated
      }
    }
    guard mutated else { return }
    try saveAccountLedgerThrowing()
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
      persistSnapshot()
      return cat.id
    }
    var group = CategoryGroup(name: "Income")
    let cat = BudgetCategory(name: trimmed)
    group.categories.append(cat)
    month.groups.insert(group, at: 0)
    persistSnapshot()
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
  /// in the month. The balancer/worklist/Assign UI working set.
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

  /// Assigned balance (plan 06 §3.3): Σ fund balances mapped to the account.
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
  /// A `monthKey` that does not match this store's month is ignored (each
  /// `BudgetStore` owns one month file; cross-month payloads go to the
  /// engine's deferred queue).
  /// A `monthKey` that does not match this store's month is ignored (each
  /// `BudgetStore` owns one month file; cross-month payloads go to the
  /// engine's deferred queue).
  public func applyRemoteChange(monthKey: String, change: OutboxChange) {
    guard applyOneInMemory(monthKey: monthKey, change: change) else { return }
    persistSnapshot()
  }

  /// Apply a batch of remote changes for `monthKey` in memory, then persist
  /// the snapshot ONCE. Only entries matching `monthKey` (and this store's
  /// month) mutate state; others are skipped. Throws on snapshot-write
  /// failure — the caller (engine) must then retain the envelopes and NOT
  /// advance its cursor/applied map, so the batch retries intact.
  public func applyRemoteBatch(
    _ batch: [(monthKey: String, change: OutboxChange)], monthKey: String
  ) throws {
    var mutated = false
    for (scope, change) in batch {
      guard scope == monthKey else { continue }
      if applyOneInMemory(monthKey: scope, change: change) {
        mutated = true
      }
    }
    guard mutated else { return }
    try persistSnapshotThrowing()
  }

  /// In-memory apply without persistence. Returns true when state mutated
  /// (caller decides whether to persist). Wrong-month entries return false.
  @discardableResult
  private func applyOneInMemory(monthKey: String, change: OutboxChange) -> Bool {
    guard monthKey == month.monthKey else { return false }
    switch change {
    case .income(let cents):
      month.plannedIncome = cents
      // Derived wins when rows exist (a legacy scalar must not clobber
      // line items); pure-scalar months keep the absolute set.
      reconcileDerivedIncome()
      return true
    case .plan(let categoryID, let cents):
      guard findCategory(id: categoryID) != nil else { return false }
      mutateCategory(id: categoryID) { $0.planned = cents }
      return true
    case .cover(let from, let to, let cents):
      guard from != to, cents > 0 else { return false }
      guard let source = findCategory(id: from), let target = findCategory(id: to)
      else { return false }
      let amount = max(0, min(cents, source.remaining, max(0, target.spent - target.planned)))
      guard amount > 0 else { return false }
      mutateCategory(id: from) { $0.planned -= amount }
      mutateCategory(id: to) { $0.planned += amount }
      return true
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
      if let idx = transactions.firstIndex(where: { $0.id == tx.id }) {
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
      } else if !payees.contains(where: { $0.id == tx.payeeID }) {
        payees.append(Payee(id: tx.payeeID!, name: tx.payee, updatedAt: .distantPast))
      }
      if payees.count != payeesBefore || aliases.count != aliasesBefore {
        savePayeeLedger()
      }
      if let idx = transactions.firstIndex(where: { $0.id == tx.id }) {
        // A strictly newer remote row replaces with a spent-delta adjustment.
        let old = transactions[idx]
        bumpSpent(for: old, sign: -1)
        transactions[idx] = tx
        bumpSpent(for: tx, sign: +1)
        if tombstones[tx.id] != nil { tombstones.removeValue(forKey: tx.id) }
        return true
      }
      transactions.append(tx)
      bumpSpent(for: tx, sign: +1)
      if tombstones[tx.id] != nil { tombstones.removeValue(forKey: tx.id) }
      return true
    case .deleteTransaction(let id, let at):
      // LWW on the tombstone clock: a newer-or-equal stored row wins (a
      // delayed older delete must never erase a newer edit or restore) —
      // ignore it without recording, so the concurrent newer version is not
      // clobbered when it arrives. Otherwise drop the row via `expunge`
      // (tombstone recorded, unassigned spend preserved).
      if let idx = transactions.firstIndex(where: { $0.id == id }) {
        guard at > transactions[idx].updatedAt else { return false }
      }
      return expunge(id: id, at: at)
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
      if let idx = fundStates.firstIndex(where: { $0.id == row.id }) {
        guard row.updatedAt > fundStates[idx].updatedAt else { return false }
        fundStates[idx] = row
      } else {
        fundStates.append(row)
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
    }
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
        fundAssignments: fundAssignments))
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

    init(
      month: BudgetMonth, transactions: [BudgetTransaction],
      tombstones: [UUID: Date] = [:], expungedUnassignedCents: Int = 0,
      expectations: [IncomeExpectation] = [],
      fundStates: [FundState] = [], fundAssignments: [FundAssignment] = []
    ) {
      self.month = month
      self.transactions = transactions
      self.tombstones = tombstones
      self.expungedUnassignedCents = expungedUnassignedCents
      self.expectations = expectations
      self.fundStates = fundStates
      self.fundAssignments = fundAssignments
    }

    private enum CodingKeys: String, CodingKey {
      case month, transactions, tombstones, expungedUnassignedCents, expectations,
        fundStates, fundAssignments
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
    case .income, .plan, .cover:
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
