import CryptoKit
import Foundation

/// Account-scoped on-disk container shared by the app target and views.
///
/// Leaf is `<sanitized-prefix>-<hash8>` where `hash8` is the first 8 hex
/// chars of SHA256(accountID). The hash — not the sanitized name — is the
/// identity: pure sanitizing collides (`a/b` vs `a_b`) and leaves `.`/`..`
/// unsafe, so the raw ID never touches the filesystem.
public enum HouseholdPaths {
  /// Account-scoped container: one subdirectory per household so two
  /// households on one device never share budget snapshots, the outbox FIFO,
  /// or deferred month queues. `nil`/empty maps to `__signedOut`.
  public static func directory(for accountID: String?) -> URL {
    let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    guard let raw = accountID, !raw.isEmpty else {
      return base.appendingPathComponent("__signedOut", isDirectory: true)
    }
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.@"))
    let sanitized = raw.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }.joined()
    let stem = sanitized.isEmpty ? "acct" : String(sanitized.prefix(32))
    let digest = SHA256.hash(data: Data(raw.utf8))
    let hash8 = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    return base.appendingPathComponent("\(stem)-\(hash8)", isDirectory: true)
  }
}
