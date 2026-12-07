import Foundation

/// Minimal HTTP client for the dollar-den Worker shim (plan.md §4 + §12/Phase 1).
///
/// Contract (documented, Phase 1 lane owns the server side):
/// - `POST {baseURL}/sync` with header `X-ACTUAL-SYNC-METHOD: simple`
/// - Bearer JWT from sign-in (`Authorization: Bearer <token>`)
/// - Request body: opaque E2E-encrypted payload (server stores blind blobs)
/// - Response: `{ "merkle": <server-head>, "messages": [opaque…] }`
///   plus `since` cursor semantics for incremental fetch.
public struct SyncClient {
  public var baseURL: URL
  public var tokenProvider: () -> String?
  /// Network transport. `URLSession.shared` in production; tests inject an
  /// ephemeral session with a stub `URLProtocol`.
  public var session: URLSession

  public init(
    baseURL: URL, tokenProvider: @escaping () -> String? = { nil },
    session: URLSession = .shared
  ) {
    self.baseURL = baseURL
    self.tokenProvider = tokenProvider
    self.session = session
  }

  public struct SyncResponse: Decodable {
    public var merkle: String
    public var messages: [Data]
    public var since: Int64

    private enum CodingKeys: String, CodingKey {
      case merkle, messages, since
    }

    public init(merkle: String, messages: [Data], since: Int64) {
      self.merkle = merkle
      self.messages = messages
      self.since = since
    }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      merkle = try c.decode(String.self, forKey: .merkle)
      // Server sends base64-encoded opaque blobs. A malformed entry is a
      // protocol violation, not skippable data: silently dropping it (e.g.
      // `compactMap`) would desync the client without a trace, so throw.
      let encoded = try c.decode([String].self, forKey: .messages)
      var decoded: [Data] = []
      decoded.reserveCapacity(encoded.count)
      for entry in encoded {
        guard let data = Data(base64Encoded: entry) else {
          throw SyncError.malformedMessage(entry)
        }
        decoded.append(data)
      }
      messages = decoded
      since = try c.decode(Int64.self, forKey: .since)
    }
  }

  public enum SyncError: Error {
    case missingToken
    case missingIdentity
    case http(Int)
    case clockDrift
    /// A signed v2 write was rejected twice with fresh strictly-increasing
    /// timestamps. Most likely the device clock is behind the server's
    /// stored mark (fast-clock stranding clears within 5 minutes — retry
    /// later); if it persists, the device may be revoked (re-enroll).
    case replayStranded
    /// A wipe-all finished with failures: `stored` ids were tombstoned,
    /// `failed` ids were not. Retry the wipe to finish the rest.
    case partialWipe(stored: [String], failed: [String])
    /// A `messages` entry was not valid base64. The offending string is kept
    /// for diagnostics (it is an opaque blob, never plaintext).
    case malformedMessage(String)
    /// Response-body JSON failed to decode. The underlying `DecodingError`
    /// is kept so callers (and logs) see the real shape mismatch.
    case decode(Error)
  }

  /// Clock-drift detection shared by `sync` and unit tests (no network needed
  /// to exercise it): the shim signals drift either with a 401 carrying
  /// `X-Actual-Reason: clock-drift`, or with HTTP 400 whose body mentions
  /// `clock-drift` (plan.md §4 clock tolerance).
  public static func isClockDrift(
    statusCode: Int, headers: [AnyHashable: Any]?, body: Data
  ) -> Bool {
    if statusCode == 401 {
      for (key, value) in headers ?? [:] {
        if "\(key)".caseInsensitiveCompare("X-Actual-Reason") == .orderedSame,
          "\(value)".caseInsensitiveCompare("clock-drift") == .orderedSame
        {
          return true
        }
      }
    }
    if statusCode == 400,
      let text = String(data: body, encoding: .utf8),
      text.lowercased().contains("clock-drift")
    {
      return true
    }
    return false
  }

  /// Decode a `/sync` response body. `DecodingError`s surface as
  /// `SyncError.decode(underlying)`; `SyncError.malformedMessage` from bad
  /// base64 propagates unchanged so callers can distinguish a protocol
  /// violation (bad blob) from a shape change (bad JSON).
  public static func decodeResponse(from data: Data) throws -> SyncResponse {
    do {
      return try JSONDecoder().decode(SyncResponse.self, from: data)
    } catch let syncError as SyncError {
      throw syncError
    } catch {
      throw SyncError.decode(error)
    }
  }

  /// Push `payload` (already E2E-encrypted) and pull messages since `cursor`.
  public func sync(payload: Data, since cursor: Int64) async throws -> SyncResponse {
    guard let token = tokenProvider() else { throw SyncError.missingToken }
    var request = URLRequest(url: baseURL.appendingPathComponent("sync"))
    request.httpMethod = "POST"
    request.setValue(Config.syncMethodHeaderValue, forHTTPHeaderField: "X-ACTUAL-SYNC-METHOD")
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    // `since` cursor travels as a query param; body stays an opaque blob.
    request.url = request.url.flatMap {
      var comps = URLComponents(url: $0, resolvingAgainstBaseURL: false)
      comps?.queryItems = [URLQueryItem(name: "since", value: String(cursor))]
      return comps?.url
    }
    request.httpBody = payload

    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw SyncError.decode(URLError(.badServerResponse))
    }
    switch http.statusCode {
    case 200..<300: break
    default:
      if Self.isClockDrift(
        statusCode: http.statusCode, headers: http.allHeaderFields, body: data)
      {
        throw SyncError.clockDrift
      }
      throw SyncError.http(http.statusCode)
    }
    return try Self.decodeResponse(from: data)
  }

  // MARK: - Blind v2 transport (E2E envelopes)

  /// One blind envelope: `{v:1, alg:"ChaChaPoly-256", kid, householdHash,
  /// id:uuid-string, entity:"outbox", updatedAt:ISO8601-with-fractional,
  /// deviceId:uuid-string, deleted:false, nonce:b64-12B, ciphertext:b64-ct+tag}`.
  public struct E2EEnvelope: Codable, Equatable {
    public var v: Int
    public var alg: String
    public var kid: String
    public var householdHash: String
    public var id: String
    public var entity: String
    public var updatedAt: String
    public var deviceId: String
    public var deleted: Bool
    public var nonce: String
    public var ciphertext: String

    public init(
      v: Int = 1, alg: String = "ChaChaPoly-256", kid: String, householdHash: String,
      id: String, entity: String = "outbox", updatedAt: String, deviceId: String,
      deleted: Bool = false, nonce: String, ciphertext: String
    ) {
      self.v = v
      self.alg = alg
      self.kid = kid
      self.householdHash = householdHash
      self.id = id
      self.entity = entity
      self.updatedAt = updatedAt
      self.deviceId = deviceId
      self.deleted = deleted
      self.nonce = nonce
      self.ciphertext = ciphertext
    }
  }

  /// Worker `ok()` wrapper for PUT: `{status, data:{stored:[ids]}}`.
  public struct E2EPushWrapper: Decodable {
    public var status: String
    public var data: E2EPushData
  }

  public struct E2EPushData: Decodable {
    public var stored: [String]
  }

  /// Decode a PUT response body into the stored ids.
  public static func decodePushResponse(from data: Data) throws -> [String] {
    do {
      return try JSONDecoder().decode(E2EPushWrapper.self, from: data).data.stored
    } catch {
      throw SyncError.decode(error)
    }
  }

  /// Decode a GET response body (worker `ok()` wrapper
  /// `{status,data:{envelopes,lastSeq,hasMore}}`) into its parts.
  /// Shape mismatches surface as `SyncError.decode` (underlying kept).
  public struct E2EListData: Decodable {
    public var envelopes: [E2EEnvelope]
    public var lastSeq: Int64
    public var hasMore: Bool
  }

  public struct E2EListWrapper: Decodable {
    public var status: String
    public var data: E2EListData
  }

  public struct E2EListResult: Equatable {
    public var envelopes: [E2EEnvelope]
    public var lastSeq: Int64
    public var hasMore: Bool

    public init(envelopes: [E2EEnvelope], lastSeq: Int64, hasMore: Bool) {
      self.envelopes = envelopes
      self.lastSeq = lastSeq
      self.hasMore = hasMore
    }
  }

  public static func decodeListResponse(from data: Data) throws -> E2EListResult {
    do {
      let wrapper = try JSONDecoder().decode(E2EListWrapper.self, from: data)
      return E2EListResult(
        envelopes: wrapper.data.envelopes, lastSeq: wrapper.data.lastSeq,
        hasMore: wrapper.data.hasMore)
    } catch {
      throw SyncError.decode(error)
    }
  }

  /// Signed path for device auth: the worker verifies the routed path, so
  /// strip ONE leading `/api` segment (production base `.../api`) before
  /// signing. Paths without the prefix — and any second `/api` — are kept.
  public static func signedPath(for url: URL) -> String {
    var path = url.path
    if path == "/api" {
      path = "/"
    } else if path.hasPrefix("/api/") {
      path = String(path.dropFirst("/api".count))
    }
    var pathAndQuery = path
    if let query = url.query, !query.isEmpty { pathAndQuery += "?\(query)" }
    return pathAndQuery
  }

  private func deviceHeaders(
    method: String, url: URL, ts: String, body: Data, device: DeviceAuth.Credentials
  ) throws -> (pathAndQuery: String, signature: String) {
    let pathAndQuery = Self.signedPath(for: url)
    let canonical = DeviceAuth.canonicalString(
      method: method, pathAndQuery: pathAndQuery, ts: ts, body: body)
    let sig = try device.privateKey.signature(for: Data(canonical.utf8))
    return (pathAndQuery, Data(sig).base64EncodedString())
  }

  private func resolveDevice(_ device: DeviceAuth.Credentials?) throws -> DeviceAuth.Credentials {
    if let device { return device }
    do {
      return try DeviceAuth.loadCredentials()
    } catch {
      throw SyncError.missingIdentity
    }
  }

  /// GET `{baseURL}/v2/sync/:hash?since=ISO&afterSeq=N&limit=K` →
  /// `(envelopes,lastSeq,hasMore)` from the worker `ok()` wrapper.
  /// `afterSeq` present → rowid filter, else `since` (updatedAt) filter;
  /// rows return in rowid ASC. `ts` stays UNIX millis on signed writes.
  public func e2eList(
    hash: String, since: String? = nil, afterSeq: Int64? = nil, limit: Int? = nil
  ) async throws -> E2EListResult {
    var url = baseURL.appendingPathComponent("v2/sync/\(hash)")
    var items: [URLQueryItem] = []
    if let since, !since.isEmpty {
      items.append(URLQueryItem(name: "since", value: since))
    }
    if let afterSeq {
      items.append(URLQueryItem(name: "afterSeq", value: String(afterSeq)))
    }
    if let limit {
      items.append(URLQueryItem(name: "limit", value: String(limit)))
    }
    if !items.isEmpty {
      var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
      comps?.queryItems = items
      if let withQuery = comps?.url { url = withQuery }
    }
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw SyncError.decode(URLError(.badServerResponse))
    }
    guard 200..<300 ~= http.statusCode else { throw SyncError.http(http.statusCode) }
    return try Self.decodeListResponse(from: data)
  }

  /// PUT `{baseURL}/v2/sync/:hash` with JSON-array body (<=500 envelopes).
  /// Returns the server-acknowledged `stored` ids from the `ok()` wrapper.
  /// A 401 retries with a strictly greater `ts`: the server's replay guard
  /// consumes every presented ts, so same-ms chunked batches and
  /// concurrent-device races 401 the loser. Retries are bounded
  /// (`e2ePushMaxAttempts`): enough for realistic same-ms bursts, while a
  /// fast-clock stranding (every attempt 401s) surfaces as `.replayStranded`
  /// instead of hammering the server for 5 minutes. Other failures (400s,
  /// decode) throw immediately without retrying.
  @discardableResult
  public func e2ePush(
    hash: String, envelopes: [E2EEnvelope], device: DeviceAuth.Credentials? = nil
  ) async throws -> [String] {
    let creds = try resolveDevice(device)
    let url = baseURL.appendingPathComponent("v2/sync/\(hash)")
    let body = try JSONEncoder().encode(envelopes)
    var ts = Self.deviceTs()
    for _ in 0..<Self.e2ePushMaxAttempts {
      do {
        return try await e2ePushOnce(url: url, body: body, ts: ts, creds: creds)
      } catch SyncError.http(401) {
        ts = Self.retryTs(after: ts)
      }
    }
    throw SyncError.replayStranded
  }

  /// Bounded 401 retries: first attempt plus strictly-increasing retries.
  static let e2ePushMaxAttempts = 5

  /// Wall-clock unix millis for device signatures.
  static func deviceTs() -> String {
    String(Int64(Date().timeIntervalSince1970 * 1000))
  }

  /// Retry ts strictly greater than a consumed ts.
  static func retryTs(after ts: String) -> String {
    let prev = Int64(ts) ?? 0
    return String(max(Int64(Date().timeIntervalSince1970 * 1000), prev + 1))
  }

  private func e2ePushOnce(
    url: URL, body: Data, ts: String, creds: DeviceAuth.Credentials
  ) async throws -> [String] {
    let (_, signature) = try deviceHeaders(
      method: "PUT", url: url, ts: ts, body: body, device: creds)
    var request = URLRequest(url: url)
    request.httpMethod = "PUT"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(creds.deviceId.uuidString, forHTTPHeaderField: "x-device-id")
    request.setValue(ts, forHTTPHeaderField: "x-device-ts")
    request.setValue(signature, forHTTPHeaderField: "x-device-sig")
    request.httpBody = body
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw SyncError.decode(URLError(.badServerResponse))
    }
    guard 200..<300 ~= http.statusCode else { throw SyncError.http(http.statusCode) }
    return try Self.decodePushResponse(from: data)
  }

  /// Tombstone every envelope in `{baseURL}/v2/sync/:hash` — the replacement
  /// for the removed one-call `DELETE` wipe (which always 410s).
  /// Two phases: first list-only pagination (no writes while paging, so the
  /// relay's rowid-bump on effective writes cannot shift the listing under
  /// us and just-tombstoned rows are never re-listed), then push tombstones
  /// in ≤500 batches stamped once. Each live envelope is re-PUT with
  /// `deleted:true` and `updatedAt` bumped to at least now, so the relay LWW
  /// keeps the tombstone; already-deleted envelopes are skipped. Paging stops
  /// at the first page without `hasMore`; an empty page with `hasMore` is
  /// paged past (truncated proxies), but a page that arrives with envelopes
  /// and no cursor progress stops the wipe instead of looping forever.
  /// Pushes are best-effort per batch and go through `e2ePush` (401-retry
  /// applies): one bad batch does not lose earlier progress. Returns all
  /// stored ids, or throws `.partialWipe(stored:failed:)` with both lists.
  @discardableResult
  public func e2eTombstoneAll(
    hash: String, device: DeviceAuth.Credentials? = nil
  ) async throws -> [String] {
    let creds = try resolveDevice(device)
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    var live: [E2EEnvelope] = []
    var afterSeq: Int64? = nil
    while true {
      let page = try await e2eList(
        hash: hash, afterSeq: afterSeq, limit: Self.e2eTombstonePageLimit)
      let prevSeq = afterSeq
      if page.lastSeq > 0 { afterSeq = page.lastSeq }
      live += page.envelopes.filter { !$0.deleted }
      if !page.hasMore { break }
      if page.envelopes.isEmpty { continue }
      if afterSeq == prevSeq { break }
    }
    var stored: [String] = []
    var failed: [String] = []
    for start in stride(from: 0, to: live.count, by: Self.e2eTombstoneBatchSize) {
      let batch = Array(live[start..<min(start + Self.e2eTombstoneBatchSize, live.count)])
      do {
        stored += try await e2ePush(
          hash: hash, envelopes: batch.map { Self.tombstone($0, nowMs: nowMs) },
          device: creds)
      } catch {
        failed += batch.map(\.id)
      }
    }
    if !failed.isEmpty { throw SyncError.partialWipe(stored: stored, failed: failed) }
    return stored
  }

  static let e2eTombstonePageLimit = 500
  static let e2eTombstoneBatchSize = 500

  /// Flip one envelope to `deleted:true`, bumping `updatedAt` to at least
  /// now so it wins the relay LWW (`>=` keeps ties). The bump can never
  /// exceed the server's now+1h future bound: a stored `updatedAt` was
  /// itself within now+1h when accepted.
  static func tombstone(_ env: E2EEnvelope, nowMs: Int64) -> E2EEnvelope {
    var tomb = env
    tomb.deleted = true
    tomb.updatedAt = Self.isoString(max(nowMs, Self.isoMs(env.updatedAt) ?? 0))
    return tomb
  }

  /// Canonical millis-Z formatter (matches the relay's required envelope
  /// shape; separate from SyncEngine.v2ISO to keep the transport standalone).
  private static let e2eISO: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = TimeZone(secondsFromGMT: 0)
    return f
  }()

  static func isoString(_ ms: Int64) -> String {
    e2eISO.string(from: Date(timeIntervalSince1970: Double(ms) / 1000.0))
  }

  static func isoMs(_ s: String) -> Int64? {
    guard let d = e2eISO.date(from: s) else { return nil }
    return Int64(d.timeIntervalSince1970 * 1000)
  }
}

/// Human-readable sync failures for Settings ("Sync failed: …").
extension SyncClient.SyncError: LocalizedError {
  public var errorDescription: String? {
    switch self {
    case .missingToken:
      return "Missing sign-in token."
    case .missingIdentity:
      return "This device has no sync identity yet."
    case .http(let code) where code == 401:
      return "Sync was rejected (unauthorized). If this is a blind-sync device, re-enroll it."
    case .http(let code):
      return "Sync failed (HTTP \(code))."
    case .replayStranded:
      return
        "Sync paused: this device's clock is behind the server. Wait a few minutes and tap Sync now again — if it keeps failing, re-enroll the device."
    case .partialWipe(let stored, let failed):
      return
        "Wipe partly completed (\(stored.count) removed, \(failed.count) left). Run it again to finish the rest."
    case .clockDrift:
      return "Device clock looks wrong — check the date and time, then retry."
    case .malformedMessage(let entry):
      return "The server sent a corrupt message (\(entry.prefix(24))…)."
    case .decode:
      return "The server sent a response this app could not understand."
    }
  }
}
