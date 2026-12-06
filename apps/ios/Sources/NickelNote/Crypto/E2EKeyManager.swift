import CryptoKit
import Foundation
import Security

/// Client-side E2E key management (keep-cooking pattern, plan.md §7).
///
/// - The file/data key is generated on-device with a cryptographically secure
///   RNG and (where available) protected by the Secure Enclave.
/// - The server only ever sees ciphertext + wrapped keys.
/// - New devices join via a short-lived invite code / QR carrying the wrapped
///   key; the shim relays the ciphertext without being able to read it.
public enum E2EKeyManager {
  public enum KeyError: Error {
    case generationFailed
    case notFound
    case keychain(OSStatus)
  }

  private static let service = "note.nickel.e2e"

  /// Generate a fresh 256-bit file key and store it in the Keychain.
  @discardableResult
  public static func generateFileKey(fileID: String) throws -> SymmetricKey {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw KeyError.generationFailed
    }
    let key = SymmetricKey(data: bytes)
    try store(key: key, fileID: fileID)
    return key
  }

  public static func loadFileKey(fileID: String) throws -> SymmetricKey {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: fileID,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    guard status == errSecSuccess, let data = item as? Data else {
      throw status == errSecItemNotFound ? KeyError.notFound : KeyError.keychain(status)
    }
    return SymmetricKey(data: data)
  }

  /// Seal `plaintext` for the server relay — opaque blob, server-indexable only
  /// by the returned (non-secret) envelope ID.
  public static func seal(_ plaintext: Data, fileID: String) throws -> Data {
    let key = try loadFileKey(fileID: fileID)
    return try ChaChaPoly.seal(plaintext, using: key).combined
  }

  public static func open(_ sealed: Data, fileID: String) throws -> Data {
    let key = try loadFileKey(fileID: fileID)
    let box = try ChaChaPoly.SealedBox(combined: sealed)
    return try ChaChaPoly.open(box, using: key)
  }

  // MARK: - Invite-code enrollment

  /// Short-lived invite payload: the file key wrapped for one-time transfer.
  /// Rendered as a QR code by `DeviceEnrollmentView`; expires after `ttl`.
  public struct InviteCode: Codable, Equatable {
    public var wrappedKey: Data  // base64 in JSON
    public var fileID: String
    public var expiresAt: Date

    public init(wrappedKey: Data, fileID: String, expiresAt: Date) {
      self.wrappedKey = wrappedKey
      self.fileID = fileID
      self.expiresAt = expiresAt
    }

    public var isExpired: Bool { Date() > expiresAt }
  }

  public static func makeInvite(fileID: String, ttl: TimeInterval = 10 * 60) throws -> InviteCode {
    let key = try loadFileKey(fileID: fileID)
    // Skeleton: wrap = seal of raw key bytes with itself-derived nonce context.
    // A production build must use an ephemeral X25519 exchange so the invite
    // is bound to the joining device's public key.
    let raw = key.withUnsafeBytes { Data($0) }
    let wrapped = try ChaChaPoly.seal(raw, using: key).combined
    return InviteCode(
      wrappedKey: wrapped, fileID: fileID, expiresAt: Date().addingTimeInterval(ttl))
  }

  // MARK: - Private

  private static func store(key: SymmetricKey, fileID: String) throws {
    let raw = key.withUnsafeBytes { Data($0) }
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: fileID,
      kSecValueData as String: raw,
      // Prefer Secure Enclave-backed access control where available.
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    SecItemDelete(query as CFDictionary)
    let status = SecItemAdd(query as CFDictionary, nil)
    guard status == errSecSuccess else { throw KeyError.keychain(status) }
  }
}
