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
        return true
      }
      transactions.append(tx)
      if let categoryID = tx.categoryID, findCategory(id: categoryID) != nil {
        mutateCategory(id: categoryID) { $0.spent += tx.amountCents }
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
    let data = try JSONEncoder().encode(Snapshot(month: month, transactions: transactions))
    try data.write(to: fileURL, options: .atomic)
  }

  private struct Snapshot: Codable {
    var month: BudgetMonth
    var transactions: [BudgetTransaction]
  }

  private func save(enqueue change: OutboxChange) {
    outbox.append(change, monthKey: month.monthKey)
    do {
      let data = try JSONEncoder().encode(Snapshot(month: month, transactions: transactions))
      try data.write(to: fileURL, options: .atomic)
    } catch {
      // Offline-first: keep in-memory state; the outbox still holds the change.
      // A production build should surface this via logging/telemetry.
    }
  }

  private func load() {
    guard let data = try? Data(contentsOf: fileURL) else { return }
    do {
      let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
      month = snapshot.month
      transactions = snapshot.transactions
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

/// Durable FIFO of changes not yet acknowledged by the shim.
///
/// Entries are month-scoped envelopes (`EnvelopedChange`); `pending` derives
/// the plain changes so `SyncEngine` (which drains `[OutboxChange]`) is
/// unaffected.
public final class OutboxStore: ObservableObject {
  @Published private var enveloped: [EnvelopedChange] = []
  /// Set when persisting the outbox fails; the mutation stays in memory.
  @Published public private(set) var lastPersistError: String?
  /// Set when the on-disk outbox fails to decode (file moved aside, see `load()`).
  @Published public private(set) var lastLoadError: String?

  /// Plain changes in FIFO order (derived from the stored envelopes).
  public var pending: [OutboxChange] { enveloped.map(\.change) }
  /// Month scope parallel to `pending` (same indices).
  public var monthKeys: [String] { enveloped.map(\.monthKey) }
  /// Stable envelope ids parallel to `pending` (same indices). Assigned at
  /// `append` (and backfilled for legacy entries); `SyncEngine.seal` reuses
  /// them so a retry re-sends identical ids instead of minting dupes.
  public var envelopeIds: [UUID] { enveloped.map(\.envelopeIdValue) }
  /// Full envelopes (month scope + change + stable id) in FIFO order.
  public var envelopes: [EnvelopedChange] { enveloped }

  private let fileURL: URL

  public init(directory: URL) {
    self.fileURL = directory.appendingPathComponent("outbox.json")
    load()
  }

  public func append(_ change: OutboxChange) {
    append(change, monthKey: "")
  }

  public func append(_ change: OutboxChange, monthKey: String) {
    enveloped.append(
      EnvelopedChange(monthKey: monthKey, change: change, envelopeId: UUID()))
    persist()
  }

  /// Backfill stable ids for legacy entries decoded without one (pre-id
  /// outbox files). Persists only when something changed. `seal` calls this
  /// first so retries reuse identical ids (no server dupes).
  public func assignEnvelopeIdsIfMissing() {
    var changed = false
    for i in enveloped.indices where enveloped[i].envelopeId == nil {
      enveloped[i].envelopeId = UUID()
      changed = true
    }
    if changed { persist() }
  }

  public func removeFirst(_ count: Int) {
    enveloped.removeFirst(min(count, enveloped.count))
    persist()
  }

  private func persist() {
    do {
      let data = try JSONEncoder().encode(enveloped)
      try data.write(to: fileURL, options: .atomic)
      lastPersistError = nil
    } catch {
      lastPersistError = error.localizedDescription
    }
  }

  private func load() {
    guard let data = try? Data(contentsOf: fileURL) else { return }
    do {
      enveloped = try JSONDecoder().decode([EnvelopedChange].self, from: data)
    } catch {
      // Legacy `[OutboxChange]` files also land here; acceptable for the
      // skeleton — start empty and preserve the file for forensics.
      lastLoadError = "Could not read \(fileURL.lastPathComponent): \(error.localizedDescription)"
      enveloped = []
      moveAside(fileURL)
    }
  }
}

public enum OutboxChange: Codable, Equatable {
  case income(Int)
  case plan(categoryID: UUID, cents: Int)
  case cover(from: UUID, to: UUID, cents: Int)
  case transaction(BudgetTransaction)
}

/// Month/file scope for an outbox entry: which budget file the change belongs
/// to. Persisted as the envelope around the opaque `OutboxChange`.
/// `envelopeId` is the stable blind-sync id: assigned at `append`,
/// backfilled for legacy entries, reused by `seal` so retries are idempotent
/// (optional for back-compat decode of pre-id files).
public struct EnvelopedChange: Codable, Equatable {
  public var monthKey: String
  public var change: OutboxChange
  public var envelopeId: UUID?

  public init(monthKey: String, change: OutboxChange, envelopeId: UUID? = nil) {
    self.monthKey = monthKey
    self.change = change
    self.envelopeId = envelopeId
  }

  /// Stable id, defaulting to a fresh UUID only for in-memory legacy rows
  /// that somehow bypassed `assignEnvelopeIdsIfMissing` (never persisted).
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
