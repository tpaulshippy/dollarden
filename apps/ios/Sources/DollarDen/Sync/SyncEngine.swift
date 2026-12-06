import Foundation

/// Sync engine: since-cursor + merkle fast path + outbox drain.
///
/// - If local `merkleHead == serverMerkle` and the outbox is empty, the loop
///   is a no-op (fast path — required for the 100k req/day free-tier budget,
///   plan.md §6).
/// - Otherwise pending outbox changes are encrypted by the caller-provided
///   `encrypt` closure (opaque E2E blobs; the shim never sees plaintext) and
///   pushed via `POST /sync`; returned messages are handed to `applyRemote`.
///
/// Honest skeleton gaps (explicitly out of scope for this lane):
/// - `applyRemote` defaults to a no-op. The app composer must wire it to
///   decrypt + apply remote messages; that E2E seal wiring is a later lane.
/// - There is no server-merkle pre-probe (no cheap HEAD/GET to fetch the
///   server head before pushing); every `syncNow` performs the `POST /sync`.
///   That pre-probe optimization is future work.
public final class SyncEngine {
  public private(set) var since: Int64
  public private(set) var merkleHead: String?

  /// Whether a `syncNow` is currently in flight. Concurrent `syncNow` calls
  /// must not double-drain the outbox, so a second caller gets
  /// `SyncEngineError.alreadySyncing` instead of re-sending the same prefix.
  /// Backed by synchronous lock helpers (locks are never held across an
  /// `await`; the helpers also keep `NSLock` out of the async function body,
  /// where it is unavailable in Swift 6 mode).
  public var isSyncing: Bool {
    lock.lock()
    defer { lock.unlock() }
    return syncing
  }

  private let client: SyncClient
  private let outbox: OutboxStore
  private let lock = NSLock()
  private var syncing = false
  private let accountID: String?

  public enum SyncEngineError: Error, Equatable {
    case alreadySyncing
  }

  /// Encrypt pending changes into one opaque blob for the wire.
  public var encrypt: ([OutboxChange]) throws -> Data = { changes in
    try JSONEncoder().encode(changes)
  }

  /// Apply decrypted remote messages to local state. Set by the app composer.
  /// Default is a no-op: the E2E seal wiring that decrypts + applies messages
  /// is explicitly out of scope here (see header).
  public var applyRemote: ([Data]) throws -> Void = { _ in }

  public init(
    client: SyncClient, outbox: OutboxStore, since: Int64 = 0, merkleHead: String? = nil,
    accountID: String? = nil
  ) {
    self.client = client
    self.outbox = outbox
    self.accountID = accountID
    // Resume the persisted cursor so a fresh engine continues where the last
    // one stopped instead of refetching from 0. Keys are account-scoped so
    // two users on one device never share a cursor.
    let persisted = UserDefaults.standard.object(forKey: Self.sinceKey(for: accountID))
    if let value = persisted as? Int64 {
      self.since = value
    } else if let value = persisted as? Int {
      self.since = Int64(value)
    } else {
      self.since = since
    }
    self.merkleHead =
      UserDefaults.standard.string(forKey: Self.merkleKey(for: accountID)) ?? merkleHead
  }

  /// Account-scoped UserDefaults keys for the persisted cursor (internal for
  /// testability; `nil` account maps to the `"default"` namespace).
  static func sinceKey(for accountID: String?) -> String {
    "den.dollar.sync.since.\(accountID ?? "default")"
  }

  static func merkleKey(for accountID: String?) -> String {
    "den.dollar.sync.merkle.\(accountID ?? "default")"
  }

  private func persistCursor() {
    UserDefaults.standard.set(since, forKey: Self.sinceKey(for: accountID))
    if let merkleHead {
      UserDefaults.standard.set(merkleHead, forKey: Self.merkleKey(for: accountID))
    } else {
      UserDefaults.standard.removeObject(forKey: Self.merkleKey(for: accountID))
    }
  }

  /// Synchronous guard helpers: the lock is never held across an `await`.
  /// `tryBeginSync` returns false when a sync is already in flight.
  private func tryBeginSync() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !syncing else { return false }
    syncing = true
    return true
  }

  private func endSync() {
    lock.lock()
    defer { lock.unlock() }
    syncing = false
  }

  public enum Decision: Equatable {
    case upToDate
    case needsPush
    case needsPull(serverMerkle: String)
  }

  /// Pure decision function — unit-tested, no I/O.
  public func decide(serverMerkle: String?) -> Decision {
    if outbox.pending.isEmpty, let head = merkleHead, head == serverMerkle {
      return .upToDate
    }
    if !outbox.pending.isEmpty { return .needsPush }
    return .needsPull(serverMerkle: serverMerkle ?? "")
  }

  @discardableResult
  public func syncNow() async throws -> Decision {
    guard tryBeginSync() else { throw SyncEngineError.alreadySyncing }
    defer { endSync() }

    // Snapshot the outbox BEFORE the network flight. `OutboxStore` is an
    // append-only FIFO, so entries appended while we are in flight land AFTER
    // the first `sentCount` entries; removing exactly `sentCount` on success
    // drops only what the server acknowledged and never the new arrivals.
    let pending = outbox.pending
    let sentCount = pending.count
    let payload = try encrypt(pending)
    let response = try await client.sync(payload: payload, since: since)
    try applyRemote(response.messages)
    if sentCount > 0 {
      outbox.removeFirst(sentCount)
    }
    since = response.since
    merkleHead = response.merkle
    persistCursor()
    return decide(serverMerkle: response.merkle)
  }
}
