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
@MainActor
public final class SyncEngine: ObservableObject {
  public private(set) var since: Int64
  public private(set) var merkleHead: String?

  /// Last v2 pull warning (bad-envelope skips). Nil when the last pull was
  /// clean. Published so Settings can surface "N remote change(s) skipped".
  @Published public private(set) var lastSyncWarning: String?
  /// Count skipped by the last v2 pull (bad decode/decrypt/shape).
  public private(set) var lastSkippedCount: Int = 0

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

  /// Push batch size for v2 PUTs (worker cap 500). Internal settable so
  /// tests can exercise chunking with small batches without network.
  var pushBatchSize: Int = 500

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
  nonisolated static func sinceKey(for accountID: String?) -> String {
    "den.dollar.sync.since.\(accountID ?? "default")"
  }

  nonisolated static func merkleKey(for accountID: String?) -> String {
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

  /// Canonical envelope `updatedAt`: exactly `YYYY-MM-DDTHH:mm:ss.sssZ`
  /// (UTC, fractional). String comparison == chronological, which is what
  /// the relay's LWW and the client's version-map rely on.
  nonisolated static let v2ISO: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = TimeZone(secondsFromGMT: 0)
    return f
  }()

  /// UserDefaults keys for the v2 ISO cursor + tie-safe rowid cursor +
  /// applied-envelope versions, namespaced per household hash.
  nonisolated public static func v2SinceKey(for householdHash: String) -> String {
    "den.dollar.sync.v2.since.\(householdHash)"
  }

  nonisolated public static func v2SeqKey(for householdHash: String) -> String {
    "den.dollar.sync.v2.seq.\(householdHash)"
  }

  nonisolated public static func v2AppliedKey(for householdHash: String) -> String {
    "den.dollar.sync.v2.applied.\(householdHash)"
  }

  nonisolated static let v2AppliedCap = 2000
  nonisolated static let v2DeferredCap = 500
  nonisolated static let v2PageLimit = 500

  func v2LoadSince(hash: String) -> String? {
    UserDefaults.standard.string(forKey: Self.v2SinceKey(for: hash))
  }

  func v2StoreSince(_ cursor: String, hash: String) {
    UserDefaults.standard.set(cursor, forKey: Self.v2SinceKey(for: hash))
  }

  func v2LoadSeq(hash: String) -> Int64? {
    let key = Self.v2SeqKey(for: hash)
    if let n = UserDefaults.standard.object(forKey: key) as? Int64 { return n }
    if let n = UserDefaults.standard.object(forKey: key) as? Int { return Int64(n) }
    return nil
  }

  func v2StoreSeq(_ seq: Int64, hash: String) {
    UserDefaults.standard.set(seq, forKey: Self.v2SeqKey(for: hash))
  }

  /// Applied-version map `envelopeId -> updatedAt` (persisted per hash).
  /// Migrates legacy `[String]` id-sets to `{id: ""}` (unknown version —
  /// treated as applied, never re-applied unless a newer `updatedAt`
  /// arrives, which `""` always loses to).
  func v2LoadAppliedVersions(hash: String) -> [String: String] {
    let key = Self.v2AppliedKey(for: hash)
    if let dict = UserDefaults.standard.dictionary(forKey: key) as? [String: String] {
      return dict
    }
    if let legacy = UserDefaults.standard.stringArray(forKey: key) {
      return Dictionary(uniqueKeysWithValues: legacy.map { ($0, "") })
    }
    return [:]
  }

  func v2StoreAppliedVersions(_ versions: [String: String], hash: String) {
    var capped = versions
    if capped.count > Self.v2AppliedCap {
      // Evict oldest by updatedAt (lexicographic == chronological); ties
      // drop arbitrarily. Keeps the most recent 2000.
      let keep = capped.sorted { $0.value < $1.value }.suffix(Self.v2AppliedCap)
      capped = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }
    UserDefaults.standard.set(capped, forKey: Self.v2AppliedKey(for: hash))
  }

  // Legacy id-set accessors (kept for tests/migration): backed by the
  // version-map keys.
  func v2LoadAppliedIds(hash: String) -> [String] {
    Array(v2LoadAppliedVersions(hash: hash).keys)
  }

  func v2StoreAppliedIds(_ ids: [String], hash: String) {
    var versions = v2LoadAppliedVersions(hash: hash)
    for id in ids { versions[id] = versions[id] ?? "" }
    v2StoreAppliedVersions(versions, hash: hash)
  }

  /// Split envelopes into worker-legal PUT batches (≤500).
  nonisolated static func chunkEnvelopes(
    _ envelopes: [SyncClient.E2EEnvelope], size: Int
  ) -> [[SyncClient.E2EEnvelope]] {
    guard size > 0 else { return envelopes.isEmpty ? [] : [envelopes] }
    var out: [[SyncClient.E2EEnvelope]] = []
    var i = 0
    while i < envelopes.count {
      out.append(Array(envelopes[i..<min(i + size, envelopes.count)]))
      i += size
    }
    return out
  }

  /// Deferred file for out-of-month payloads:
  /// `deferred-<monthKey>.json` in the household dir.
  nonisolated static func deferredFileURL(monthKey: String, directory: URL) -> URL {
    directory.appendingPathComponent("deferred-\(monthKey).json")
  }

  func loadDeferredPayloads(monthKey: String, directory: URL) -> [V2Payload] {
    let url = Self.deferredFileURL(monthKey: monthKey, directory: directory)
    guard let data = try? Data(contentsOf: url) else { return [] }
    return (try? JSONDecoder().decode([V2Payload].self, from: data)) ?? []
  }

  func storeDeferredPayloads(_ payloads: [V2Payload], monthKey: String, directory: URL) {
    let capped = Array(payloads.suffix(Self.v2DeferredCap))
    let url = Self.deferredFileURL(monthKey: monthKey, directory: directory)
    try? JSONEncoder().encode(capped).write(to: url, options: .atomic)
  }

  /// Replay the deferred queue for `monthKey` into `store`: applies all
  /// queued payloads as one batch (single snapshot write), then clears the
  /// file. Returns the applied count. Throws on snapshot-write failure —
  /// the file is retained and the caller must retry (cursor/applied do not
  /// advance on failure).
  @discardableResult
  public func replayDeferred(monthKey: String, store: BudgetStore) async throws -> Int {
    let directory = store.directoryURL
    let queued = loadDeferredPayloads(monthKey: monthKey, directory: directory)
    guard !queued.isEmpty else { return 0 }
    try store.applyRemoteBatch(
      queued.map { ($0.monthKey, $0.change) }, monthKey: monthKey)
    try? FileManager.default.removeItem(
      at: Self.deferredFileURL(monthKey: monthKey, directory: directory))
    return queued.count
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
  /// Reuses the outbox's stable `envelopeId`s (backfilling legacy rows
  /// first), so a retry re-sends identical ids — no server dupes.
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
    outbox.assignEnvelopeIdsIfMissing()
    let key = try v2FileKey(householdId: householdId)
    let changes = outbox.pending
    let scopes = outbox.monthKeys
    let ids = outbox.envelopeIds
    var envelopes: [SyncClient.E2EEnvelope] = []
    envelopes.reserveCapacity(changes.count)
    let now = Self.v2ISO.string(from: Date())
    for (i, change) in changes.enumerated() {
      let scope = i < scopes.count ? scopes[i] : ""
      let id = i < ids.count ? ids[i].uuidString : UUID().uuidString
      let plaintext = try JSONEncoder().encode(V2Payload(monthKey: scope, change: change))
      let box = try ChaChaPoly.seal(plaintext, using: key)
      let nonceData = box.nonce.withUnsafeBytes { Data($0) }
      let ctAndTag = box.ciphertext + box.tag
      envelopes.append(
        SyncClient.E2EEnvelope(
          kid: kid, householdHash: hash, id: id,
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

  /// Apply remote envelopes to `store` without re-enqueueing.
  ///
  /// Policy (explicit):
  /// - Version-map dedupe: `applied[id] = updatedAt` (persisted per hash,
  ///   cap 2000). Skip when `stored >= incoming` (handles relay LWW
  ///   replacement: same id with a newer `updatedAt` re-applies). Each id is
  ///   recorded AS it is applied, so one bad envelope never blocks the rest.
  /// - Decode/decrypt failures: skip + count, publish `lastSyncWarning`,
  ///   continue with the next envelope (never throw mid-batch).
  /// - Month routing: payloads whose `monthKey != store.month` go to the
  ///   persisted deferred queue (`deferred-<monthKey>.json`, cap 500) for
  ///   later `replayDeferred`; only current-month payloads hit the store
  ///   (as ONE `applyRemoteBatch` — single snapshot write). A batch write
  ///   failure throws: the engine then retains envelopes and does NOT
  ///   advance cursor/applied.
  /// Returns the number of newly applied envelopes.
  @discardableResult
  public func applyRemoteEnvelopes(
    _ envelopes: [SyncClient.E2EEnvelope], hash: String, householdId: String,
    store: BudgetStore
  ) throws -> Int {
    var versions = v2LoadAppliedVersions(hash: hash)
    let storeMonth = store.month.monthKey
    let directory = store.directoryURL
    var currentBatch: [(monthKey: String, change: OutboxChange)] = []
    var currentIds: [String: String] = [:]
    var deferredByMonth: [String: [V2Payload]] = [:]
    var newlyApplied = 0
    var skipped = 0

    func flushCurrent() throws {
      guard !currentBatch.isEmpty else { return }
      try store.applyRemoteBatch(currentBatch, monthKey: storeMonth)
      for (id, ts) in currentIds { versions[id] = ts }
      newlyApplied += currentBatch.count
      currentBatch.removeAll()
      currentIds.removeAll()
    }

    for envelope in envelopes {
      // Version-map skip: stored >= incoming means already applied (or a
      // stale relay replacement) — skip without decrypting.
      if let stored = versions[envelope.id], stored >= envelope.updatedAt {
        continue
      }
      let payload: V2Payload
      do {
        payload = try openEnvelope(envelope, householdId: householdId)
      } catch {
        skipped += 1
        continue
      }
      if payload.monthKey != storeMonth {
        var queued = deferredByMonth[payload.monthKey]
          ?? loadDeferredPayloads(monthKey: payload.monthKey, directory: directory)
        queued.append(payload)
        if queued.count > Self.v2DeferredCap {
          queued = Array(queued.suffix(Self.v2DeferredCap))
        }
        deferredByMonth[payload.monthKey] = queued
        // Record the id immediately (one bad envelope never blocks rest).
        versions[envelope.id] = envelope.updatedAt
        newlyApplied += 1
        continue
      }
      currentBatch.append((payload.monthKey, payload.change))
      currentIds[envelope.id] = envelope.updatedAt
    }
    // Persist deferred queues first (best-effort file writes).
    for (mKey, queued) in deferredByMonth {
      storeDeferredPayloads(queued, monthKey: mKey, directory: directory)
    }
    // Single snapshot write for the current-month batch. On failure the
    // in-memory `versions` (including deferred ids) is NOT persisted and the
    // throw propagates — the caller must not advance cursor/applied.
    try flushCurrent()
    if !deferredByMonth.isEmpty {
      v2StoreAppliedVersions(versions, hash: hash)
    } else if newlyApplied > 0 {
      v2StoreAppliedVersions(versions, hash: hash)
    }
    lastSkippedCount = skipped
    if skipped > 0 {
      lastSyncWarning =
        "Skipped \(skipped) undecryptable remote change(s); kept the rest."
    } else {
      lastSyncWarning = nil
    }
    return newlyApplied
  }

  /// V2 push-then-pull: chunk PUTs to ≤500/batch (ack stored ids per batch),
  /// then GET `since`/`afterSeq` pages (`limit` 500) while `hasMore`,
  /// applying each page as one batch. Ties are safe: `lastSeq` (rowid)
  /// persists per hash and is sent as `afterSeq` when known; the ISO `since`
  /// only seeds the first page. A batch write failure throws without
  /// advancing cursor/applied (envelopes retained for retry).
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
      // Chunk to worker-legal batches; ack stored ids per batch. Removal is
      // prefix-contiguous (FIFO): stop at the first unacked entry so order
      // is preserved across retries.
      let batches = Self.chunkEnvelopes(pending, size: max(1, pushBatchSize))
      var totalRemoved = 0
      for batch in batches {
        let stored = try await client.e2ePush(hash: hash, envelopes: batch, device: creds)
        let acked = Set(stored)
        let prefix = batch.prefix(while: { acked.contains($0.id) }).count
        if prefix > 0 {
          outbox.removeFirst(prefix)
          totalRemoved += prefix
        }
        if prefix < batch.count { break }
      }
      _ = totalRemoved
    }
    var sinceCursor = v2LoadSince(hash: hash)
    var afterSeq = v2LoadSeq(hash: hash)
    var totalApplied = 0
    var totalSkipped = 0
    var latestISO = sinceCursor
    var latestSeq = afterSeq
    var hasMore = true
    var firstPage = true
    while hasMore {
      let page = try await client.e2eList(
        hash: hash, since: afterSeq == nil ? sinceCursor : nil,
        afterSeq: afterSeq, limit: Self.v2PageLimit)
      let applied = try applyRemoteEnvelopes(
        page.envelopes, hash: hash, householdId: householdId, store: store)
      totalApplied += applied
      totalSkipped += lastSkippedCount
      if let maxISO = page.envelopes.map(\.updatedAt).max() {
        if let cur = latestISO {
          if maxISO > cur { latestISO = maxISO }
        } else {
          latestISO = maxISO
        }
      }
      latestSeq = page.lastSeq
      hasMore = page.hasMore
      // Advance cursors only after the page applied cleanly (no throw).
      if let iso = latestISO { v2StoreSince(iso, hash: hash); sinceCursor = iso }
      v2StoreSeq(page.lastSeq, hash: hash)
      afterSeq = page.lastSeq
      // Safety: a server that always returns hasMore with no progress would
      // loop forever — break when a page carries no envelopes and no seq
      // advance after the first page.
      if page.envelopes.isEmpty && !firstPage { break }
      firstPage = false
      _ = latestSeq
    }
    _ = totalSkipped
    return totalApplied
  }
}
