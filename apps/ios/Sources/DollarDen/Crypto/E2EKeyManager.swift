import CryptoKit
import Foundation
import Security

/// Client-side E2E key management (keep-cooking pattern, plan.md §7).
///
/// - The file/data key is a 256-bit ChaChaPoly key generated on-device with
///   a cryptographically secure RNG and stored as a Keychain generic
///   password (`service "den.dollar.e2e"`, `account == fileID`,
///   `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`). It is NOT in the
///   Secure Enclave: the Enclave cannot hold extractable symmetric keys,
///   so the raw key material lives in the Keychain.
/// - The server only ever sees ciphertext + wrapped keys.
/// - New devices join via a short-lived invite code / QR carrying the wrapped
///   key; the shim relays the ciphertext without being able to read it.
/// - Rotation keeps depth-1 versioning: `rotateFileKey(fileID:)` retains the
///   superseded key under `fileID + ".prev"` and `open` tries the current key
///   first, then `.prev`. Only one previous generation is kept — ciphertext
///   sealed two rotations ago is intentionally unrecoverable, so readers must
///   re-seal (or re-pull from the server relay) within one rotation window.
public enum E2EKeyManager {
  public enum KeyError: Error, Equatable {
    case generationFailed
    case notFound
    case duplicate
    case keychain(OSStatus)
  }

  private static let service = "den.dollar.e2e"

  /// Map a raw Keychain status to the matching `KeyError`.
  /// Pure function — unit-tested without touching the Keychain.
  static func mapStatus(_ status: OSStatus) -> KeyError {
    switch status {
    case errSecItemNotFound:
      return .notFound
    case errSecDuplicateItem:
      return .duplicate
    default:
      return .keychain(status)
    }
  }

  /// Generate a fresh 256-bit file key and store it in the Keychain as a
  /// generic password. Throws `.duplicate` if a key already exists for
  /// `fileID` — use `rotateFileKey(fileID:)` to replace one on purpose, so an
  /// accidental double-generate can never silently destroy the old key.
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
      throw mapStatus(status)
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
    let box = try ChaChaPoly.SealedBox(combined: sealed)
    let currentKey = try loadFileKey(fileID: fileID)
    do {
      return try ChaChaPoly.open(box, using: currentKey)
    } catch let openError {
      // Depth-1 fallback: ciphertext sealed before the latest rotation still
      // opens with the retained `.prev` key. When no previous key exists,
      // surface the original open failure (not a misleading `.prev` lookup).
      do {
        let prevKey = try loadFileKey(fileID: previousKeyID(for: fileID))
        return try ChaChaPoly.open(box, using: prevKey)
      } catch let prevLoad as KeyError where prevLoad == .notFound {
        throw openError
      }
    }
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

  /// Store a key under `fileID`. Lets `SecItemAdd` fail on duplicates so
  /// overwriting an existing key is always explicit (see `rotateFileKey`).
  static func store(key: SymmetricKey, fileID: String) throws {
    let raw = key.withUnsafeBytes { Data($0) }
    try storeRaw(raw, fileID: fileID)
  }

  /// Previous-generation account for `fileID` (depth-1 rotation retention).
  static func previousKeyID(for fileID: String) -> String { fileID + ".prev" }

  /// Raw-data store used for both current and versioned (`.prev`) entries.
  private static func storeRaw(_ raw: Data, fileID: String) throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: fileID,
      kSecValueData as String: raw,
      // Symmetric key material is stored as a Keychain generic password.
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let status = SecItemAdd(query as CFDictionary, nil)
    guard status == errSecSuccess else { throw mapStatus(status) }
  }

  /// Raw-data load returning `nil` instead of throwing when the entry is absent.
  private static func loadRawIfPresent(fileID: String) -> Data? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: fileID,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else {
      return nil
    }
    return item as? Data
  }

  /// Replace the file key for `fileID` with a freshly generated one.
  /// This is the only path that overwrites an existing entry.
  ///
  /// Depth-1 versioning: the superseded key is retained under
  /// `fileID + ".prev"` so ciphertext sealed before the rotation still opens
  /// (see `open`). A second rotation discards the older generation.
  ///
  /// Atomicity: the new key is staged under a temporary account and proven
  /// writable *before* the current entry is touched, so a failed `SecItemAdd`
  /// can never leave `fileID` keyless.
  @discardableResult
  public static func rotateFileKey(fileID: String) throws -> SymmetricKey {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw KeyError.generationFailed
    }
    let key = SymmetricKey(data: bytes)
    let newRaw = Data(bytes)
    let stagingID = fileID + ".rotating"
    let prevID = previousKeyID(for: fileID)

    // 1. Stage the new key under a temporary account. If the Keychain refuses
    //    the write, `fileID` (and `.prev`) are untouched.
    deleteFileKey(fileID: stagingID)
    do {
      try storeRaw(newRaw, fileID: stagingID)
    } catch {
      deleteFileKey(fileID: stagingID)
      throw error
    }

    // 2. Move the current key to `.prev` (depth-1: the older `.prev`, if any,
    //    is discarded here). Failure still leaves the live key in place.
    var stashedPrev = false
    if let oldRaw = loadRawIfPresent(fileID: fileID) {
      deleteFileKey(fileID: prevID)
      let prevQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: prevID,
        kSecValueData as String: oldRaw,
        kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
      ]
      let prevStatus = SecItemAdd(prevQuery as CFDictionary, nil)
      guard prevStatus == errSecSuccess else {
        deleteFileKey(fileID: stagingID)
        throw mapStatus(prevStatus)
      }
      stashedPrev = true
    }

    // 3. Point `fileID` at the new key with an in-place update, so a failure
    //    here cannot delete the live entry. Fall back to add when no entry
    //    exists yet (rotate-before-generate).
    let currentQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: fileID,
    ]
    let updateStatus = SecItemUpdate(
      currentQuery as CFDictionary, [kSecValueData as String: newRaw] as CFDictionary)
    switch updateStatus {
    case errSecSuccess:
      break
    case errSecItemNotFound:
      do {
        try storeRaw(newRaw, fileID: fileID)
      } catch {
        // Roll back the `.prev` move (only if this rotation created it) so a
        // failed rotation changes nothing.
        if stashedPrev { deleteFileKey(fileID: prevID) }
        deleteFileKey(fileID: stagingID)
        throw error
      }
    default:
      deleteFileKey(fileID: stagingID)
      throw mapStatus(updateStatus)
    }

    // 4. Rotation committed — drop the staging copy.
    deleteFileKey(fileID: stagingID)
    return key
  }

  /// Delete the file key for `fileID`, including the retained `.prev`
  /// generation and any leftover staging entry. Used for test cleanup.
  static func deleteFileKey(fileID: String) {
    for account in [fileID, previousKeyID(for: fileID), fileID + ".rotating"] {
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
      ]
      SecItemDelete(query as CFDictionary)
    }
  }
}
