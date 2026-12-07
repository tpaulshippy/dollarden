import CryptoKit
import Foundation
import Security

/// keep-cooking-style local identity: no username/password.
///
/// - `householdId` is a UUID string persisted in UserDefaults
///   (`den.dollar.household.id`). `ensureIdentity()` mints it on first
///   launch; afterwards it is stable across calls and launches.
/// - The household secret `syncCode` is 32 CSPRNG bytes held in the Keychain
///   as a generic password (`service "den.dollar.e2e"`,
///   `account "household.<householdId>"`) — the same storage shape
///   `E2EKeyManager` uses for file keys, so it inherits
///   `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` semantics. It is never
///   written to UserDefaults or disk.
/// - `kid` (first 12 chars of base64url(SHA256(syncCode))) is the short key
///   identifier for diagnostics; `householdHash`
///   (hex(SHA256("den-den-hh-v1" || syncCode || householdId))) is the
///   bucket/diagnostic fingerprint binding the secret to the household.
///   Both are recomputed, never carried — kc3 invites carry only the
///   household id + secret (+ optional endpoint hint).
/// - Join ordering (mirrors keep-cooking `acceptInvite`): the secret is
///   written to the Keychain FIRST, and only then is the `householdId`
///   metadata persisted. A crash in between leaves an orphan secret — never
///   metadata pointing at a missing secret. Every join entry point returns
///   the new householdId so the caller can detect a switch and wipe
///   account-scoped local stores.
///
/// Foundation + CryptoKit + Security only. Static-only (enum): no instances
/// exist — all storage/crypto helpers are static and unit-testable from any
/// thread.
public enum HouseholdIdentity {
  /// UserDefaults key for the local household identifier.
  public static let householdIDKey = "den.dollar.household.id"

  /// Keychain account prefix for the household secret. The full account is
  /// `household.<householdId>` in the `den.dollar.e2e` service.
  public static let keyAccountPrefix = "household."

  /// Domain string mixed into the household hash (version tag).
  static let hashDomain = "den-den-hh-v1"

  /// Best-known householdId without minting. Nil when never set.
  public static var storedHouseholdId: String? {
    let value = UserDefaults.standard.string(forKey: householdIDKey)
    return (value?.isEmpty == false) ? value : nil
  }

  /// Keychain account for a household's secret in the `den.dollar.e2e`
  /// service (same shape as `E2EKeyManager` file keys).
  public static func accountName(for householdId: String) -> String {
    keyAccountPrefix + householdId
  }

  /// Static mint-or-load. Secret FIRST, then metadata, so a crash can only
  /// orphan a secret — never metadata pointing at a missing secret.
  @discardableResult
  public static func ensureIdentity() throws -> String {
    if let stored = storedHouseholdId {
      // UserDefaults can outlive the Keychain (e.g. reinstall wipes the
      // Keychain but a backup restores defaults): re-mint the secret.
      // Only `.notFound` mints — any other Keychain error (locked Keychain,
      // I/O) propagates instead of silently rotating the secret.
      _ = try ensureSyncCode(householdId: stored)
      return stored
    }
    let newId = UUID().uuidString
    // Secret FIRST …
    _ = try ensureSyncCode(householdId: newId)
    // … then metadata.
    UserDefaults.standard.set(newId, forKey: householdIDKey)
    return newId
  }

  /// Load the 32-byte secret for a household. Throws `.notFound` when absent.
  public static func loadSyncCode(householdId: String) throws -> Data {
    try E2EKeyManager.loadFileKey(fileID: accountName(for: householdId)).withUnsafeBytes {
      Data($0)
    }
  }

  /// Mint-and-store the 32-byte secret when absent; return the existing one
  /// otherwise. Idempotent (update-in-place — never `.duplicate`). Only
  /// `.notFound` triggers a mint; every other Keychain error propagates so a
  /// locked Keychain never silently rotates the secret.
  @discardableResult
  public static func ensureSyncCode(householdId: String) throws -> Data {
    do {
      return try loadSyncCode(householdId: householdId)
    } catch E2EKeyManager.KeyError.notFound {
      // Absent — mint below.
    }
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw E2EKeyManager.KeyError.generationFailed
    }
    let raw = Data(bytes)
    try E2EKeyManager.storeRawKey(raw, fileID: accountName(for: householdId))
    return raw
  }

  /// First 12 chars of base64url(SHA256(syncCode)) — no padding.
  public static func kid(for syncCode: Data) -> String {
    let digest = SHA256.hash(data: syncCode)
    let base64 =
      Data(digest)
      .base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
    return String(base64.prefix(12))
  }

  /// hex(SHA256("den-den-hh-v1" || syncCode || householdId)).
  public static func householdHash(syncCode: Data, householdId: String) -> String {
    var input = Data(hashDomain.utf8)
    input.append(syncCode)
    input.append(contentsOf: householdId.utf8)
    return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
  }

  /// Adopt explicit parts: secret FIRST (Keychain), then metadata
  /// (UserDefaults). Returns the new householdId for switch detection.
  @discardableResult
  public static func adopt(householdId newId: String, syncCode: Data) throws -> String {
    guard UUID(uuidString: newId) != nil else { throw E2EKeyManager.KeyError.invalidInvite }
    guard syncCode.count == 32 else { throw E2EKeyManager.KeyError.invalidInvite }
    // Secret FIRST …
    try E2EKeyManager.storeRawKey(syncCode, fileID: accountName(for: newId))
    // … then metadata.
    UserDefaults.standard.set(newId, forKey: householdIDKey)
    return newId
  }

  /// Parse + verify a kc3 compact invite (`E2EKeyManager.parseCompact`,
  /// strict) and adopt it with secret-first ordering. The secret is stored
  /// under both the household account and the household file key, so
  /// `seal`/`open` work immediately after join. Returns the new householdId
  /// so the caller can detect a switch and wipe local stores.
  @discardableResult
  public static func acceptInvite(_ code: String) throws -> String {
    let parsed = try E2EKeyManager.parseCompact(code)
    // Secret FIRST (household secret + file key) …
    try E2EKeyManager.storeRawKey(parsed.syncCode, fileID: accountName(for: parsed.householdId))
    try E2EKeyManager.storeRawKey(parsed.syncCode, fileID: parsed.householdId)
    // … then metadata.
    UserDefaults.standard.set(parsed.householdId, forKey: householdIDKey)
    return parsed.householdId
  }
}
