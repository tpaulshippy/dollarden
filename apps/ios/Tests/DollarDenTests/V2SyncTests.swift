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
    // Empty-body hash (DELETE / wipe path).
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

  // MARK: - Worker wrapper parse/encode (pure, no Keychain)

  func testEnvelopeCodableRoundTrip() throws {
    let envelope = SyncClient.E2EEnvelope(
      kid: "kid123", householdHash: String(repeating: "a", count: 64),
      id: UUID().uuidString, updatedAt: "2026-12-06T00:00:00.000Z",
      deviceId: UUID().uuidString, nonce: Data(repeating: 1, count: 12).base64EncodedString(),
      ciphertext: Data(repeating: 2, count: 48).base64EncodedString())
    let data = try JSONEncoder().encode([envelope])
    let decoded = try SyncClient.decodeListResponse(from: data)
    XCTAssertEqual(decoded, [envelope])
    // Contract keys present.
    let json = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    let keys = Set(json?.first?.keys ?? [:].keys)
    XCTAssertTrue(
      ["v", "alg", "kid", "householdHash", "id", "entity", "updatedAt",
       "deviceId", "deleted", "nonce", "ciphertext"].allSatisfy(keys.contains),
      "missing envelope keys: \(keys)")
    XCTAssertEqual(json?.first?["v"] as? Int, 1)
    XCTAssertEqual(json?.first?["alg"] as? String, "ChaChaPoly-256")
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
    XCTAssertThrowsError(
      try SyncClient.decodeListResponse(from: Data("{\"not\":\"array\"}".utf8))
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

  func testSealOpenRoundTrip() throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let (householdId, _, hash, kid, savedDefault) = try makeHousehold()
    let dir = try makeTempDir()
    defer { cleanupHousehold(householdId, hash: hash, savedDefault: savedDefault, dir: dir) }

    let outbox = OutboxStore(directory: dir)
    let tx = BudgetTransaction(payee: "Coffee", amountCents: 500)
    outbox.append(.income(12345), monthKey: "2026-12")
    outbox.append(.transaction(tx), monthKey: "2026-12")
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = SyncEngine(client: client, outbox: outbox)

    let envelopes = try engine.sealPendingEnvelopes(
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
    }
    let first = try engine.openEnvelope(envelopes[0], householdId: householdId)
    XCTAssertEqual(first, SyncEngine.V2Payload(monthKey: "2026-12", change: .income(12345)))
    let second = try engine.openEnvelope(envelopes[1], householdId: householdId)
    XCTAssertEqual(second.monthKey, "2026-12")
    XCTAssertEqual(second.change, .transaction(tx))
  }

  // MARK: - Remote apply is idempotent and skips the outbox (live Keychain)

  func testApplyRemoteDedupesAndSkipsOutbox() throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let (householdId, _, hash, kid, savedDefault) = try makeHousehold()
    let dir = try makeTempDir()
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
    let store = BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = SyncEngine(client: client, outbox: outbox)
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
    let sender = SyncEngine(
      client: client, outbox: senderOutbox, accountID: "sender-\(UUID().uuidString)")
    envelopes = try sender.sealPendingEnvelopes(
      hash: hash, householdId: householdId, kid: kid)

    let applied = try engine.applyRemoteEnvelopes(
      envelopes, hash: hash, householdId: householdId, store: store)
    XCTAssertEqual(applied, 3)
    XCTAssertEqual(store.month.plannedIncome, 9999)
    XCTAssertEqual(
      store.month.groups.flatMap(\.categories).first(where: { $0.id == categoryID })?.planned,
      2000)
    XCTAssertEqual(store.transactions.count, 1)
    XCTAssertTrue(outbox.pending.isEmpty, "remote apply must not re-enqueue")

    // Re-delivery is a no-op (dedupe by envelope id): no double spent.
    let again = try engine.applyRemoteEnvelopes(
      envelopes, hash: hash, householdId: householdId, store: store)
    XCTAssertEqual(again, 0)
    XCTAssertEqual(store.transactions.count, 1)
    XCTAssertEqual(
      store.month.groups.flatMap(\.categories).first(where: { $0.id == categoryID })?.spent,
      250)

    // Wrong-month payloads are ignored.
    store.applyRemoteChange(monthKey: "2026-11", change: .income(1))
    XCTAssertEqual(store.month.plannedIncome, 9999)
  }
}
