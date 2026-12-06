import Foundation

/// Sync engine stub: since-cursor + merkle fast path + outbox drain.
///
/// - If local `merkleHead == serverMerkle` and the outbox is empty, the loop
///   is a no-op (fast path — required for the 100k req/day free-tier budget,
///   plan.md §6).
/// - Otherwise pending outbox changes are encrypted by the caller-provided
///   `encrypt` closure (opaque E2E blobs; the shim never sees plaintext) and
///   pushed via `POST /sync`; returned messages are handed to `applyRemote`.
public final class SyncEngine {
  public private(set) var since: Int64
  public private(set) var merkleHead: String?

  private let client: SyncClient
  private let outbox: OutboxStore

  /// Encrypt pending changes into one opaque blob for the wire.
  public var encrypt: ([OutboxChange]) throws -> Data = { changes in
    try JSONEncoder().encode(changes)
  }

  /// Apply decrypted remote messages to local state. Set by the app composer.
  public var applyRemote: ([Data]) throws -> Void = { _ in }

  public init(client: SyncClient, outbox: OutboxStore, since: Int64 = 0) {
    self.client = client
    self.outbox = outbox
    self.since = since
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
    let pending = outbox.pending
    let payload = try encrypt(pending)
    let response = try await client.sync(payload: payload, since: since)
    try applyRemote(response.messages)
    if !pending.isEmpty {
      // Only drop what we actually sent (index-based, count agreed pre-flight).
      outbox.removeFirst(pending.count)
    }
    since = response.since
    merkleHead = response.merkle
    return decide(serverMerkle: response.merkle)
  }
}
