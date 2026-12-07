import CryptoKit
import Foundation
import Security
import XCTest

@testable import DollarDen

/// Blind v2 transport tests: envelope seal/open round-trip, canonical-string
/// vector, worker-wrapper parse/encode, and idempotent remote apply.
/// Keychain-touching tests skip when the runner has no Keychain access.
final class V2SyncTests: XCTestCase {
  // MARK: - Harness

  private func keychainAvailable() -> Bool {
    let probeID = "probe-\(UUID().uuidString)"
    do {
      try E2EKeyManager.generateFileKey(fileID: probeID)
      E2EKeyManager.deleteFileKey(fileID: probeID)
      return true
    } catch {
      E2EKeyManager.deleteFileKey(fileID: probeID)
      return false
    }
  }

  private func requiresKeychain() throws {
    guard keychainAvailable() else {
      throw XCTSkip("Keychain unavailable on this runner — skipping live-Keychain test.")
    }
  }

  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func randomBytes(_ count: Int) throws -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw E2EKeyManager.KeyError.generationFailed
    }
    return Data(bytes)
  }

  /// Mint an isolated household (secret + file key) and stash the previous
  /// `HouseholdIdentity` default so the test never clobbers the host state.
  /// Returns (householdId, syncCode, hash, kid, savedHouseholdDefault).
  private func makeHousehold() throws -> (String, Data, String, String, String?) {
    let saved = UserDefaults.standard.string(forKey: HouseholdIdentity.householdIDKey)
    let householdId = UUID().uuidString
    let code = try randomBytes(32)
    try E2EKeyManager.storeRawKey(code, fileID: HouseholdIdentity.accountName(for: householdId))
    try E2EKeyManager.storeRawKey(code, fileID: householdId)
    UserDefaults.standard.set(householdId, forKey: HouseholdIdentity.householdIDKey)
    let hash = HouseholdIdentity.householdHash(syncCode: code, householdId: householdId)
    let kid = HouseholdIdentity.kid(for: code)
    return (householdId, code, hash, kid, saved)
  }

  private func cleanupHousehold(
    _ householdId: String, hash: String, savedDefault: String?, dir: URL?
  ) {
    E2EKeyManager.deleteFileKey(fileID: householdId)
    E2EKeyManager.deleteFileKey(fileID: HouseholdIdentity.accountName(for: householdId))
    UserDefaults.standard.removeObject(forKey: SyncEngine.v2SinceKey(for: hash))
    UserDefaults.standard.removeObject(forKey: SyncEngine.v2SeqKey(for: hash))
    UserDefaults.standard.removeObject(forKey: SyncEngine.v2AppliedKey(for: hash))
    if let savedDefault {
      UserDefaults.standard.set(savedDefault, forKey: HouseholdIdentity.householdIDKey)
    } else {
      UserDefaults.standard.removeObject(forKey: HouseholdIdentity.householdIDKey)
    }
    if let dir { try? FileManager.default.removeItem(at: dir) }
  }

  /// Stash the device identity (UserDefaults id + Keychain seed) so device
  /// tests never clobber the host's real device identity.
  private func stashDevice() -> (String?, Data?) {
    let savedID = UserDefaults.standard.string(forKey: DeviceAuth.deviceIDKey)
    let savedSeed = DeviceAuth.loadPrivateSeed()
    return (savedID, savedSeed)
  }

  private func restoreDevice(id: String?, seed: Data?) {
    if let id {
      UserDefaults.standard.set(id, forKey: DeviceAuth.deviceIDKey)
    } else {
      UserDefaults.standard.removeObject(forKey: DeviceAuth.deviceIDKey)
    }
    if let seed {
      try? DeviceAuth.storePrivateSeed(seed)
    } else {
      DeviceAuth.deletePrivateSeed()
    }
  }

  // MARK: - Canonical string vector (pure, no Keychain)

  func testCanonicalStringVector() {
    // Known SHA256("hello") — independent of the implementation.
    XCTAssertEqual(
      DeviceAuth.sha256Hex(Data("hello".utf8)),
      "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
    // Empty-body hash.
    XCTAssertEqual(
      DeviceAuth.sha256Hex(Data()),
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    // Canonical = METHOD\npath+query\nts\nhex(SHA256(body)), hex lowercase.
    let canonical = DeviceAuth.canonicalString(
      method: "PUT", pathAndQuery: "/v2/sync/abc?since=x", ts: "123",
      body: Data("hello".utf8))
    XCTAssertEqual(
      canonical,
      "PUT\n/v2/sync/abc?since=x\n123\n2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
    XCTAssertFalse(canonical.contains("\r"))
  }

  func testSignedPathStripsOneApiPrefix() {
    let base = URL(string: "https://dollarden.app/api")!
    let routed = base.appendingPathComponent("v2/sync/abc")
    XCTAssertEqual(
      SyncClient.signedPath(for: routed), "/v2/sync/abc")
    // Query survives the strip.
    var comps = URLComponents(url: routed, resolvingAgainstBaseURL: false)!
    comps.queryItems = [URLQueryItem(name: "since", value: "x")]
    XCTAssertEqual(
      SyncClient.signedPath(for: comps.url!), "/v2/sync/abc?since=x")
    // No prefix — unchanged. A second /api is kept (only ONE stripped).
    XCTAssertEqual(
      SyncClient.signedPath(for: URL(string: "http://localhost:5006/v2/sync/abc")!),
      "/v2/sync/abc")
    XCTAssertEqual(
      SyncClient.signedPath(for: URL(string: "https://h/api/api/x")!), "/api/x")
  }

  // MARK: - Worker wrapper parse/encode (pure, no Keychain)

  func testEnvelopeCodableRoundTrip() throws {
    let envelope = SyncClient.E2EEnvelope(
      kid: "kid123", householdHash: String(repeating: "a", count: 64),
      id: UUID().uuidString, updatedAt: "2026-12-06T00:00:00.000Z",
      deviceId: UUID().uuidString, nonce: Data(repeating: 1, count: 12).base64EncodedString(),
      ciphertext: Data(repeating: 2, count: 48).base64EncodedString())
    // Worker ok() wrapper: {status,data:{envelopes,lastSeq,hasMore}}.
    let wrapper: [String: Any] = [
      "status": "ok",
      "data": [
        "envelopes": [try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope))],
        "lastSeq": 7,
        "hasMore": false,
      ],
    ]
    let data = try JSONSerialization.data(withJSONObject: wrapper)
    let decoded = try SyncClient.decodeListResponse(from: data)
    XCTAssertEqual(decoded.envelopes, [envelope])
    XCTAssertEqual(decoded.lastSeq, 7)
    XCTAssertEqual(decoded.hasMore, false)
    // Contract keys present on the envelope.
    let envJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope)) as? [String: Any]
    let keys = Set(envJSON?.keys ?? [:].keys)
    XCTAssertTrue(
      ["v", "alg", "kid", "householdHash", "id", "entity", "updatedAt",
       "deviceId", "deleted", "nonce", "ciphertext"].allSatisfy(keys.contains),
      "missing envelope keys: \(keys)")
    XCTAssertEqual(envJSON?["v"] as? Int, 1)
    XCTAssertEqual(envJSON?["alg"] as? String, "ChaChaPoly-256")
  }

  func testPushWrapperDecode() throws {
    let ids = [UUID().uuidString, UUID().uuidString]
    let body = """
      {"status":"ok","data":{"stored":\(try String(data: JSONEncoder().encode(ids), encoding: .utf8) ?? "[]")}}
      """
    let stored = try SyncClient.decodePushResponse(from: Data(body.utf8))
    XCTAssertEqual(stored, ids)
    // Shape mismatch → .decode (underlying kept), not a crash.
    XCTAssertThrowsError(
      try SyncClient.decodePushResponse(from: Data("{\"status\":\"ok\"}".utf8))
    ) { error in
      guard case SyncClient.SyncError.decode = error else {
        return XCTFail("expected .decode, got \(error)")
      }
    }
    // Wrapper shape mismatch (not an ok() wrapper) → .decode.
    XCTAssertThrowsError(
      try SyncClient.decodeListResponse(from: Data("{\"not\":\"array\"}".utf8))
    ) { error in
      guard case SyncClient.SyncError.decode = error else {
        return XCTFail("expected .decode, got \(error)")
      }
    }
    XCTAssertThrowsError(
      try SyncClient.decodeListResponse(
        from: Data(
          "{\"status\":\"ok\",\"data\":{\"envelopes\":[]}}".utf8))
    ) { error in
      guard case SyncClient.SyncError.decode = error else {
        return XCTFail("expected .decode, got \(error)")
      }
    }
  }

  // MARK: - Device sign/verify (live Keychain)

  func testDeviceSignVerifies() throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    DeviceAuth.deletePrivateSeed()
    UserDefaults.standard.removeObject(forKey: DeviceAuth.deviceIDKey)

    let creds = try DeviceAuth.ensureCredentials()
    let body = Data("{\"v\":1}".utf8)
    let (deviceId, sig) = try DeviceAuth.sign(
      method: "PUT", pathAndQuery: "/v2/sync/abc", ts: "1700000000000", body: body)
    XCTAssertEqual(deviceId, creds.deviceId)
    // Verify against the public key (std-base64 signature).
    guard let sigData = Data(base64Encoded: sig) else {
      return XCTFail("signature is not std-base64")
    }
    let canonical = DeviceAuth.canonicalString(
      method: "PUT", pathAndQuery: "/v2/sync/abc", ts: "1700000000000", body: body)
    XCTAssertTrue(
      creds.privateKey.publicKey.isValidSignature(sigData, for: Data(canonical.utf8)))
    // Different body → different signature.
    let (_, sig2) = try DeviceAuth.sign(
      method: "PUT", pathAndQuery: "/v2/sync/abc", ts: "1700000000000",
      body: Data("other".utf8))
    XCTAssertNotEqual(sig, sig2)
  }

  // MARK: - Envelope seal → open round-trip (live Keychain)

  func testSealOpenRoundTrip() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (householdId, _, hash, kid, savedDefault) = try makeHousehold()
    defer { cleanupHousehold(householdId, hash: hash, savedDefault: savedDefault, dir: dir) }

    let outbox = OutboxStore(directory: dir)
    let tx = BudgetTransaction(payee: "Coffee", amountCents: 500)
    outbox.append(.income(12345), monthKey: "2026-12")
    outbox.append(.transaction(tx), monthKey: "2026-12")
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    let envelopes = try await engine.sealPendingEnvelopes(
      hash: hash, householdId: householdId, kid: kid)
    XCTAssertEqual(envelopes.count, 2)
    for env in envelopes {
      XCTAssertEqual(env.v, 1)
      XCTAssertEqual(env.alg, "ChaChaPoly-256")
      XCTAssertEqual(env.kid, kid)
      XCTAssertEqual(env.householdHash, hash)
      XCTAssertEqual(env.entity, "outbox")
      XCTAssertFalse(env.deleted)
      XCTAssertEqual(Data(base64Encoded: env.nonce)?.count, 12)
      XCTAssertNotNil(UUID(uuidString: env.id))
      XCTAssertNotNil(UUID(uuidString: env.deviceId))
      // Canonical updatedAt: exactly YYYY-MM-DDTHH:mm:ss.sssZ.
      XCTAssertNotNil(
        env.updatedAt.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$"#,
          options: .regularExpression),
        "updatedAt must be canonical millis-Z, got \(env.updatedAt)")
    }
    let first = try await engine.openEnvelope(envelopes[0], householdId: householdId)
    XCTAssertEqual(
      first,
      SyncEngine.V2Payload(monthKey: "2026-12", change: .income(12345), entity: "budget"))
    let second = try await engine.openEnvelope(envelopes[1], householdId: householdId)
    XCTAssertEqual(second.monthKey, "2026-12")
    XCTAssertEqual(second.change, .transaction(tx))
  }

  // MARK: - Remote apply is idempotent and skips the outbox (live Keychain)

  func testApplyRemoteDedupesAndSkipsOutbox() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (householdId, _, hash, kid, savedDefault) = try makeHousehold()
    defer { cleanupHousehold(householdId, hash: hash, savedDefault: savedDefault, dir: dir) }

    let categoryID = UUID()
    let seedMonth = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "G",
        categories: [BudgetCategory(id: categoryID, name: "Food", planned: 1000)])])
    // Seed the snapshot file directly.
    struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }
    try JSONEncoder().encode(Snap(month: seedMonth, transactions: [])).write(
      to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    let store = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)
    XCTAssertTrue(outbox.pending.isEmpty)

    // Remote income + plan + transaction applied without enqueueing.
    let tx = BudgetTransaction(payee: "Remote", categoryID: categoryID, amountCents: 250)
    let payloads: [(String, OutboxChange)] = [
      ("2026-12", .income(9999)),
      ("2026-12", .plan(categoryID: categoryID, cents: 2000)),
      ("2026-12", .transaction(tx)),
    ]
    var envelopes: [SyncClient.E2EEnvelope] = []
    // Seal via a sender engine sharing the same household key.
    let senderOutbox = OutboxStore(directory: dir)
    for (scope, change) in payloads { senderOutbox.append(change, monthKey: scope) }
    let sender = await SyncEngine(
      client: client, outbox: senderOutbox, accountID: "sender-\(UUID().uuidString)")
    envelopes = try await sender.sealPendingEnvelopes(
      hash: hash, householdId: householdId, kid: kid)

    let applied = try await engine.applyRemoteEnvelopes(
      envelopes, hash: hash, householdId: householdId, store: store)
    XCTAssertEqual(applied, 3)
    let __income = await store.month.plannedIncome
    XCTAssertEqual(__income, 9999)
    let __cats = await store.month.groups.flatMap(\.categories)
    XCTAssertEqual(__cats.first(where: { $0.id == categoryID })?.planned, 2000)
    let __txc = await store.transactions.count
    XCTAssertEqual(__txc, 1)
    XCTAssertTrue(outbox.pending.isEmpty, "remote apply must not re-enqueue")

    // Re-delivery is a no-op (dedupe by envelope id): no double spent.
    let again = try await engine.applyRemoteEnvelopes(
      envelopes, hash: hash, householdId: householdId, store: store)
    XCTAssertEqual(again, 0)
    let __txc2 = await store.transactions.count
    XCTAssertEqual(__txc2, 1)
    let __cats2 = await store.month.groups.flatMap(\.categories)
    XCTAssertEqual(__cats2.first(where: { $0.id == categoryID })?.spent, 250)

    // Wrong-month payloads are ignored by the store itself (each
    // `BudgetStore` owns one month file); the deferred queue is filled by
    // `SyncEngine.applyRemoteEnvelopes`, not by the store.
    await store.applyRemoteChange(monthKey: "2026-11", change: .income(1))
    let __income2 = await store.month.plannedIncome
    XCTAssertEqual(__income2, 9999)
  }
}

/// Transport-level v2 tests with a stub `URLProtocol`: 401-retry with a
/// strictly greater ts, double-401 surfacing `.replayStranded`, no retry on
/// 400, and tombstone-all paging/mapping. Credentials are minted in-memory
/// (no Keychain), so these run on any host.
final class SyncClientTransportTests: XCTestCase {
  // MARK: - Stub harness

  final class StubURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    static var recorded: [URLRequest] = []
    static var recordedBodies: [Data] = []

    /// The URL loading system surfaces request bodies as `httpBodyStream`
    /// (not `httpBody`) by the time a protocol sees them.
    static func bodyData(of request: URLRequest) -> Data {
      if let body = request.httpBody { return body }
      guard let stream = request.httpBodyStream else { return Data() }
      stream.open()
      defer { stream.close() }
      var data = Data()
      var buffer = [UInt8](repeating: 0, count: 4096)
      while stream.hasBytesAvailable {
        let n = stream.read(&buffer, maxLength: 4096)
        if n <= 0 { break }
        data.append(buffer, count: n)
      }
      return data
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      Self.recorded.append(request)
      Self.recordedBodies.append(Self.bodyData(of: request))
      do {
        guard let handler = Self.handler else { throw URLError(.badServerResponse) }
        let (response, data) = try handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
      } catch {
        client?.urlProtocol(self, didFailWithError: error)
      }
    }

    override func stopLoading() {}
  }

  private static let hash = String(repeating: "a", count: 64)

  private func stubClient() -> (SyncClient, DeviceAuth.Credentials) {
    StubURLProtocol.recorded = []
    StubURLProtocol.recordedBodies = []
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    let creds = DeviceAuth.Credentials(
      deviceId: UUID(), privateKey: Curve25519.Signing.PrivateKey())
    let client = SyncClient(
      baseURL: URL(string: "https://sync.test")!,
      session: URLSession(configuration: config))
    return (client, creds)
  }

  private func makeEnvelope(
    id: String = UUID().uuidString,
    updatedAt: String = "2026-01-01T00:00:00.000Z",
    deleted: Bool = false
  ) -> SyncClient.E2EEnvelope {
    SyncClient.E2EEnvelope(
      kid: "den-den-hh-v1:test", householdHash: Self.hash,
      id: id, updatedAt: updatedAt,
      deviceId: UUID().uuidString, deleted: deleted,
      nonce: Data(repeating: 1, count: 12).base64EncodedString(),
      ciphertext: Data(repeating: 2, count: 48).base64EncodedString())
  }

  private static func pushBody(ids: [String]) throws -> Data {
    try JSONSerialization.data(
      withJSONObject: ["status": "ok", "data": ["stored": ids]])
  }

  private static func listBody(
    envelopes: [SyncClient.E2EEnvelope], lastSeq: Int64, hasMore: Bool
  ) throws -> Data {
    let arr = try envelopes.map {
      try JSONSerialization.jsonObject(with: JSONEncoder().encode($0))
    }
    return try JSONSerialization.data(withJSONObject: [
      "status": "ok",
      "data": ["envelopes": arr, "lastSeq": lastSeq, "hasMore": hasMore],
    ])
  }

  private func response(for request: URLRequest, status: Int) -> HTTPURLResponse {
    HTTPURLResponse(
      url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
  }

  private func ts(of request: URLRequest) -> Int64? {
    Int64(request.value(forHTTPHeaderField: "x-device-ts") ?? "")
  }

  private func decodedPUT(_ body: Data) throws -> [SyncClient.E2EEnvelope] {
    try JSONDecoder().decode([SyncClient.E2EEnvelope].self, from: body)
  }

  // MARK: - 401 retry

  func testE2EPushRetriesOnceAfter401() async throws {
    let (client, creds) = stubClient()
    let env = makeEnvelope()
    var calls = 0
    StubURLProtocol.handler = { request in
      calls += 1
      if calls == 1 {
        return (self.response(for: request, status: 401), Data())
      }
      return (
        self.response(for: request, status: 200),
        try Self.pushBody(ids: [env.id]))
    }
    let stored = try await client.e2ePush(
      hash: Self.hash, envelopes: [env], device: creds)
    XCTAssertEqual(stored, [env.id])
    XCTAssertEqual(StubURLProtocol.recorded.count, 2)
    // Retry re-signs with a strictly greater ts (same signature scope).
    let first = ts(of: StubURLProtocol.recorded[0])
    let second = ts(of: StubURLProtocol.recorded[1])
    XCTAssertNotNil(first)
    XCTAssertNotNil(second)
    XCTAssertGreaterThan(second!, first!)
    XCTAssertEqual(
      StubURLProtocol.recorded[1].httpMethod, "PUT")
  }

  func testE2EPushDouble401ThrowsReplayStranded() async throws {
    let (client, creds) = stubClient()
    StubURLProtocol.handler = { request in
      (self.response(for: request, status: 401), Data())
    }
    do {
      _ = try await client.e2ePush(
        hash: Self.hash, envelopes: [self.makeEnvelope()], device: creds)
      XCTFail("expected replayStranded")
    } catch let error as SyncClient.SyncError {
      guard case .replayStranded = error else {
        return XCTFail("expected replayStranded, got \(error)")
      }
    }
    // Exactly bounded retries, then give up (no hammering a stranded clock).
    XCTAssertEqual(StubURLProtocol.recorded.count, SyncClient.e2ePushMaxAttempts)
  }

  func testE2EPushNoRetryOn400() async throws {
    let (client, creds) = stubClient()
    StubURLProtocol.handler = { request in
      (self.response(for: request, status: 400), Data())
    }
    do {
      _ = try await client.e2ePush(
        hash: Self.hash, envelopes: [self.makeEnvelope()], device: creds)
      XCTFail("expected http(400)")
    } catch let error as SyncClient.SyncError {
      guard case .http(400) = error else {
        return XCTFail("expected http(400), got \(error)")
      }
    }
    XCTAssertEqual(StubURLProtocol.recorded.count, 1)
  }

  func testRetryTsStrictlyIncreasing() {
    let ts = SyncClient.deviceTs()
    XCTAssertNotNil(Int64(ts))
    XCTAssertGreaterThan(Int64(SyncClient.retryTs(after: ts))!, Int64(ts)!)
    // A future ts advances by exactly one (never backwards, never jumps).
    let future = String(Int64(ts)! + 240_000)
    XCTAssertEqual(Int64(SyncClient.retryTs(after: future))!, Int64(future)! + 1)
  }

  func testE2EPushRetriesThroughBurst() async throws {
    let (client, creds) = stubClient()
    let env = makeEnvelope()
    var calls = 0
    StubURLProtocol.handler = { request in
      calls += 1
      // First two attempts 401 (consumed ts), third succeeds.
      if calls <= 2 {
        return (self.response(for: request, status: 401), Data())
      }
      return (
        self.response(for: request, status: 200),
        try Self.pushBody(ids: [env.id]))
    }
    let stored = try await client.e2ePush(
      hash: Self.hash, envelopes: [env], device: creds)
    XCTAssertEqual(stored, [env.id])
    XCTAssertEqual(StubURLProtocol.recorded.count, 3)
    let tss = StubURLProtocol.recorded.map { Int64($0.value(forHTTPHeaderField: "x-device-ts") ?? "")! }
    XCTAssertEqual(tss, tss.sorted(), "retry ts must strictly increase")
    XCTAssertEqual(Set(tss).count, 3)
  }

  // MARK: - Tombstone mapping (pure)

  func testTombstoneBumpsUpdatedAtToNow() {
    let old = makeEnvelope(updatedAt: "2026-01-01T00:00:00.000Z")
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    let tomb = SyncClient.tombstone(old, nowMs: nowMs)
    XCTAssertTrue(tomb.deleted)
    XCTAssertEqual(tomb.id, old.id)
    XCTAssertEqual(tomb.nonce, old.nonce)
    XCTAssertEqual(tomb.ciphertext, old.ciphertext)
    XCTAssertGreaterThanOrEqual(SyncClient.isoMs(tomb.updatedAt)!, nowMs)
    XCTAssertNotNil(
      tomb.updatedAt.range(
        of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$"#,
        options: .regularExpression),
      "tombstone updatedAt must stay canonical, got \(tomb.updatedAt)")
  }

  func testTombstoneKeepsFutureUpdatedAt() {
    // An envelope stored with a future updatedAt (within the relay's +1h
    // bound) keeps its ts — bumping down to now would lose the LWW.
    let futureMs = Int64(Date().timeIntervalSince1970 * 1000) + 1_800_000
    let future = makeEnvelope(updatedAt: SyncClient.isoString(futureMs))
    let tomb = SyncClient.tombstone(future, nowMs: futureMs - 1_800_000)
    XCTAssertTrue(tomb.deleted)
    XCTAssertEqual(tomb.updatedAt, future.updatedAt)
  }

  // MARK: - Tombstone-all transport

  func testE2ETombstoneAllPagesAndSkipsDeleted() async throws {
    let (client, creds) = stubClient()
    let liveA = makeEnvelope(updatedAt: "2026-01-01T00:00:00.000Z")
    let deadB = makeEnvelope(updatedAt: "2026-01-02T00:00:00.000Z", deleted: true)
    let liveC = makeEnvelope(updatedAt: "2026-03-01T00:00:00.000Z")
    StubURLProtocol.handler = { request in
      if request.httpMethod == "GET" {
        let comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
        let afterSeq = comps?.queryItems?.first(where: { $0.name == "afterSeq" })?.value
        if afterSeq == nil {
          return (
            self.response(for: request, status: 200),
            try Self.listBody(envelopes: [liveA, deadB], lastSeq: 5, hasMore: true))
        }
        XCTAssertEqual(afterSeq, "5")
        return (
          self.response(for: request, status: 200),
          try Self.listBody(envelopes: [liveC], lastSeq: 9, hasMore: false))
      }
      // PUT: ack whatever ids were sent.
      let batch = try self.decodedPUT(StubURLProtocol.bodyData(of: request))
      return (
        self.response(for: request, status: 200),
        try Self.pushBody(ids: batch.map(\.id)))
    }
    let stored = try await client.e2eTombstoneAll(hash: Self.hash, device: creds)
    XCTAssertEqual(Set(stored), Set([liveA.id, liveC.id]))
    // Two-phase wipe: listing completes before any push, so both pages'
    // tombstones go out in a single batch.
    let puts = StubURLProtocol.recorded.filter { $0.httpMethod == "PUT" }
    XCTAssertEqual(puts.count, 1)
    let putBodies = zip(StubURLProtocol.recorded, StubURLProtocol.recordedBodies)
      .filter { $0.0.httpMethod == "PUT" }.map(\.1)
    let tombs = try decodedPUT(putBodies[0])
    XCTAssertEqual(Set(tombs.map(\.id)), Set([liveA.id, liveC.id]))
    XCTAssertTrue(tombs.allSatisfy(\.deleted))
    // Untouched wire fields survive the tombstone flip.
    let tombA = try XCTUnwrap(tombs.first(where: { $0.id == liveA.id }))
    XCTAssertEqual(tombA.nonce, liveA.nonce)
    XCTAssertEqual(tombA.ciphertext, liveA.ciphertext)
    XCTAssertEqual(tombA.kid, liveA.kid)
    XCTAssertEqual(tombA.householdHash, liveA.householdHash)
    XCTAssertGreaterThanOrEqual(
      SyncClient.isoMs(tombA.updatedAt)!, SyncClient.isoMs(liveA.updatedAt)!)
    let tombC = try XCTUnwrap(tombs.first(where: { $0.id == liveC.id }))
    XCTAssertEqual(tombC.ciphertext, liveC.ciphertext)
  }

  func testE2ETombstoneAllPagesPastEmptyPage() async throws {
    let (client, creds) = stubClient()
    let liveA = makeEnvelope(updatedAt: "2026-01-01T00:00:00.000Z")
    let liveB = makeEnvelope(updatedAt: "2026-03-01T00:00:00.000Z")
    var fiveVisits = 0
    StubURLProtocol.handler = { request in
      if request.httpMethod == "GET" {
        let comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
        let afterSeq = comps?.queryItems?.first(where: { $0.name == "afterSeq" })?.value
        switch afterSeq {
        case nil:
          return (
            self.response(for: request, status: 200),
            try Self.listBody(envelopes: [liveA], lastSeq: 5, hasMore: true))
        case "5":
          fiveVisits += 1
          if fiveVisits == 1 {
            // Truncated proxy: empty page that still claims more.
            return (
              self.response(for: request, status: 200),
              try Self.listBody(envelopes: [], lastSeq: 5, hasMore: true))
          }
          return (
            self.response(for: request, status: 200),
            try Self.listBody(envelopes: [liveB], lastSeq: 9, hasMore: false))
        default:
          throw URLError(.cannotParseResponse, userInfo: ["afterSeq": afterSeq ?? "nil"])
        }
      }
      let batch = try self.decodedPUT(StubURLProtocol.bodyData(of: request))
      return (
        self.response(for: request, status: 200),
        try Self.pushBody(ids: batch.map(\.id)))
    }
    let stored = try await client.e2eTombstoneAll(hash: Self.hash, device: creds)
    // Both live envelopes tombstoned despite the empty middle page.
    XCTAssertEqual(Set(stored), Set([liveA.id, liveB.id]))
  }

  func testE2ETombstoneAllChunksBigBuckets() async throws {
    let (client, creds) = stubClient()
    let envs = (0..<505).map { _ in makeEnvelope() }
    StubURLProtocol.handler = { request in
      if request.httpMethod == "GET" {
        return (
          self.response(for: request, status: 200),
          try Self.listBody(envelopes: envs, lastSeq: 505, hasMore: false))
      }
      let batch = try self.decodedPUT(StubURLProtocol.bodyData(of: request))
      XCTAssertLessThanOrEqual(batch.count, 500)
      XCTAssertTrue(batch.allSatisfy(\.deleted))
      return (
        self.response(for: request, status: 200),
        try Self.pushBody(ids: batch.map(\.id)))
    }
    let stored = try await client.e2eTombstoneAll(hash: Self.hash, device: creds)
    XCTAssertEqual(stored.count, 505)
    let puts = StubURLProtocol.recorded.filter { $0.httpMethod == "PUT" }
    XCTAssertEqual(puts.count, 2, "505 tombstones go out as 500 + 1")
  }

  func testE2ETombstoneAllReportsPartialWipe() async throws {
    let (client, creds) = stubClient()
    let envs = (0..<505).map { _ in makeEnvelope() }
    StubURLProtocol.handler = { request in
      if request.httpMethod == "GET" {
        return (
          self.response(for: request, status: 200),
          try Self.listBody(envelopes: envs, lastSeq: 505, hasMore: false))
      }
      // First batch fails; the wipe must continue and report both lists.
      let batch = try self.decodedPUT(StubURLProtocol.bodyData(of: request))
      if batch.count == 500 {
        return (self.response(for: request, status: 500), Data())
      }
      return (
        self.response(for: request, status: 200),
        try Self.pushBody(ids: batch.map(\.id)))
    }
    do {
      _ = try await client.e2eTombstoneAll(hash: Self.hash, device: creds)
      XCTFail("expected partialWipe")
    } catch let error as SyncClient.SyncError {
      guard case .partialWipe(let stored, let failed) = error else {
        return XCTFail("expected partialWipe, got \(error)")
      }
      XCTAssertEqual(stored.count, 5)
      XCTAssertEqual(failed.count, 500)
    }
  }
}
