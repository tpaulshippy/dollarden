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
/// Threading model: the engine stays `@MainActor` because it owns `@Published`
/// pull state (`lastSyncWarning`/`lastSkippedCount`) and account-scoped cursor
/// persistence triggers. All ChaChaPoly + JSON + file work lives in
/// `nonisolated` static helpers below (pure data in/out, no actor state), and
/// the `async` pull/push paths hop to a background `Task.detached` for the
/// crypto/file segments before hopping back to publish + persist. The sync
/// `seal`/`open` entry points stay thin MainActor wrappers so existing
/// callers/tests compile unchanged.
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

  /// Test hooks: when set, `syncNowV2` uses these instead of the network
  /// `client` (rowid-cursor regression tests stub an empty page after a
  /// non-zero cursor without a server). Nil in production.
  var e2ePushStub: ((String, [SyncClient.E2EEnvelope]) async throws -> [String])?
  var e2eListStub:
    ((String, String?, Int64?, Int?) async throws -> SyncClient.E2EListResult)?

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

  /// Batch applier for one entity: ordered (monthKey, change) items for the
  /// current month. Throws to abort the pull page WITHOUT advancing
  /// cursor/applied — the batch retries intact on the next pull (same
  /// atomicity the pre-generic single-batch write had).
  ///
  /// At-least-once contract: a later group's throw (or a crash between
  /// group flushes) replays already-applied envelopes on retry, so every
  /// applier MUST tolerate full re-application. The built-in store batch
  /// satisfies this (LWW-upsert ties skip, absolute sets repeat, cover
  /// clamps to a no-op, tombstones no-op on re-delivery); custom appliers
  /// must be idempotent the same way.
  ///
  /// Returns the number of newly-applied envelopes (envelope-level dedupe:
  /// version-skipped ids never reach the applier; row-level LWW ties that
  /// converge without mutating still count as applied — the relay will not
  /// resend them).
  public typealias EntityBatchApplier = ([(monthKey: String?, change: OutboxChange)]) throws -> Int

  /// Applier registry (plan 07 §3): entity → batch applier. Month-scoped
  /// entities (`SyncEntity.isMonthScoped`) default to the
  /// current-month store (one batch per entity, first-seen order); consumer
  /// lanes register their entities here. Unknown entities are never
  /// applied — their versions are recorded and counted so the relay's bytes
  /// are preserved and never reprocessed.
  private var entityAppliers: [String: EntityBatchApplier] = [:]

  /// Register a batch applier for a household-scoped (future) entity.
  /// Registered appliers take precedence over the built-in month-scoped
  /// store routing (`SyncEntity.isMonthScoped`: transaction, budget,
  /// income-expectation, fund, fund-assignment).
  public func registerEntityApplier(_ entity: String, applier: @escaping EntityBatchApplier) {
    entityAppliers[entity] = applier
  }

  /// Plaintext sealed inside one envelope: the month scope, the dispatch
  /// `entity`, plus the change. `entity` defaults to `legacyOutbox` for v1
  /// payloads (pre-entity seals); `resolvedEntity` maps those to today's
  /// names so old and new envelopes share one apply path.
  public struct V2Payload: Codable, Equatable {
    public var monthKey: String
    public var entity: String
    public var change: OutboxChange

    public init(monthKey: String, change: OutboxChange, entity: String = SyncEntity.legacyOutbox) {
      self.monthKey = monthKey
      self.entity = entity
      self.change = change
    }

    /// Dispatch name: explicit for generic seals, derived for v1 payloads.
    public var resolvedEntity: String {
      entity == SyncEntity.legacyOutbox ? SyncEntity.entity(for: change) : entity
    }

    private enum CodingKeys: String, CodingKey {
      case monthKey, entity, change
    }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      monthKey = try c.decode(String.self, forKey: .monthKey)
      entity = try c.decodeIfPresent(String.self, forKey: .entity) ?? SyncEntity.legacyOutbox
      change = try c.decode(OutboxChange.self, forKey: .change)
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
  nonisolated static let v2PageLimit = 500

  // MARK: - Nonisolated crypto/JSON/file helpers (off-main work)

  /// Seal one plaintext with `key`. Pure + nonisolated so background tasks
  /// can call it without hopping to the MainActor.
  nonisolated static func sealOnePlaintext(
    _ plaintext: Data, key: SymmetricKey
  ) throws -> (nonceB64: String, ctB64: String) {
    let box = try ChaChaPoly.seal(plaintext, using: key)
    let nonceData = box.nonce.withUnsafeBytes { Data($0) }
    return (nonceData.base64EncodedString(), (box.ciphertext + box.tag).base64EncodedString())
  }

  /// Open one combined `nonce(12B) + ct+tag` blob with `key`. Pure +
  /// nonisolated (no actor state; Keychain reads happen before this call).
  nonisolated static func openCombined(
    _ combined: Data, key: SymmetricKey
  ) throws -> Data {
    let box = try ChaChaPoly.SealedBox(combined: combined)
    return try ChaChaPoly.open(box, using: key)
  }

  /// Decode envelope wire fields into wire data. Pure + nonisolated.
  nonisolated static func decodeEnvelopeWire(
    _ envelope: SyncClient.E2EEnvelope
  ) throws -> Data {
    guard let nonceData = Data(base64Encoded: envelope.nonce), nonceData.count == 12,
      let ctData = Data(base64Encoded: envelope.ciphertext)
    else {
      throw SyncClient.SyncError.decode(
        DecodingError.dataCorrupted(
          DecodingError.Context(
            codingPath: [], debugDescription: "envelope nonce/ciphertext not base64")))
    }
    return nonceData + ctData
  }

  /// Decode a sealed plaintext into a payload. Pure + nonisolated.
  nonisolated static func decodePayload(_ plaintext: Data) throws -> V2Payload {
    do {
      return try JSONDecoder().decode(V2Payload.self, from: plaintext)
    } catch {
      throw SyncClient.SyncError.decode(error)
    }
  }

  /// Deferred-queue file errors. A corrupt queue file is moved aside for
  /// forensics (see `moveAside`) and the sync fails instead of overwriting
  /// it: the server will resend the payloads on retry because neither the
  /// version map nor the cursors advance on failure.
  enum DeferredError: Error, LocalizedError {
    case corruptFile(monthKey: String)

    var errorDescription: String? {
      switch self {
      case .corruptFile(let monthKey):
        return
          "Saved offline changes for \(monthKey) were unreadable and were set aside; sync will retry them from the server."
      }
    }
  }

  /// Read deferred payloads from disk. Returns nil when a file exists but
  /// cannot be read or decoded (corrupt) — callers must move it aside and
  /// fail rather than overwrite it. An absent file reads as empty.
  /// Pure file I/O, nonisolated.
  nonisolated static func readDeferredFile(
    monthKey: String, directory: URL
  ) -> [V2Payload]? {
    let url = deferredFileURL(monthKey: monthKey, directory: directory)
    guard FileManager.default.fileExists(atPath: url.path) else { return [] }
    guard let data = try? Data(contentsOf: url),
      let payloads = try? JSONDecoder().decode([V2Payload].self, from: data)
    else { return nil }
    return payloads
  }

  /// Write deferred payloads to disk (uncapped, atomic, throwing). The queue
  /// must never evict: only a household-key holder (insider) could grow it,
  /// and dropping entries while their ids stay marked applied would lose
  /// user changes silently. A write failure throws BEFORE the version map
  /// flushes (see applyRemoteEnvelopes), so nothing is marked applied.
  /// Pure file I/O, nonisolated.
  nonisolated static func writeDeferredFile(
    _ payloads: [V2Payload], monthKey: String, directory: URL
  ) throws {
    let url = deferredFileURL(monthKey: monthKey, directory: directory)
    try JSONEncoder().encode(payloads).write(to: url, options: .atomic)
  }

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
      // Eviction is safe but not free: a fresh device resyncing from 0
      // re-applies evicted ids as dupes. Those dupes are benign — the
      // snapshot plus per-change dedupe (transactions by id, income/plan by
      // last-wins assignment) converge to the same state — at the cost of
      // one redundant apply.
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

  /// Household month scope is exactly `YYYY-MM`. Anything else (including
  /// path separators) is rejected before it can name deferred files,
  /// cursors, or version-map keys. Nonisolated so `MonthKeys` (nonisolated)
  /// and file-path guards can call it without hopping.
  nonisolated static func isValidMonthKey(_ s: String) -> Bool {
    s.range(of: #"^\d{4}-(0[1-9]|1[0-2])$"#, options: .regularExpression) != nil
  }

  /// Deferred file for out-of-month payloads:
  /// `deferred-<monthKey>.json` in the household dir.
  nonisolated static func deferredFileURL(monthKey: String, directory: URL) -> URL {
    directory.appendingPathComponent("deferred-\(monthKey).json")
  }

  /// Load the deferred queue, or throw `DeferredError.corruptFile` (after
  /// moving it aside for forensics) when a file exists but is unreadable.
  /// Throwing before any state changes keeps cursors and the version map
  /// untouched, so the server resends the payloads on retry.
  func loadDeferredPayloads(monthKey: String, directory: URL) throws -> [V2Payload] {
    if let queued = Self.readDeferredFile(monthKey: monthKey, directory: directory) {
      return queued
    }
    moveAside(Self.deferredFileURL(monthKey: monthKey, directory: directory))
    throw DeferredError.corruptFile(monthKey: monthKey)
  }

  func storeDeferredPayloads(_ payloads: [V2Payload], monthKey: String, directory: URL) throws {
    try Self.writeDeferredFile(payloads, monthKey: monthKey, directory: directory)
  }

  /// Replay the deferred queue for `monthKey` into `store`: applies all
  /// queued payloads grouped by entity (one batch per entity through the
  /// same applier registry the pull path uses, store batch by default),
  /// then deletes the file. Returns the newly-applied count (row-level LWW
  /// ties that converge without mutating do NOT count — re-delivery is
  /// free). Throws on snapshot-write failure — the file is retained and
  /// the caller must retry (cursor/applied do not advance on failure).
  /// A queue-file removal failure also throws (never reported as success)
  /// so the caller retries the delete instead of believing the queue
  /// drained.
  @discardableResult
  public func replayDeferred(monthKey: String, store: BudgetStore) async throws -> Int {
    // Closed months stay immutable (plan 11 P0-2): the queue is retained
    // for a later reopen instead of drained — the applier would no-op and
    // the delete below would silently lose the parked envelopes.
    guard !store.isClosed else { return 0 }
    let directory = store.directoryURL
    // File read hops off the main thread; decode is pure.
    let queuedOpt = await Task.detached(priority: .userInitiated) {
      Self.readDeferredFile(monthKey: monthKey, directory: directory)
    }.value
    guard let queued = queuedOpt else {
      moveAside(Self.deferredFileURL(monthKey: monthKey, directory: directory))
      throw DeferredError.corruptFile(monthKey: monthKey)
    }
    guard !queued.isEmpty else { return 0 }
    var order: [String] = []
    var batches: [String: [OutboxChange]] = [:]
    for payload in queued {
      let entity = payload.resolvedEntity
      if batches[entity] == nil { order.append(entity) }
      batches[entity, default: []].append(payload.change)
    }
    var applied = 0
    for entity in order {
      let changes = batches[entity] ?? []
      let applier = entityAppliers[entity] ?? storeBatchApplier(store: store, monthKey: monthKey)
      applied += try applier(changes.map { (monthKey, $0) })
    }
    try FileManager.default.removeItem(
      at: Self.deferredFileURL(monthKey: monthKey, directory: directory))
    return applied
  }

  /// Built-in batch routing for month-scoped entities (transaction, budget,
  /// income-expectation, fund, fund-assignment — see
  /// `SyncEntity.isMonthScoped`): all fold into `store` for `monthKey`
  /// (single snapshot write per entity group). Returns the newly-applied
  /// count from the store batch.
  private func storeBatchApplier(store: BudgetStore, monthKey: String) -> EntityBatchApplier {
    { items in
      try store.applyRemoteBatch(
        items.map { ($0.monthKey ?? monthKey, $0.change) }, monthKey: monthKey)
    }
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
  /// Reuses the entries' stable `id`s, so a retry re-sends identical ids —
  /// no server dupes. Plaintext = JSON `{monthKey, entity, change}` sealed
  /// with the household file key; nonce (12B) and ciphertext+tag travel as
  /// std-base64. The plaintext envelope `entity` stays `"outbox"` for every
  /// entry (uniform metadata — the relay learns nothing); the dispatch
  /// entity rides INSIDE the sealed payload.
  ///
  /// Threading: MainActor wrapper (reads outbox + Keychain handles); the
  /// ChaChaPoly seal itself runs in the nonisolated `sealOnePlaintext`
  /// helper so the crypto is actor-free and movable to a background task.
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
    let entries = outbox.entries
    var envelopes: [SyncClient.E2EEnvelope] = []
    envelopes.reserveCapacity(entries.count)
    let now = Self.v2ISO.string(from: Date())
    for entry in entries {
      let plaintext = try JSONEncoder().encode(
        V2Payload(
          monthKey: entry.monthKey ?? "", change: entry.change,
          entity: entry.entity))
      let (nonceB64, ctB64) = try Self.sealOnePlaintext(plaintext, key: key)
      envelopes.append(
        SyncClient.E2EEnvelope(
          kid: kid, householdHash: hash, id: entry.id.uuidString,
          updatedAt: now, deviceId: creds.deviceId.uuidString,
          nonce: nonceB64,
          ciphertext: ctB64))
    }
    return envelopes
  }

  /// Decrypt one envelope's plaintext with the household file key (current
  /// then previous generation via `E2EKeyManager.open`, falling back to the
  /// household secret for households whose file key was never seeded).
  /// Thin MainActor wrapper: wire decode + crypto + JSON decode run in the
  /// nonisolated helpers so the work is actor-free.
  public func openEnvelope(
    _ envelope: SyncClient.E2EEnvelope, householdId: String
  ) throws -> V2Payload {
    try Self.decodePayload(try openEnvelopeData(envelope, householdId: householdId))
  }

  /// Decrypt stage only (no JSON decode): returns the sealed plaintext.
  /// Lets the pull path distinguish transport/decrypt failures (skip + warn,
  /// retried next pull) from a cleanly-opened but undecodable payload
  /// (future schema — preserved without applying, version-recorded so it
  /// warns once, never every pull).
  public func openEnvelopeData(
    _ envelope: SyncClient.E2EEnvelope, householdId: String
  ) throws -> Data {
    let combined = try Self.decodeEnvelopeWire(envelope)
    do {
      return try E2EKeyManager.open(combined, fileID: householdId)
    } catch {
      // Households that never seeded a file key: the secret IS the key.
      let secret: Data
      do {
        secret = try HouseholdIdentity.loadSyncCode(householdId: householdId)
      } catch {
        throw SyncClient.SyncError.missingIdentity
      }
      do {
        return try Self.openCombined(combined, key: SymmetricKey(data: secret))
      } catch {
        throw SyncClient.SyncError.decode(error)
      }
    }
  }

  /// Apply remote envelopes to `store` without re-enqueueing.
  ///
  /// Generic dispatch (plan 07 §3), same policy for every entity:
  /// - Version-map dedupe: `applied[id] = updatedAt` (persisted per hash,
  ///   cap 2000). Skip when `stored >= incoming` (handles relay LWW
  ///   replacement: same id with a newer `updatedAt` re-applies). Each id is
  ///   recorded AS it is applied, so one bad envelope never blocks the rest.
  /// - Unknown envelope entities (future writers seal a non-`"outbox"`
  ///   envelope entity): version-recorded + counted WITHOUT decrypting —
  ///   the relay's bytes are preserved and never reprocessed.
  /// - Unknown payload entities: version-recorded + counted without
  ///   applying (old clients ignore them; the relay round-trips them).
  /// - Decode/decrypt failures: skip + count, publish `lastSyncWarning`,
  ///   continue with the next envelope (never throw mid-batch). EXCEPTION:
  ///   an envelope that decrypts cleanly but fails `V2Payload` decode is a
  ///   future schema, not corruption — version-recorded + counted WITHOUT
  ///   applying (the unknown-entity policy), so it warns once, never every
  ///   pull.
  /// - `deleted=true` envelopes (foreign/future writer): the named row is
  ///   tombstoned — a `.transaction` payload becomes
  ///   `.deleteTransaction(id:at:)` at the envelope's clock; other payloads
  ///   are preserved without applying. (This writer always seals
  ///   `deleted=false`; the tombstone bit rides inside the sealed change so
  ///   the relay learns nothing new.)
  /// - Month routing: payloads whose `monthKey != store.month` go to the
  ///   persisted deferred queue (`deferred-<monthKey>.json`, uncapped) for
  ///   later `replayDeferred` — carrying the CONVERTED change, so a foreign
  ///   tombstone replays as a tombstone, never as a live row. `nil`
  ///   (household) scopes dispatch to a REGISTERED household applier when one
  ///   exists (plan 03+ payees/aliases/accounts — appliers ignore the scope
  ///   and read household files); unknown household entities are preserved
  ///   without applying, never coerced onto the open month. Non-empty scopes
  ///   must be valid `YYYY-MM` (`isValidMonthKey`) before they can name
  ///   deferred files. Only current-month payloads hit the month appliers
  ///   (ONE batch per entity, first-seen order — single snapshot write per
  ///   store). Deferred files persist only after all batches succeed, so a
  ///   throw leaves no deferred dupes on retry (envelopes retained,
  ///   cursor/applied do not advance on failure; per-group version flushes
  ///   make retries skip already-applied groups).
  /// Returns the number of newly applied envelopes for THIS store.
  /// Deferred off-month payloads stage their version but do NOT count here
  /// (P2-1) — their target month's `replayDeferred` owns that activity, so
  /// one envelope is never counted twice.
  @discardableResult
  public func applyRemoteEnvelopes(
    _ envelopes: [SyncClient.E2EEnvelope], hash: String, householdId: String,
    store: BudgetStore
  ) throws -> Int {
    var versions = v2LoadAppliedVersions(hash: hash)
    let storeMonth = store.month.monthKey
    let directory = store.directoryURL
    let storeApplier = storeBatchApplier(store: store, monthKey: storeMonth)
    // Ordered entity groups (first-seen order), each applied as one batch.
    // Month items carry a concrete scope; household groups (registered
    // appliers only) carry "" — household appliers ignore the scope.
    // Unregistered household scopes are preserved without applying (below).
    var groups: [(entity: String, items: [(id: String, updatedAt: String, monthKey: String, change: OutboxChange)])] = []
    var groupIndex: [String: Int] = [:]
    var deferredByMonth: [String: [V2Payload]] = [:]
    var newlyApplied = 0
    var skipped = 0

    func record(_ id: String, _ updatedAt: String) {
      versions[id] = updatedAt
      newlyApplied += 1
    }

    /// Stage a version without attributing activity to the routing store
    /// (P2-1): deferred payloads converge when their own month replays —
    /// counting them here would misattribute the activity AND double-count
    /// (once now, once at replay). The version still records immediately so
    /// one bad envelope never blocks the rest.
    func stage(_ id: String, _ updatedAt: String) {
      versions[id] = updatedAt
    }

    for envelope in envelopes {
      // Version-map skip: stored >= incoming means already applied (or a
      // stale relay replacement) — skip without decrypting.
      if let stored = versions[envelope.id], stored >= envelope.updatedAt {
        continue
      }
      // Unknown envelope entity (future writer): preserve without decrypting.
      if envelope.entity != SyncEntity.legacyOutbox {
        record(envelope.id, envelope.updatedAt)
        continue
      }
      let payload: V2Payload
      do {
        let plaintext = try openEnvelopeData(envelope, householdId: householdId)
        do {
          payload = try Self.decodePayload(plaintext)
        } catch {
          // Future schema (P1-2): the envelope opened cleanly but its shape
          // is newer than this client — preserve without applying
          // (version-recorded + counted, never re-warned), matching the
          // unknown-entity policy. Distinct from a decrypt failure (above),
          // which stays skip-and-warn so corruption keeps surfacing.
          record(envelope.id, envelope.updatedAt)
          continue
        }
      } catch {
        skipped += 1
        continue
      }
      var change = payload.change
      if envelope.deleted {
        // Foreign tombstone: only a transaction row id is nameable.
        switch payload.change {
        case .transaction(let tx):
          change = .deleteTransaction(
            id: tx.id,
            at: Self.v2ISO.date(from: envelope.updatedAt) ?? Date())
        case .deleteTransaction:
          break
        default:
          record(envelope.id, envelope.updatedAt)
          continue
        }
      }
      let entity = payload.resolvedEntity
      // Empty scope = household-scoped (or legacy v1 entry sealed without a
      // scope): applies to the current store, never deferred, never skipped.
      // Non-empty scopes must be valid `YYYY-MM` before they can name
      // deferred files.
      let scope: String? = payload.monthKey.isEmpty ? nil : payload.monthKey
      guard let scope else {
        // Household scope (plan 03+): route to an explicitly registered
        // household applier when one exists (payees, aliases, accounts —
        // appliers ignore the scope and read the household files); unknown
        // household entities are still preserved (record + count) rather
        // than coerced onto the open month — an empty scope must never
        // overwrite the current month's budget.
        if entityAppliers[entity] != nil {
          if let i = groupIndex[entity] {
            groups[i].items.append(
              (envelope.id, envelope.updatedAt, "", change))
          } else {
            groupIndex[entity] = groups.count
            groups.append(
              (entity, [(envelope.id, envelope.updatedAt, "", change)]))
          }
          continue
        }
        record(envelope.id, envelope.updatedAt)
        continue
      }
      // Non-empty scopes must be valid `YYYY-MM` before they can name
      // deferred files (path-traversal guard); anything else is skipped.
      guard Self.isValidMonthKey(scope) else {
        skipped += 1
        continue
      }
      if scope != storeMonth
        || (scope == storeMonth && store.isClosed && SyncEntity.isMonthScoped(entity))
      {
        // Off-month — or same-month into a CLOSED store (plan 11 P0-2:
        // closed months are immutable, so their envelopes park instead of
        // applying; reopen replays the queue): defer month-scoped payloads
        // (with the CONVERTED change, so a foreign tombstone replays as a
        // tombstone, never as a live row), preserve anything else. Deferred
        // is month routing only. Deferred ids stage their version but never
        // count toward THIS store's newly-applied total (P2-1: the target
        // month's replay owns the activity).
        if SyncEntity.isMonthScoped(entity) {
          var queued = try deferredByMonth[scope]
            ?? loadDeferredPayloads(monthKey: scope, directory: directory)
          queued.append(
            V2Payload(monthKey: payload.monthKey, change: change, entity: payload.entity))
          // No cap: evicting here while recording the version below would
          // drop user changes the server will never resend (cursor passed).
          deferredByMonth[scope] = queued
          // Record the id immediately (one bad envelope never blocks rest).
          stage(envelope.id, envelope.updatedAt)
        } else {
          record(envelope.id, envelope.updatedAt)
        }
        continue
      }
      let known =
        SyncEntity.isMonthScoped(entity)
        || entityAppliers[entity] != nil
      if !known {
        // Unknown payload entity: preserve (record + count, never apply).
        record(envelope.id, envelope.updatedAt)
        continue
      }
      if let i = groupIndex[entity] {
        groups[i].items.append(
          (envelope.id, envelope.updatedAt, scope, change))
      } else {
        groupIndex[entity] = groups.count
        groups.append(
          (entity, [(envelope.id, envelope.updatedAt, scope, change)]))
      }
      // NOTE: versions for grouped items record only AFTER their batch
      // succeeds (below) — a throw retries the whole page intact.
    }
    // One batch per entity, first-seen order. Each success flushes its
    // versions durably, so a later group's throw retries only the
    // unapplied remainder (re-application is safe: see the applier
    // contract — the built-in store batch is idempotent under full
    // re-application via LWW-upsert/absolute-set/clamp/no-op-delete).
    // Deferred files still persist only after ALL batches succeed, so a
    // throw leaves no deferred dupes on retry.
    for group in groups {
      let applier = entityAppliers[group.entity] ?? storeApplier
      newlyApplied += try applier(group.items.map { ($0.monthKey, $0.change) })
      for item in group.items { versions[item.id] = item.updatedAt }
      v2StoreAppliedVersions(versions, hash: hash)
    }
    // Only after the batches succeed do deferred queues persist (throwing
    // file writes) and the version map flush: a write failure propagates
    // before anything is marked applied, so a retry resends from the server.
    for (mKey, queued) in deferredByMonth {
      try storeDeferredPayloads(queued, monthKey: mKey, directory: directory)
    }
    if !deferredByMonth.isEmpty || newlyApplied > 0 {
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
  /// only seeds the first page. The durable rowid cursor advances ONLY on a
  /// positive `page.lastSeq` (a `lastSeq` of 0 / empty page preserves the
  /// previous cursor — never overwrites it with 0). A batch write failure
  /// throws without advancing cursor/applied (envelopes retained for retry).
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
        let stored: [String]
        if let stub = e2ePushStub {
          stored = try await stub(hash, batch)
        } else {
          stored = try await client.e2ePush(hash: hash, envelopes: batch, device: creds)
        }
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
    var hasMore = true
    var firstPage = true
    while hasMore {
      let page: SyncClient.E2EListResult
      if let stub = e2eListStub {
        page = try await stub(hash, afterSeq == nil ? sinceCursor : nil, afterSeq, Self.v2PageLimit)
      } else {
        page = try await client.e2eList(
          hash: hash, since: afterSeq == nil ? sinceCursor : nil,
          afterSeq: afterSeq, limit: Self.v2PageLimit)
      }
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
      hasMore = page.hasMore
      // Advance cursors only after the page applied cleanly (no throw), and
      // never overwrite a durable rowid cursor with a 0/empty page.
      if let iso = latestISO { v2StoreSince(iso, hash: hash); sinceCursor = iso }
      if page.lastSeq > 0 {
        v2StoreSeq(page.lastSeq, hash: hash)
        afterSeq = page.lastSeq
      }
      // Safety: a server that always returns hasMore with no progress would
      // loop forever — break when a page carries no envelopes and no seq
      // advance after the first page.
      if page.envelopes.isEmpty && !firstPage { break }
      firstPage = false
    }
    // Report across all pages: per-page applyRemoteEnvelopes overwrites the
    // warning, so a clean later page would otherwise hide earlier skips.
    lastSkippedCount = totalSkipped
    if totalSkipped > 0 {
      lastSyncWarning =
        "Skipped \(totalSkipped) undecryptable remote change(s); kept the rest."
    } else {
      lastSyncWarning = nil
    }
    return totalApplied
  }
}
