import CryptoKit
import Security
import XCTest

@testable import DollarDen

/// keep-cooking-style local identity: no username/password. Covers
/// `HouseholdIdentity` stability/derivations plus the kc3 compact invite
/// round-trip, strict-framing rejection, and join storage. No JSON vectors:
/// invites are `kc3.` + base64url-no-pad only.
final class HouseholdIdentityTests: XCTestCase {
  // MARK: - Harness

  /// Live-Keychain probe (mirrors `E2EKeyManagerTests`): runners without
  /// Keychain access fail even a trivial generate+delete round-trip.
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

  /// Save the real `HouseholdIdentity` default, then clear it so identity
  /// tests mint in isolation. Returns the saved value for `restoreHousehold`.
  @discardableResult
  private func stashHouseholdDefault() -> String? {
    let saved = UserDefaults.standard.string(forKey: HouseholdIdentity.householdIDKey)
    UserDefaults.standard.removeObject(forKey: HouseholdIdentity.householdIDKey)
    return saved
  }

  private func restoreHousehold(_ saved: String?) {
    if let saved {
      UserDefaults.standard.set(saved, forKey: HouseholdIdentity.householdIDKey)
    } else {
      UserDefaults.standard.removeObject(forKey: HouseholdIdentity.householdIDKey)
    }
  }

  private func randomSyncCode() throws -> Data {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw E2EKeyManager.KeyError.generationFailed
    }
    return Data(bytes)
  }

  /// Wrap a raw payload as kc3 text (mirrors `exportCompact` framing without
  /// going through it, so invalid payloads can be crafted byte-exactly).
  private func kc3(_ payload: Data) -> String {
    E2EKeyManager.compactPrefix + E2EKeyManager.base64URLUnpadded(payload)
  }

  private func payloadBytes(hid: String, syncCode: Data, hint: Data?) -> Data {
    let hidBytes = Array(hid.utf8)
    var payload = Data()
    payload.append(0x03)
    payload.append(UInt8(hidBytes.count))
    payload.append(contentsOf: hidBytes)
    payload.append(syncCode)
    payload.append(UInt8(hint?.count ?? 0))
    if let hint { payload.append(hint) }
    return payload
  }

  private func assertInvalidInvite(_ code: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertThrowsError(try E2EKeyManager.parseCompact(code), file: file, line: line) { error in
      XCTAssertEqual(error as? E2EKeyManager.KeyError, .invalidInvite, file: file, line: line)
    }
  }

  // MARK: - Identity stability (live Keychain)

  func testEnsureIdentityStableAcrossCalls() throws {
    try requiresKeychain()
    let saved = stashHouseholdDefault()
    defer { restoreHousehold(saved) }
    var created: [String] = []
    defer {
      for id in created {
        E2EKeyManager.deleteFileKey(fileID: HouseholdIdentity.accountName(for: id))
      }
    }

    let first = try HouseholdIdentity.ensureIdentity()
    created.append(first)
    XCTAssertNotNil(UUID(uuidString: first), "householdId must be a UUID string")
    let firstCode = try HouseholdIdentity.loadSyncCode(householdId: first)
    XCTAssertEqual(firstCode.count, 32)

    // Second call mints nothing: same id, same secret bytes.
    let second = try HouseholdIdentity.ensureIdentity()
    XCTAssertEqual(second, first)
    XCTAssertEqual(try HouseholdIdentity.loadSyncCode(householdId: first), firstCode)
    XCTAssertEqual(UserDefaults.standard.string(forKey: HouseholdIdentity.householdIDKey), first)
  }

  // MARK: - Pure derivations (no Keychain needed)

  func testKidAndHouseholdHashRecompute() throws {
    // Fixed vector so the recomputation is independent of the call under test.
    let syncCode = Data((0..<32).map { UInt8($0) })
    let householdId = "123E4567-E89B-12D3-A456-426614174000"

    let kid = HouseholdIdentity.kid(for: syncCode)
    let digest = SHA256.hash(data: syncCode)
    let expectedB64URL =
      Data(digest)
      .base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
    XCTAssertEqual(kid, String(expectedB64URL.prefix(12)))
    XCTAssertEqual(kid.count, 12)
    XCTAssertFalse(kid.contains("+"), "kid must be base64url")
    XCTAssertFalse(kid.contains("/"), "kid must be base64url")
    XCTAssertFalse(kid.contains("="), "kid must carry no padding")

    let hash = HouseholdIdentity.householdHash(syncCode: syncCode, householdId: householdId)
    var input = Data("den-den-hh-v1".utf8)
    input.append(syncCode)
    input.append(contentsOf: householdId.utf8)
    let expectedHash = SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    XCTAssertEqual(hash, expectedHash)
    XCTAssertEqual(hash.count, 64)

    // Different secret or household binds a different fingerprint.
    XCTAssertNotEqual(
      HouseholdIdentity.kid(for: Data(repeating: 1, count: 32)), kid)
    XCTAssertNotEqual(
      HouseholdIdentity.householdHash(syncCode: syncCode, householdId: UUID().uuidString), hash)
  }

  // MARK: - kc3 round-trip (pure: no Keychain needed)

  func testKnownAnswerVector() throws {
    // Fixed inputs → byte-exact kc3 text (no hint).
    let syncCode = Data((0..<32).map { UInt8($0) })
    let householdId = "123E4567-E89B-12D3-A456-426614174000"
    let code = E2EKeyManager.exportCompact(
      householdId: householdId, syncCode: syncCode, hint: nil)
    XCTAssertEqual(
      code,
      "kc3.AyQxMjNFNDU2Ny1FODlCLTEyRDMtQTQ1Ni00MjY2MTQxNzQwMDAAAQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHwA")

    let parsed = try E2EKeyManager.parseCompact(code)
    XCTAssertEqual(parsed.householdId, householdId)
    XCTAssertEqual(parsed.syncCode, syncCode)
    XCTAssertNil(parsed.hint)
  }

  func testExportParseRoundTripNoHint() throws {
    let syncCode = try randomSyncCode()
    let householdId = UUID().uuidString

    let code = E2EKeyManager.exportCompact(
      householdId: householdId, syncCode: syncCode, hint: nil)
    XCTAssertFalse(code.isEmpty)
    XCTAssertTrue(code.hasPrefix("kc3."), "case-sensitive kc3 prefix")
    let body = String(code.dropFirst("kc3.".count))
    XCTAssertFalse(body.contains("+"), "base64url alphabet only")
    XCTAssertFalse(body.contains("/"), "base64url alphabet only")
    XCTAssertFalse(body.contains("="), "no padding")

    let parsed = try E2EKeyManager.parseCompact(code)
    XCTAssertEqual(parsed.householdId, householdId)
    XCTAssertEqual(parsed.syncCode, syncCode)
    XCTAssertNil(parsed.hint, "nil hint exports as absent")
  }

  func testRoundTripWithHint() throws {
    let syncCode = try randomSyncCode()
    let householdId = UUID().uuidString

    let code = E2EKeyManager.exportCompact(
      householdId: householdId, syncCode: syncCode, hint: "https://relay.example")
    let parsed = try E2EKeyManager.parseCompact(code)
    XCTAssertEqual(parsed.householdId, householdId)
    XCTAssertEqual(parsed.syncCode, syncCode)
    XCTAssertEqual(parsed.hint, "https://relay.example")
  }

  func testOuterASCIIWhitespaceTrimmed() throws {
    let code = E2EKeyManager.exportCompact(
      householdId: UUID().uuidString, syncCode: try randomSyncCode(), hint: nil)
    // Outer ASCII whitespace ONLY (space \t \n \r \f \v) is stripped.
    let padded = " \t\n\r\u{0B}\u{0C}" + code + "\u{0C}\u{0B}\r\n\t "
    let parsed = try E2EKeyManager.parseCompact(padded)
    XCTAssertEqual(parsed.syncCode, try E2EKeyManager.parseCompact(code).syncCode)
  }

  // MARK: - Strict framing rejection (pure)

  func testNotAnInviteRejected() throws {
    assertInvalidInvite("   ")
    assertInvalidInvite("")
    assertInvalidInvite("not-an-invite")
    // JSON is not an invite: no JSON fallback.
    assertInvalidInvite("{\"v\":1}")
    // Case-sensitive prefix.
    let code = E2EKeyManager.exportCompact(
      householdId: UUID().uuidString, syncCode: try randomSyncCode(), hint: nil)
    assertInvalidInvite("KC3." + code.dropFirst("kc3.".count))
    assertInvalidInvite("kc3." + "")
  }

  func testInnerWhitespaceFails() throws {
    let code = E2EKeyManager.exportCompact(
      householdId: UUID().uuidString, syncCode: try randomSyncCode(), hint: nil)
    let mid = code.index(code.startIndex, offsetBy: code.count / 2)
    assertInvalidInvite(String(code[..<mid]) + " " + String(code[mid...]))
    assertInvalidInvite(String(code[..<mid]) + "\n" + String(code[mid...]))
    assertInvalidInvite(String(code[..<mid]) + "\t" + String(code[mid...]))
  }

  func testBadAlphabetRejected() throws {
    let code = E2EKeyManager.exportCompact(
      householdId: UUID().uuidString, syncCode: try randomSyncCode(), hint: nil)
    // Standard-base64 chars and padding are outside the kc3 alphabet.
    assertInvalidInvite(code + "=")
    let body = String(code.dropFirst("kc3.".count))
    assertInvalidInvite("kc3." + String(body.prefix(10)) + "+" + String(body.dropFirst(10)))
    // Non-breaking space is NOT outer-ASCII-whitespace: it must fail even
    // at the edges.
    assertInvalidInvite("\u{A0}" + code)
    assertInvalidInvite(code + "\u{A0}")
    assertInvalidInvite("kc3.\u{A0}" + code.dropFirst("kc3.".count))
  }

  func testWrongVersionRejected() throws {
    let syncCode = try randomSyncCode()
    let hid = UUID().uuidString
    var payload = payloadBytes(hid: hid, syncCode: syncCode, hint: nil)
    payload[0] = 0x02
    assertInvalidInvite(kc3(payload))
    payload[0] = 0x04
    assertInvalidInvite(kc3(payload))
  }

  func testEmptyHidRejected() throws {
    let syncCode = try randomSyncCode()
    var payload = Data([0x03, 0x00])
    payload.append(syncCode)
    payload.append(0x00)
    assertInvalidInvite(kc3(payload))
  }

  func testTrailingByteRejected() throws {
    let code = E2EKeyManager.exportCompact(
      householdId: UUID().uuidString, syncCode: try randomSyncCode(), hint: nil)
    let body = String(code.dropFirst("kc3.".count))
    var b64 = body
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
    var payload = Data(base64Encoded: b64, options: [])!
    payload.append(0xFF)
    assertInvalidInvite(kc3(payload))
  }

  func testHintLenMismatchRejected() throws {
    let syncCode = try randomSyncCode()
    let hid = UUID().uuidString
    // hintLen declares 5 but no hint bytes follow.
    var payload = payloadBytes(hid: hid, syncCode: syncCode, hint: nil)
    payload[payload.count - 1] = 0x05
    assertInvalidInvite(kc3(payload))
    // Truncated payload: hid + secret cut short of the framing.
    let truncated = payload.dropLast(5)
    assertInvalidInvite(kc3(Data(truncated)))
  }

  func testTamperedPayloadRejected() throws {
    let syncCode = try randomSyncCode()
    let hid = UUID().uuidString
    let valid = payloadBytes(hid: hid, syncCode: syncCode, hint: nil)
    // Flip the version byte in transit → wrong version.
    var tampered = valid
    tampered[0] ^= 0x01
    assertInvalidInvite(kc3(tampered))
    // Flip the hidLen byte → framing no longer matches.
    tampered = valid
    tampered[1] ^= 0x01
    assertInvalidInvite(kc3(tampered))
    // Flip a sync byte AND the hintLen byte (keeps length, breaks framing).
    tampered = valid
    tampered[10] ^= 0xFF
    tampered[tampered.count - 1] = 0x07
    assertInvalidInvite(kc3(tampered))
  }

  // MARK: - Join stores key; seal/open works (live Keychain)

  func testJoinStoresKeyAndSealOpenWorks() throws {
    try requiresKeychain()
    let saved = stashHouseholdDefault()
    defer { restoreHousehold(saved) }

    let householdId = UUID().uuidString
    let syncCode = try randomSyncCode()
    defer {
      E2EKeyManager.deleteFileKey(fileID: householdId)
      E2EKeyManager.deleteFileKey(fileID: HouseholdIdentity.accountName(for: householdId))
    }

    let code = E2EKeyManager.exportCompact(
      householdId: householdId, syncCode: syncCode, hint: nil)

    // Joiner parses (no Keychain I/O) then adopts: parse → store
    // (delete-then-add, no duplicate throw) → adopt.
    let parsed = try E2EKeyManager.parseCompact(code)
    XCTAssertEqual(parsed.householdId, householdId)
    XCTAssertEqual(parsed.syncCode, syncCode)
    let adopted = try HouseholdIdentity.acceptInvite(code)
    XCTAssertEqual(adopted, householdId)
    XCTAssertEqual(HouseholdIdentity.storedHouseholdId, householdId)

    // Idempotent: re-join must not duplicate-throw.
    XCTAssertEqual(try HouseholdIdentity.acceptInvite(code), householdId)

    let payload = Data("den-sync-probe".utf8)
    let sealed = try E2EKeyManager.seal(payload, fileID: householdId)
    XCTAssertEqual(try E2EKeyManager.open(sealed, fileID: householdId), payload)
  }

  func testAcceptInviteSecretFirstAndSwitchDetectable() throws {
    try requiresKeychain()
    let saved = stashHouseholdDefault()
    defer { restoreHousehold(saved) }

    // Existing local household the join must displace.
    let oldId = try HouseholdIdentity.ensureIdentity()
    defer {
      E2EKeyManager.deleteFileKey(fileID: HouseholdIdentity.accountName(for: oldId))
    }

    let newId = UUID().uuidString
    let syncCode = try randomSyncCode()
    defer {
      E2EKeyManager.deleteFileKey(fileID: newId)
      E2EKeyManager.deleteFileKey(fileID: HouseholdIdentity.accountName(for: newId))
    }
    let code = E2EKeyManager.exportCompact(
      householdId: newId, syncCode: syncCode, hint: nil)

    // One call stores secret(s) then metadata and reports the new id.
    let returned = try HouseholdIdentity.acceptInvite(code)
    XCTAssertEqual(returned, newId)
    XCTAssertNotEqual(returned, oldId, "caller must see the household switch")
    XCTAssertEqual(
      try HouseholdIdentity.loadSyncCode(householdId: newId), syncCode,
      "secret must be stored before metadata is trusted")
    let payload = Data("post-switch".utf8)
    XCTAssertEqual(
      try E2EKeyManager.open(try E2EKeyManager.seal(payload, fileID: newId), fileID: newId),
      payload)
  }
}
