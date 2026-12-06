import Foundation

/// Offline-first store: JSON snapshot on disk + outbox of unsynced changes.
///
/// Sync never writes SQLite directly. Local mutations update the snapshot
/// immediately (offline-first) and append an opaque envelope to the outbox;
/// `SyncEngine` drains the outbox through `POST /sync` so the changelog /
/// merkle on the shim stays correct (plan.md §4).
public final class BudgetStore: ObservableObject {
  @Published public private(set) var month: BudgetMonth
  @Published public private(set) var transactions: [BudgetTransaction]

  private let fileURL: URL
  private let outbox: OutboxStore

  public init(monthKey: String, directory: URL, outbox: OutboxStore) {
    self.fileURL = directory.appendingPathComponent("budget-\(monthKey).json")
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
  public func coverOverspending(from sourceID: UUID, to targetID: UUID, cents: Int) {
    mutateCategory(id: sourceID) { $0.planned -= cents }
    mutateCategory(id: targetID) { $0.planned += cents }
    save(enqueue: .cover(from: sourceID, to: targetID, cents: cents))
  }

  public func addTransaction(_ tx: BudgetTransaction) {
    transactions.append(tx)
    if let categoryID = tx.categoryID {
      mutateCategory(id: categoryID) { $0.spent += tx.amountCents }
    }
    save(enqueue: .transaction(tx))
  }

  // MARK: - Persistence

  private struct Snapshot: Codable {
    var month: BudgetMonth
    var transactions: [BudgetTransaction]
  }

  private func save(enqueue change: OutboxChange) {
    outbox.append(change)
    do {
      let data = try JSONEncoder().encode(Snapshot(month: month, transactions: transactions))
      try data.write(to: fileURL, options: .atomic)
    } catch {
      // Offline-first: keep in-memory state; the outbox still holds the change.
      // A production build should surface this via logging/telemetry.
    }
  }

  private func load() {
    guard let data = try? Data(contentsOf: fileURL),
      let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data)
    else { return }
    month = snapshot.month
    transactions = snapshot.transactions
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
public final class OutboxStore: ObservableObject {
  @Published public private(set) var pending: [OutboxChange] = []
  private let fileURL: URL

  public init(directory: URL) {
    self.fileURL = directory.appendingPathComponent("outbox.json")
    load()
  }

  public func append(_ change: OutboxChange) {
    pending.append(change)
    persist()
  }

  public func removeFirst(_ count: Int) {
    pending.removeFirst(min(count, pending.count))
    persist()
  }

  private func persist() {
    guard let data = try? JSONEncoder().encode(pending) else { return }
    try? data.write(to: fileURL, options: .atomic)
  }

  private func load() {
    guard let data = try? Data(contentsOf: fileURL),
      let decoded = try? JSONDecoder().decode([OutboxChange].self, from: data)
    else { return }
    pending = decoded
  }
}

public enum OutboxChange: Codable, Equatable {
  case income(Int)
  case plan(categoryID: UUID, cents: Int)
  case cover(from: UUID, to: UUID, cents: Int)
  case transaction(BudgetTransaction)
}
