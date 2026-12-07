import CryptoKit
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

  // MARK: - Blind v2 (E2E envelopes over /v2/sync/:hash)

  /// Plaintext sealed inside one envelope: the month scope plus the change.
  public struct V2Payload: Codable, Equatable {
    public var monthKey: String
    public var change: OutboxChange

    public init(monthKey: String, change: OutboxChange) {
      self.monthKey = monthKey
      self.change = change
    }
  }

  static let v2ISO: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()

  /// UserDefaults keys for the v2 ISO cursor + applied-envelope ids,
  /// namespaced per household hash.
  public static func v2SinceKey(for householdHash: String) -> String {
    "den.dollar.sync.v2.since.\(householdHash)"
  }

  public static func v2AppliedKey(for householdHash: String) -> String {
    "den.dollar.sync.v2.applied.\(householdHash)"
  }

  static let v2AppliedCap = 2000

  func v2LoadSince(hash: String) -> String? {
    UserDefaults.standard.string(forKey: Self.v2SinceKey(for: hash))
  }

  func v2StoreSince(_ cursor: String, hash: String) {
    UserDefaults.standard.set(cursor, forKey: Self.v2SinceKey(for: hash))
  }

  func v2LoadAppliedIds(hash: String) -> [String] {
    UserDefaults.standard.stringArray(forKey: Self.v2AppliedKey(for: hash)) ?? []
  }

  func v2StoreAppliedIds(_ ids: [String], hash: String) {
    let capped = Array(ids.suffix(Self.v2AppliedCap))
    UserDefaults.standard.set(capped, forKey: Self.v2AppliedKey(for: hash))
  }

  /// File key for a household: the live Keychain file key when present,
  /// otherwise the household secret itself (seeded as the file key on first
  /// v2 use so `E2EKeyManager.open` — with its depth-1 previous-gen
  /// fallback — works uniformly afterwards).
  func v2FileKey(householdId: String) throws -> SymmetricKey {
    if let key = try? E2EKeyManager.loadFileKey(fileID: householdId) { return key }
    let secret = try HouseholdIdentity.loadSyncCode(householdId: householdId)
    try? E2EKeyManager.storeRawKey(secret, fileID: householdId)
    if let key = try? E2EKeyManager.loadFileKey(fileID: householdId) { return key }
    return SymmetricKey(data: secret)
  }

  /// Seal every pending outbox entry into one envelope per change.
  /// Plaintext = JSON `{monthKey, change}` sealed with the household file
  /// key; nonce (12B) and ciphertext+tag travel as std-base64.
  public func sealPendingEnvelopes(
    hash: String, householdId: String, kid: String
  ) throws -> [SyncClient.E2EEnvelope] {
    let creds: DeviceAuth.Credentials
    do {
      creds = try DeviceAuth.loadCredentials()
    } catch {
      throw SyncClient.SyncError.missingIdentity
    }
    let key = try v2FileKey(householdId: householdId)
    let changes = outbox.pending
    let scopes = outbox.monthKeys
    var envelopes: [SyncClient.E2EEnvelope] = []
    envelopes.reserveCapacity(changes.count)
    let now = Self.v2ISO.string(from: Date())
    for (i, change) in changes.enumerated() {
      let scope = i < scopes.count ? scopes[i] : ""
      let plaintext = try JSONEncoder().encode(V2Payload(monthKey: scope, change: change))
      let box = try ChaChaPoly.seal(plaintext, using: key)
      let nonceData = box.nonce.withUnsafeBytes { Data($0) }
      let ctAndTag = box.ciphertext + box.tag
      envelopes.append(
        SyncClient.E2EEnvelope(
          kid: kid, householdHash: hash, id: UUID().uuidString,
          updatedAt: now, deviceId: creds.deviceId.uuidString,
          nonce: nonceData.base64EncodedString(),
          ciphertext: ctAndTag.base64EncodedString()))
    }
    return envelopes
  }

  /// Decrypt one envelope's plaintext with the household file key (current
  /// then previous generation via `E2EKeyManager.open`, falling back to the
  /// household secret for households whose file key was never seeded).
  public func openEnvelope(
    _ envelope: SyncClient.E2EEnvelope, householdId: String
  ) throws -> V2Payload {
    guard let nonceData = Data(base64Encoded: envelope.nonce), nonceData.count == 12,
      let ctData = Data(base64Encoded: envelope.ciphertext)
    else {
      throw SyncClient.SyncError.decode(
        DecodingError.dataCorrupted(
          DecodingError.Context(
            codingPath: [], debugDescription: "envelope nonce/ciphertext not base64")))
    }
    let combined = nonceData + ctData
    let plaintext: Data
    do {
      plaintext = try E2EKeyManager.open(combined, fileID: householdId)
    } catch {
      // Households that never seeded a file key: the secret IS the key.
      let secret: Data
      do {
        secret = try HouseholdIdentity.loadSyncCode(householdId: householdId)
      } catch {
        throw SyncClient.SyncError.missingIdentity
      }
      do {
        let box = try ChaChaPoly.SealedBox(combined: combined)
        plaintext = try ChaChaPoly.open(box, using: SymmetricKey(data: secret))
      } catch {
        throw SyncClient.SyncError.decode(error)
      }
    }
    do {
      return try JSONDecoder().decode(V2Payload.self, from: plaintext)
    } catch {
      throw SyncClient.SyncError.decode(error)
    }
  }

  /// Apply remote envelopes to `store` without re-enqueueing, deduping by
  /// envelope id (persisted per-household set, capped at 2000).
  /// Returns the number of newly applied envelopes.
  @discardableResult
  public func applyRemoteEnvelopes(
    _ envelopes: [SyncClient.E2EEnvelope], hash: String, householdId: String,
    store: BudgetStore
  ) throws -> Int {
    var applied = v2LoadAppliedIds(hash: hash)
    var appliedSet = Set(applied)
    var newlyApplied = 0
    for envelope in envelopes {
      guard !appliedSet.contains(envelope.id) else { continue }
      let payload = try openEnvelope(envelope, householdId: householdId)
      store.applyRemoteChange(monthKey: payload.monthKey, change: payload.change)
      appliedSet.insert(envelope.id)
      applied.append(envelope.id)
      newlyApplied += 1
    }
    if newlyApplied > 0 { v2StoreAppliedIds(applied, hash: hash) }
    return newlyApplied
  }

  /// V2 push-then-pull: PUT pending envelopes, drop only server-acked
  /// prefixes, GET `since`, apply, persist the ISO cursor.
  /// Keeps the legacy `syncNow()` (POST /sync JWT) untouched.
  @discardableResult
  public func syncNowV2(
    hash: String, householdId: String, kid: String, store: BudgetStore
  ) async throws -> Int {
    guard tryBeginSync() else { throw SyncEngineError.alreadySyncing }
    defer { endSync() }
    let creds: DeviceAuth.Credentials
    do {
      creds = try DeviceAuth.loadCredentials()
    } catch {
      throw SyncClient.SyncError.missingIdentity
    }
    let pending = try sealPendingEnvelopes(hash: hash, householdId: householdId, kid: kid)
    if !pending.isEmpty {
      let stored = try await client.e2ePush(hash: hash, envelopes: pending, device: creds)
      // Drop only the acked prefix: outbox is FIFO and envelopes map 1:1 in
      // order, so a stored id always acks the head entry.
      let acked = Set(stored)
      let prefix = pending.prefix(while: { acked.contains($0.id) }).count
      if prefix > 0 { outbox.removeFirst(prefix) }
    }
    let sinceCursor = v2LoadSince(hash: hash)
    let remote = try await client.e2eList(hash: hash, since: sinceCursor)
    let applied = try applyRemoteEnvelopes(
      remote, hash: hash, householdId: householdId, store: store)
    if let latest = remote.map(\.updatedAt).max() {
      // ISO8601-with-fractional sorts lexicographically; advancing to the
      // max keeps the next GET incremental. Never move the cursor backwards.
      if let cur = sinceCursor {
        if latest > cur { v2StoreSince(latest, hash: hash) }
      } else {
        v2StoreSince(latest, hash: hash)
      }
    }
    return applied
  }
}
