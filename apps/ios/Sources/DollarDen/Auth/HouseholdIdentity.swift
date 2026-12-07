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
/// Foundation + CryptoKit + Security only. The `@MainActor` class is the
/// SwiftUI handle (`ObservableObject`); all storage/crypto helpers are
/// `nonisolated static` so they are usable (and unit-testable) from any
/// thread without going through the actor.
@MainActor
public final class HouseholdIdentity: ObservableObject {
  /// UserDefaults key for the local household identifier.
  nonisolated public static let householdIDKey = "den.dollar.household.id"

  /// Keychain account prefix for the household secret. The full account is
  /// `household.<householdId>` in the `den.dollar.e2e` service.
  nonisolated public static let keyAccountPrefix = "household."

  /// Domain string mixed into the household hash (version tag).
  nonisolated static let hashDomain = "den-den-hh-v1"

  @Published public private(set) var householdId: String

  public init() {
    self.householdId = Self.storedHouseholdId ?? ""
  }

  /// Mint the identity on first launch (`householdId` + Keychain `syncCode`)
  /// and return it. Stable afterwards: repeated calls return the same id
  /// and never rotate the secret.
  @discardableResult
  public func ensureIdentity() throws -> String {
    let id = try Self.ensureIdentity()
    householdId = id
    return id
  }

  /// The household secret for the current identity. Throws `.notFound` when
  /// no identity has been ensured yet.
  public func syncCode() throws -> Data {
    guard !householdId.isEmpty else { throw E2EKeyManager.KeyError.notFound }
    return try Self.loadSyncCode(householdId: householdId)
  }

  /// Short key identifier for diagnostics/QR display. Empty when no identity
  /// exists yet (never throws from views).
  public var kid: String {
    guard let code = try? syncCode() else { return "" }
    return Self.kid(for: code)
  }

  /// Bucket/diagnostic fingerprint for the current identity. Empty when no
  /// identity exists yet (never throws from views).
  public var householdHash: String {
    guard let code = try? syncCode(), !householdId.isEmpty else { return "" }
    return Self.householdHash(syncCode: code, householdId: householdId)
  }

  /// Adopt a household from explicit parts: secret FIRST (Keychain), then
  /// metadata (UserDefaults). Returns the new householdId so the caller can
  /// detect a switch and wipe local stores.
  @discardableResult
  public func adopt(householdId newId: String, syncCode: Data) throws -> String {
    let id = try Self.adopt(householdId: newId, syncCode: syncCode)
    householdId = id
    return id
  }

  /// Parse + verify an invite and adopt it (secret FIRST, then metadata).
  /// Returns the new householdId so the caller can detect a switch and wipe
  /// local stores.
  @discardableResult
  public func acceptInvite(_ code: String) throws -> String {
    let id = try Self.acceptInvite(code)
    householdId = id
    return id
  }

  // MARK: - Nonisolated storage + crypto (no actor hop needed)

  /// Best-known householdId without minting. Nil when never set.
  nonisolated public static var storedHouseholdId: String? {
    let value = UserDefaults.standard.string(forKey: householdIDKey)
    return (value?.isEmpty == false) ? value : nil
  }

  /// Keychain account for a household's secret in the `den.dollar.e2e`
  /// service (same shape as `E2EKeyManager` file keys).
  nonisolated public static func accountName(for householdId: String) -> String {
    keyAccountPrefix + householdId
  }

  /// Static mint-or-load. Secret FIRST, then metadata, so a crash can only
  /// orphan a secret — never metadata pointing at a missing secret.
  @discardableResult
  nonisolated public static func ensureIdentity() throws -> String {
    if let stored = storedHouseholdId {
      // UserDefaults can outlive the Keychain (e.g. reinstall wipes the
      // Keychain but a backup restores defaults): re-mint the secret.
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
  nonisolated public static func loadSyncCode(householdId: String) throws -> Data {
    try E2EKeyManager.loadFileKey(fileID: accountName(for: householdId)).withUnsafeBytes {
      Data($0)
    }
  }

  /// Mint-and-store the 32-byte secret when absent; return the existing one
  /// otherwise. Idempotent (delete-then-add — never `.duplicate`).
  @discardableResult
  nonisolated public static func ensureSyncCode(householdId: String) throws -> Data {
    if let existing = try? loadSyncCode(householdId: householdId) {
      return existing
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
  nonisolated public static func kid(for syncCode: Data) -> String {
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
  nonisolated public static func householdHash(syncCode: Data, householdId: String) -> String {
    var input = Data(hashDomain.utf8)
    input.append(syncCode)
    input.append(contentsOf: householdId.utf8)
    return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
  }

  /// Adopt explicit parts: secret FIRST (Keychain), then metadata
  /// (UserDefaults). Returns the new householdId for switch detection.
  @discardableResult
  nonisolated public static func adopt(householdId newId: String, syncCode: Data) throws -> String {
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
  nonisolated public static func acceptInvite(_ code: String) throws -> String {
    let parsed = try E2EKeyManager.parseCompact(code)
    // Secret FIRST (household secret + file key) …
    try E2EKeyManager.storeRawKey(parsed.syncCode, fileID: accountName(for: parsed.householdId))
    try E2EKeyManager.storeRawKey(parsed.syncCode, fileID: parsed.householdId)
    // … then metadata.
    UserDefaults.standard.set(parsed.householdId, forKey: householdIDKey)
    return parsed.householdId
  }
}
