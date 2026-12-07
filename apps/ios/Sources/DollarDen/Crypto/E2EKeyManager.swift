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
/// - New devices join via a kc3 compact invite (`kc3.` + base64url payload
///   carrying the household secret + household id, no expiry) rendered as a
///   QR; the shim relays only ciphertext and cannot read it.
/// - Rotation keeps depth-1 versioning: `rotateFileKey(fileID:)` retains the
///   superseded key under a *distinct Keychain service*
///   (`"den.dollar.e2e.prev"`, `account == fileID`) and `open` tries the
///   current key first, then the retained previous key. The `.prev`/`.rotating`
///   suffixes never live in the main service, so no username can collide with
///   them. Only one previous generation is kept — ciphertext sealed two
///   rotations ago is intentionally unrecoverable, so readers must re-seal
///   (or re-pull from the server relay) within one rotation window.
public enum E2EKeyManager {
  public enum KeyError: Error, Equatable {
    case generationFailed
    case notFound
    case duplicate
    case keychain(OSStatus)
    /// Compact invite payload is malformed or fails verification (bad prefix,
    /// bad base64url alphabet, wrong version, bad framing, non-UTF8
    /// hid/hint, or a hid that is not a UUID). Fail closed: the caller must
    /// not store anything. kc3 invites carry no expiry and no integrity
    /// tags — framing strictness is the check. (`kid`/`householdHash` are
    /// derived separately by the caller via `HouseholdIdentity`, never
    /// carried in the payload.)
    case invalidInvite
  }

  private static let service = "den.dollar.e2e"

  /// Distinct service for rotation-versioned entries. Versioned accounts
  /// (`account == fileID` for the previous key, `fileID + ".staging"` for the
  /// in-flight rotation copy) live here — never in `service` — so a fileID
  /// that happens to end in `.prev`/`.rotating` can never collide with them.
  private static let versionService = "den.dollar.e2e.prev"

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
      // opens with the retained previous key (distinct `versionService`, so
      // the lookup can never hit another file's live key). When no previous
      // key exists, surface the original open failure (not a misleading
      // versioned-lookup miss).
      do {
        let prevKey = try loadVersionedKey(fileID: fileID)
        return try ChaChaPoly.open(box, using: prevKey)
      } catch let prevLoad as KeyError where prevLoad == .notFound {
        throw openError
      }
    }
  }

  // MARK: - Invite-code enrollment (kc3 compact, keep-cooking style)

  /// keep-cooking-style kc3 compact invite: no JSON, no legacy path.
  ///
  /// Payload bytes: `[0x03 version, hidLen u8 1–255, hid UTF-8, 32 raw sync
  /// bytes, hintLen u8, hint UTF-8]`. `hintLen` 0 means absent — the host
  /// exports with a `nil` hint for the built-in server. Text form is
  /// `kc3.` + base64url-no-pad(payload): case-sensitive prefix, version
  /// `0x03`, alphabet base64url with no `+/=`.
  public static let compactPrefix = "kc3."
  static let compactVersion: UInt8 = 0x03

  /// Build a kc3 compact invite string. Pure: no Keychain I/O — the caller
  /// passes the already-held `syncCode` (32 bytes) and `householdId`.
  /// Returns `""` when the inputs cannot frame (empty/oversize hid, wrong
  /// sync length, oversize hint); the caller surfaces a generate error.
  public static func exportCompact(
    householdId: String, syncCode: Data, hint: String? = nil
  ) -> String {
    let hid = Array(householdId.utf8)
    guard !hid.isEmpty, hid.count <= 255, syncCode.count == 32 else { return "" }
    let hintBytes: [UInt8]
    if let hint, !hint.isEmpty {
      hintBytes = Array(hint.utf8)
      guard hintBytes.count <= 255 else { return "" }
    } else {
      hintBytes = []
    }
    var payload = Data()
    payload.append(compactVersion)
    payload.append(UInt8(hid.count))
    payload.append(contentsOf: hid)
    payload.append(syncCode)
    payload.append(UInt8(hintBytes.count))
    payload.append(contentsOf: hintBytes)
    return compactPrefix + base64URLUnpadded(payload)
  }

  /// Parse + strictly verify a kc3 compact invite. Pure: no Keychain I/O.
  ///
  /// Strictness: strip ONLY outer ASCII whitespace (`space \t \n \r \f \v`);
  /// interior whitespace/grouping fails (not in the base64url alphabet).
  /// Exact framing: no trailing bytes, empty hid rejects, non-UUID hid
  /// rejects, `hintLen` must match the remaining bytes. `kid` and
  /// `householdHash` are NOT parsed or recomputed here — the caller derives
  /// them from the returned parts via `HouseholdIdentity`.
  public static func parseCompact(_ code: String) throws -> (
    householdId: String, syncCode: Data, hint: String?
  ) {
    let trimmed = code.trimmingCharacters(in: Self.asciiWhitespace)
    guard !trimmed.isEmpty else { throw KeyError.invalidInvite }
    guard trimmed.hasPrefix(compactPrefix) else { throw KeyError.invalidInvite }
    let b64 = String(trimmed.dropFirst(compactPrefix.count))
    guard !b64.isEmpty, isBase64URLAlphabet(b64) else { throw KeyError.invalidInvite }
    guard let payload = decodeBase64URLUnpadded(b64) else {
      throw KeyError.invalidInvite
    }
    let bytes = [UInt8](payload)
    guard bytes.count >= 1 + 1 + 1 + 32 + 1, bytes[0] == compactVersion else {
      throw KeyError.invalidInvite
    }
    let hidLen = Int(bytes[1])
    guard hidLen >= 1, bytes.count >= 2 + hidLen + 32 + 1 else {
      throw KeyError.invalidInvite
    }
    let hidData = Data(bytes[2..<(2 + hidLen)])
    guard let householdId = String(data: hidData, encoding: .utf8),
      !householdId.isEmpty, UUID(uuidString: householdId) != nil
    else {
      throw KeyError.invalidInvite
    }
    let syncStart = 2 + hidLen
    let syncCode = Data(bytes[syncStart..<(syncStart + 32)])
    let hintLenOffset = syncStart + 32
    let hintLen = Int(bytes[hintLenOffset])
    guard bytes.count == hintLenOffset + 1 + hintLen else {
      throw KeyError.invalidInvite
    }
    let hint: String?
    if hintLen == 0 {
      hint = nil
    } else {
      let hintData = Data(bytes[(hintLenOffset + 1)...])
      guard let decoded = String(data: hintData, encoding: .utf8) else {
        throw KeyError.invalidInvite
      }
      hint = decoded
    }
    return (householdId, syncCode, hint)
  }

  /// ASCII whitespace ONLY for outer invite trimming (`space \t \n \r \f
  /// \v`). Anything else (e.g. non-breaking spaces) is interior content and
  /// must fail, so `.whitespacesAndNewlines` is deliberately not used.
  private static let asciiWhitespace = CharacterSet(charactersIn: " \t\n\r\u{0B}\u{0C}")

  private static func isBase64URLAlphabet(_ s: String) -> Bool {
    s.unicodeScalars.allSatisfy { scalar in
      switch scalar.value {
      case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x5F: return true  // A-Z a-z 0-9 - _
      default: return false
      }
    }
  }

  static func base64URLUnpadded(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  private static func decodeBase64URLUnpadded(_ s: String) -> Data? {
    // Length % 4 == 1 can never be valid base64.
    guard s.count % 4 != 1 else { return nil }
    var b64 = s
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let padding = (4 - b64.count % 4) % 4
    b64 += String(repeating: "=", count: padding)
    // No `.ignoreUnknownCharacters`: interior whitespace must fail (only
    // outer ASCII whitespace was stripped).
    return Data(base64Encoded: b64, options: [])
  }
  /// Idempotent store for join: update in place when the entry exists, add
  /// only when absent — a failed write never leaves the account keyless
  /// (no delete-then-add window). Unlike `store(key:fileID:)` (generate path,
  /// duplicate-throws to prevent accidental overwrite), join explicitly
  /// intends to replace. Used for both file keys and the household
  /// `syncCode` (stored under `household.<householdId>` in the same service).
  public static func storeRawKey(_ raw: Data, fileID: String) throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: fileID,
    ]
    let updateStatus = SecItemUpdate(
      query as CFDictionary, [kSecValueData as String: raw] as CFDictionary)
    switch updateStatus {
    case errSecSuccess:
      return
    case errSecItemNotFound:
      try storeRaw(raw, fileID: fileID)
    default:
      throw mapStatus(updateStatus)
    }
  }

  /// Idempotent import of a file key for join: updates in place when the
  /// entry exists (via `storeRawKey`), adds only when absent — a failed
  /// write never leaves the account keyless. Overwriting is explicit here.
  public static func importFileKey(_ key: SymmetricKey, fileID: String) throws {
    let raw = key.withUnsafeBytes { Data($0) }
    try storeRawKey(raw, fileID: fileID)
  }

  // MARK: - Private

  /// Store a key under `fileID`. Lets `SecItemAdd` fail on duplicates so
  /// overwriting an existing key is always explicit (see `rotateFileKey`).
  static func store(key: SymmetricKey, fileID: String) throws {
    let raw = key.withUnsafeBytes { Data($0) }
    try storeRaw(raw, fileID: fileID)
  }

  /// Previous-generation key for `fileID`, kept under the distinct
  /// `versionService` (depth-1 rotation retention). Throws `.notFound` when
  /// no rotation has been retained.
  static func loadVersionedKey(fileID: String) throws -> SymmetricKey {
    guard let data = loadRawIfPresent(fileID: fileID, serviceName: versionService) else {
      throw KeyError.notFound
    }
    return SymmetricKey(data: data)
  }

  /// Raw-data store used for current, staged, and versioned entries alike.
  /// `serviceName` selects the namespace; callers keep user fileIDs in
  /// `service` and rotation state in `versionService`.
  private static func storeRaw(_ raw: Data, fileID: String, serviceName: String = service) throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: serviceName,
      kSecAttrAccount as String: fileID,
      kSecValueData as String: raw,
      // Symmetric key material is stored as a Keychain generic password.
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let status = SecItemAdd(query as CFDictionary, nil)
    guard status == errSecSuccess else { throw mapStatus(status) }
  }

  /// Raw-data load returning `nil` instead of throwing when the entry is absent.
  private static func loadRawIfPresent(fileID: String, serviceName: String = service) -> Data? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: serviceName,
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
  /// Depth-1 versioning: the superseded key is retained under the distinct
  /// `versionService` (`account == fileID`) so ciphertext sealed before the
  /// rotation still opens (see `open`). A second rotation discards the older
  /// generation.
  ///
  /// Atomicity: the new key is staged under a temporary versioned-service
  /// account and proven writable *before* the current entry is touched, so a
  /// failed `SecItemAdd` can never leave `fileID` keyless.
  @discardableResult
  public static func rotateFileKey(fileID: String) throws -> SymmetricKey {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw KeyError.generationFailed
    }
    let key = SymmetricKey(data: bytes)
    let newRaw = Data(bytes)
    // Staging + retained keys live in `versionService`, where no user fileID
    // ever appears — suffixed accounts here cannot collide with real fileIDs.
    let stagingID = fileID + ".staging"

    // 1. Stage the new key under a temporary account. If the Keychain refuses
    //    the write, `fileID` (and the retained previous key) are untouched.
    deleteVersionedAccount(stagingID)
    do {
      try storeRaw(newRaw, fileID: stagingID, serviceName: versionService)
    } catch {
      deleteVersionedAccount(stagingID)
      throw error
    }

    // 2. Move the current key to the versioned service (depth-1: the older
    //    retained key, if any, is discarded here). Failure still leaves the
    //    live key in place.
    var stashedPrev = false
    if let oldRaw = loadRawIfPresent(fileID: fileID) {
      deleteVersionedAccount(fileID)
      let prevQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: versionService,
        kSecAttrAccount as String: fileID,
        kSecValueData as String: oldRaw,
        kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
      ]
      let prevStatus = SecItemAdd(prevQuery as CFDictionary, nil)
      guard prevStatus == errSecSuccess else {
        deleteVersionedAccount(stagingID)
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
        // Roll back the retained-key move (only if this rotation created it)
        // so a failed rotation changes nothing.
        if stashedPrev { deleteVersionedAccount(fileID) }
        deleteVersionedAccount(stagingID)
        throw error
      }
    default:
      deleteVersionedAccount(stagingID)
      throw mapStatus(updateStatus)
    }

    // 4. Rotation committed — drop the staging copy.
    deleteVersionedAccount(stagingID)
    return key
  }

  /// Delete a single account from the versioned service.
  private static func deleteVersionedAccount(_ account: String) {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: versionService,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(query as CFDictionary)
  }

  /// Delete the file key for `fileID`, including the retained previous
  /// generation and any leftover staging entry. Also removes legacy
  /// suffixed accounts from the main service (pre-namespace-split rotations).
  /// Used for test cleanup.
  static func deleteFileKey(fileID: String) {
    let mainQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: fileID,
    ]
    SecItemDelete(mainQuery as CFDictionary)
    // Legacy hygiene: suffixed accounts from before the namespace split.
    for legacy in [fileID + ".prev", fileID + ".rotating"] {
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: legacy,
      ]
      SecItemDelete(query as CFDictionary)
    }
    deleteVersionedAccount(fileID)
    deleteVersionedAccount(fileID + ".staging")
  }
}
