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
    load()
  }

  // MARK: - Mutations (offline-first: persist + enqueue)

  public func setPlannedIncome(_ cents: Int) {
    month.plannedIncome = cents
    save(enqueue: .income(cents))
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
    transactions.append(tx)
    if let categoryID = tx.categoryID {
      mutateCategory(id: categoryID) { $0.spent += tx.amountCents }
    }
    save(enqueue: .transaction(tx))
  }

  /// Replace the transaction with `tx.id`, adjusting category `spent` by the
  /// old→new delta (both legs guard missing categories, like `addTransaction`).
  /// Unknown ids and negative amounts are a no-op. Bumps `updatedAt` so the
  /// edit wins LWW against concurrent remote versions, and enqueues the full
  /// row (plan 01: check-number edits ride the existing transaction envelope).
  public func updateTransaction(_ tx: BudgetTransaction) {
    guard let idx = transactions.firstIndex(where: { $0.id == tx.id }) else { return }
    guard tx.amountCents >= 0 else { return }
    let old = transactions[idx]
    if let oldCategory = old.categoryID, findCategory(id: oldCategory) != nil {
      mutateCategory(id: oldCategory) { $0.spent -= old.amountCents }
    }
    var next = tx
    // Monotonic local clock: wall-clock time can tie (or, on clock
    // adjustments, precede) the stored stamp, which would lose the strict
    // LWW comparison downstream and discard a valid edit. Always advance.
    next.updatedAt = max(Date(), old.updatedAt.addingTimeInterval(0.001))
    transactions[idx] = next
    if let newCategory = next.categoryID, findCategory(id: newCategory) != nil {
      mutateCategory(id: newCategory) { $0.spent += next.amountCents }
    }
    save(enqueue: .transaction(next))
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
  public func trashTransaction(id: UUID) {
    guard let idx = transactions.firstIndex(where: { $0.id == id }) else { return }
    guard transactions[idx].deletedAt == nil else { return }
    var next = transactions[idx]
    next.deletedAt = max(Date(), next.updatedAt.addingTimeInterval(0.001))
    next.updatedAt = next.deletedAt!
    transactions[idx] = next
    save(enqueue: .transaction(next))
  }

  /// Restore a trashed transaction. Unknown ids, alive rows, and expunged
  /// (tombstoned) ids are a no-op — expunged rows are gone for good.
  public func restoreTransaction(id: UUID) {
    guard let idx = transactions.firstIndex(where: { $0.id == id }) else { return }
    guard transactions[idx].deletedAt != nil else { return }
    var next = transactions[idx]
    next.deletedAt = nil
    next.updatedAt = max(Date(), next.updatedAt.addingTimeInterval(0.001))
    transactions[idx] = next
    save(enqueue: .transaction(next))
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
  /// Returns true when state mutated (row removed and/or tombstone
  /// recorded). Shared by local `emptyTrash` and remote tombstone apply so
  /// both paths preserve historical totals identically.
  @discardableResult
  private func expunge(id: UUID, at: Date) -> Bool {
    var mutated = false
    if let idx = transactions.firstIndex(where: { $0.id == id }) {
      let tx = transactions[idx]
      if tx.categoryID == nil { expungedUnassignedCents += tx.amountCents }
      transactions.remove(at: idx)
      mutated = true
    }
    if tombstones[id].map({ at > $0 }) ?? true {
      tombstones[id] = at
      mutated = true
    }
    return mutated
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
    case .transaction(let tx):
      guard tx.amountCents >= 0 else { return false }
      // A tombstone at-or-newer than the live version wins (delete holds);
      // a strictly newer live version resurrects (restore wins) and clears it.
      if let buried = tombstones[tx.id], buried >= tx.updatedAt { return false }
      if let idx = transactions.firstIndex(where: { $0.id == tx.id }) {
        // LWW: stored ties-or-newer win (re-delivery is a no-op); a strictly
        // newer remote row replaces with a spent-delta adjustment.
        guard tx.updatedAt > transactions[idx].updatedAt else { return false }
        let old = transactions[idx]
        if let oldCategory = old.categoryID, findCategory(id: oldCategory) != nil {
          mutateCategory(id: oldCategory) { $0.spent -= old.amountCents }
        }
        transactions[idx] = tx
        if let newCategory = tx.categoryID, findCategory(id: newCategory) != nil {
          mutateCategory(id: newCategory) { $0.spent += tx.amountCents }
        }
        if tombstones[tx.id] != nil { tombstones.removeValue(forKey: tx.id) }
        return true
      }
      transactions.append(tx)
      if let categoryID = tx.categoryID, findCategory(id: categoryID) != nil {
        mutateCategory(id: categoryID) { $0.spent += tx.amountCents }
      }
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
        expungedUnassignedCents: expungedUnassignedCents))
    try data.write(to: fileURL, options: .atomic)
  }

  private struct Snapshot: Codable {
    var month: BudgetMonth
    var transactions: [BudgetTransaction]
    /// Added in plan 02; missing in older files → empty (no tombstones yet).
    var tombstones: [UUID: Date]
    /// Added in plan 02; missing in older files → 0 (nothing expunged yet).
    var expungedUnassignedCents: Int

    init(
      month: BudgetMonth, transactions: [BudgetTransaction],
      tombstones: [UUID: Date] = [:], expungedUnassignedCents: Int = 0
    ) {
      self.month = month
      self.transactions = transactions
      self.tombstones = tombstones
      self.expungedUnassignedCents = expungedUnassignedCents
    }

    private enum CodingKeys: String, CodingKey {
      case month, transactions, tombstones, expungedUnassignedCents
    }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      month = try c.decode(BudgetMonth.self, forKey: .month)
      transactions = try c.decode([BudgetTransaction].self, forKey: .transactions)
      tombstones = try c.decodeIfPresent([UUID: Date].self, forKey: .tombstones) ?? [:]
      expungedUnassignedCents =
        try c.decodeIfPresent(Int.self, forKey: .expungedUnassignedCents) ?? 0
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
  /// Legacy marker: v1 payloads predate entities, so the engine derives the
  /// entity from the change instead (see `entity(for:)`).
  public static let legacyOutbox = "outbox"

  public static func entity(for change: OutboxChange) -> String {
    switch change {
    case .transaction, .deleteTransaction:
      return transaction
    case .income, .plan, .cover:
      return budget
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
