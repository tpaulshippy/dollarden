import CryptoKit
import Foundation
import Security

/// Device identity for the blind `v2/sync` transport.
///
/// - `deviceId` is a UUID string in UserDefaults (`den.dollar.device.id`).
/// - The Ed25519 private seed (32B) lives in the Keychain as a generic
///   password (`service "den.dollar.device"`, `account "ed25519"`,
///   `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`). The public key is
///   derived, never stored.
/// - `enrollIfNeeded(baseURL:householdHash:inviteCode:)` POSTs
///   `/v2/devices` with the household binding. Idempotent on rejoin:
///   200/201 ok; 403 means the occupied household needs a fresh server
///   invite (no rotation — ask the host); 409/410 rotate the deviceId
///   (+ fresh keypair) and retry once.
/// - `sign(method:pathAndQuery:ts:body:)` returns std-base64 Ed25519 over
///   `METHOD\npath+query\nts\nhex(SHA256(body))` (hex lowercase).
public enum DeviceAuth {
  public static let deviceIDKey = "den.dollar.device.id"
  public static let service = "den.dollar.device"
  public static let account = "ed25519"

  public enum AuthError: Error, Equatable {
    case missingIdentity
    case http(Int)
    case keychain(OSStatus)
  }

  /// Credentials held in UserDefaults (deviceId) + Keychain (private seed).
  public struct Credentials: Sendable {
    public var deviceId: UUID
    public var privateKey: Curve25519.Signing.PrivateKey

    public init(deviceId: UUID, privateKey: Curve25519.Signing.PrivateKey) {
      self.deviceId = deviceId
      self.privateKey = privateKey
    }

    public var publicKeyData: Data {
      Data(privateKey.publicKey.rawRepresentation)
    }

    public var publicKeyB64: String {
      publicKeyData.base64EncodedString()
    }
  }

  // MARK: - Storage

  public static var currentDeviceId: UUID? {
    guard let raw = UserDefaults.standard.string(forKey: deviceIDKey) else { return nil }
    return UUID(uuidString: raw)
  }

  @discardableResult
  public static func ensureDeviceId() -> UUID {
    if let existing = currentDeviceId { return existing }
    let fresh = UUID()
    UserDefaults.standard.set(fresh.uuidString, forKey: deviceIDKey)
    return fresh
  }

  /// Mint a fresh deviceId + keypair, replacing the old ones. Used on
  /// 409/410 from enrollment (server rejected this device).
  @discardableResult
  public static func rotateCredentials() throws -> Credentials {
    let fresh = UUID()
    UserDefaults.standard.set(fresh.uuidString, forKey: deviceIDKey)
    deletePrivateSeed()
    let key = Curve25519.Signing.PrivateKey()
    try storePrivateSeed(Data(key.rawRepresentation))
    return Credentials(deviceId: fresh, privateKey: key)
  }

  public static func loadCredentials() throws -> Credentials {
    guard let id = currentDeviceId else { throw AuthError.missingIdentity }
    guard let seed = loadPrivateSeed() else { throw AuthError.missingIdentity }
    do {
      let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
      return Credentials(deviceId: id, privateKey: key)
    } catch {
      throw AuthError.missingIdentity
    }
  }

  @discardableResult
  public static func ensureCredentials() throws -> Credentials {
    if let creds = try? loadCredentials() { return creds }
    let id = ensureDeviceId()
    if let seed = loadPrivateSeed(), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) {
      return Credentials(deviceId: id, privateKey: key)
    }
    let key = Curve25519.Signing.PrivateKey()
    try storePrivateSeed(Data(key.rawRepresentation))
    return Credentials(deviceId: id, privateKey: key)
  }

  static func loadPrivateSeed() -> Data? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else {
      return nil
    }
    guard let data = item as? Data, data.count == 32 else { return nil }
    return data
  }

  static func storePrivateSeed(_ seed: Data) throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(query as CFDictionary)
    let add: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecValueData as String: seed,
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let status = SecItemAdd(add as CFDictionary, nil)
    guard status == errSecSuccess else { throw AuthError.keychain(status) }
  }

  static func deletePrivateSeed() {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(query as CFDictionary)
  }

  /// For test cleanup.
  static func deleteIdentity() {
    UserDefaults.standard.removeObject(forKey: deviceIDKey)
    deletePrivateSeed()
  }

  // MARK: - Canonical + signing

  /// Lowercase hex of SHA256(body).
  public static func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  /// `METHOD\npath+query\nts\nhex(SHA256(body))`.
  public static func canonicalString(
    method: String, pathAndQuery: String, ts: String, body: Data
  ) -> String {
    "\(method)\n\(pathAndQuery)\n\(ts)\n\(sha256Hex(body))"
  }

  /// Sign the canonical string for a request. Returns the deviceId used and
  /// the std-base64 signature.
  public static func sign(
    method: String, pathAndQuery: String, ts: String, body: Data
  ) throws -> (deviceId: UUID, signature: String) {
    let creds = try loadCredentials()
    let canonical = canonicalString(method: method, pathAndQuery: pathAndQuery, ts: ts, body: body)
    let sig = try creds.privateKey.signature(for: Data(canonical.utf8))
    return (creds.deviceId, Data(sig).base64EncodedString())
  }

  // MARK: - Enrollment

  struct EnrollRequest: Encodable {
    var deviceId: String
    var publicKey: String
    var householdHash: String
    var inviteCode: String?
  }

  struct InviteResponse: Decodable {
    var status: String
    var data: InviteData
  }

  struct InviteData: Decodable {
    var code: String
    var expiresAt: String
  }

  /// Household-bound server invite minted by `mintInviteCode` (single-use,
  /// 24h). Distinct from the kc3 file-key invite: this authorizes
  /// *enrollment* and carries no key material.
  public struct ServerInvite: Sendable {
    public var code: String
    public var expiresAt: String
  }

  /// POST `{baseURL}/v2/devices` with `{deviceId, publicKey, householdHash,
  /// inviteCode?}`. The first device claims the household openly; later
  /// joins and household switches need the `inviteCode` from
  /// `mintInviteCode` on an already-bound device.
  /// 200/201 → ok. 403 → the household is occupied and the code is missing
  /// or invalid: surfaces as `AuthError.http(403)` (rotating cannot fix it —
  /// ask the host for a fresh code). 409/410 → rotate deviceId (+ fresh
  /// keypair) and retry once; only 200/201 return — a rejected retry throws
  /// `AuthError.http(retry)`. Anything else → `AuthError.http(status)`.
  public static func enrollIfNeeded(
    baseURL: URL, householdHash: String, inviteCode: String? = nil,
    session: URLSession = .shared
  ) async throws {
    var creds = try ensureCredentials()
    let url = baseURL.appendingPathComponent("v2/devices")
    func post(_ c: Credentials, code: String?) async throws -> Int {
      var request = URLRequest(url: url)
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONEncoder().encode(
        EnrollRequest(
          deviceId: c.deviceId.uuidString, publicKey: c.publicKeyB64,
          householdHash: householdHash, inviteCode: code))
      let (_, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse else { return -1 }
      return http.statusCode
    }
    let status = try await post(creds, code: inviteCode)
    switch status {
    case 200, 201:
      return
    case 403:
      throw AuthError.http(status)
    case 409, 410:
      creds = try rotateCredentials()
      let retry = try await post(creds, code: inviteCode)
      switch retry {
      case 200, 201:
        return
      default:
        throw AuthError.http(retry)
      }
    default:
      throw AuthError.http(status)
    }
  }

  /// POST `{baseURL}/v2/sync/:hash/invites` (device-signed): mint a
  /// single-use 24h server invite for a joining device. The caller must
  /// already be enrolled and bound to `householdHash` (else 401/403).
  public static func mintInviteCode(
    baseURL: URL, householdHash: String, session: URLSession = .shared
  ) async throws -> ServerInvite {
    let creds = try ensureCredentials()
    let url = baseURL.appendingPathComponent("v2/sync/\(householdHash)/invites")
    let body = Data()
    let ts = String(Int(Date().timeIntervalSince1970 * 1000))
    let pathAndQuery = SyncClient.signedPath(for: url)
    let canonical = canonicalString(
      method: "POST", pathAndQuery: pathAndQuery, ts: ts, body: body)
    let sig = Data(try creds.privateKey.signature(for: Data(canonical.utf8)))
      .base64EncodedString()
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue(creds.deviceId.uuidString, forHTTPHeaderField: "x-device-id")
    request.setValue(ts, forHTTPHeaderField: "x-device-ts")
    request.setValue(sig, forHTTPHeaderField: "x-device-sig")
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw AuthError.http(-1)
    }
    guard http.statusCode == 201 else { throw AuthError.http(http.statusCode) }
    let decoded = try JSONDecoder().decode(InviteResponse.self, from: data)
    return ServerInvite(code: decoded.data.code, expiresAt: decoded.data.expiresAt)
  }
}
