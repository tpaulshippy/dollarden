import DollarDen
import Foundation
import SwiftUI

#if canImport(CryptoKit)
  import CryptoKit
#endif

/// App entry. Works in light + dark mode via system color scheme (no custom
/// appearance code — all views use semantic colors).
///
/// Store scoping + lifecycle (this file owns both):
/// - Budget/outbox files live under `Documents/<accountID>/`, where
///   `accountID` is the signed-in username (`SessionManager.accountID`,
///   sanitized for the filesystem). The signed-out placeholder
///   `Documents/__signedOut/` is deliberately empty — it never exposes the
///   previous user's data.
/// - Signing out flips `session.isSignedIn`; this root observes that (and
///   `accountID`) and swaps in fresh stores for the new identity. The previous
///   account's files stay on disk untouched for its next sign-in. (Existing
///   installs that stored `budget-*.json`/`outbox.json` at the Documents top
///   level from the pre-release skeleton start fresh under their account
///   directory; no migration — nothing shipped.)
/// - The visible month follows `MonthKey.current`: when the scene returns to
///   active after a month rollover, the budget store is rebuilt for the new
///   key. The outbox is account-wide (not per-month) and survives the
///   rollover.
/// - The single shared `SyncEngine` is created here (its since/merkle cursor
///   persists per account via UserDefaults — see `SyncEngine`) and injected
///   down the hierarchy with `\.syncEngine`; `SettingsView` uses the injected
///   engine instead of minting one per tap.
@main
public struct DollarDenApp: App {
  @StateObject private var session: SessionManager
  @State private var monthKey: String
  @State private var outbox: OutboxStore
  @State private var store: BudgetStore
  @State private var engine: SyncEngine
  @Environment(\.scenePhase) private var scenePhase

  public init() {
    let session = SessionManager()
    _session = StateObject(wrappedValue: session)
    // Nonisolated statics: `SessionManager()` init is MainActor-bound, so
    // the initial directory/token come from storage reads, not the instance.
    let accountID = SessionManager.storedAccountID
    let directory = Self.directory(for: accountID)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let box = OutboxStore(directory: directory)
    let current = MonthKey.current
    let capturedToken = SessionManager.storedToken
    let client = SyncClient(
      baseURL: Config.shimBaseURL, tokenProvider: { capturedToken })
    _monthKey = State(initialValue: current)
    _outbox = State(initialValue: box)
    _store = State(
      initialValue: BudgetStore(monthKey: current, directory: directory, outbox: box))
    _engine = State(
      initialValue: SyncEngine(client: client, outbox: box, accountID: accountID))
  }

  /// Account-scoped container: one subdirectory per user so two accounts on
  /// one device never share budget snapshots or the outbox FIFO.
  /// `nil`/empty (signed out) maps to a deliberately empty placeholder.
  ///
  /// The leaf is `<sanitized-prefix>-<hash8>` where `hash8` is the first 8
  /// hex chars of SHA256(accountID) (CryptoKit; FNV-1a fallback where
  /// CryptoKit is unavailable). The hash — not the sanitized name — is the
  /// identity: pure sanitizing collides (`a/b` vs `a_b`) and leaves `.`/`..`
  /// unsafe, so the raw ID never touches the filesystem.
  public static func directory(for accountID: String?) -> URL {
    let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    guard let raw = accountID, !raw.isEmpty else {
      return base.appendingPathComponent("__signedOut", isDirectory: true)
    }
    let sanitized = sanitizeAccountID(raw)
    let stem = sanitized.isEmpty ? "acct" : String(sanitized.prefix(32))
    return base.appendingPathComponent("\(stem)-\(shortHash(raw))", isDirectory: true)
  }

  private static func sanitizeAccountID(_ raw: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.@"))
    return raw.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }.joined()
  }

  /// Stable 8-hex-char fingerprint of the raw account ID. CryptoKit SHA256
  /// where available; FNV-1a otherwise (still collision-safe for directory
  /// purposes — the point is only that distinct IDs map to distinct leaves).
  private static func shortHash(_ raw: String) -> String {
    let bytes = Array(raw.utf8)
    #if canImport(CryptoKit)
      let digest = SHA256.hash(data: Data(bytes))
      return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    #else
      var hash: UInt64 = 0xcbf2_9ce4_8422_2325
      for byte in bytes {
        hash ^= UInt64(byte)
        hash &*= 0x100_0000_01b3
      }
      return String(format: "%08x", UInt32(truncatingIfNeeded: hash))
    #endif
  }

  /// Swap in fresh stores for `accountID`/`monthKey` (sign-in/out, account
  /// switch, or month rollover). The previous account's files stay on disk.
  /// The token is captured by value: it only ever changes on sign-in/out,
  /// both of which route through here via the `isSignedIn`/`accountID`
  /// observers below.
  ///
  /// Ordering vs an in-flight sync: `SyncEngine.syncNow` snapshots the
  /// outbox, awaits the network, then calls `removeFirst` and persists the
  /// cursor. On a same-account rebuild (month rollover) the new `OutboxStore`
  /// memory-maps the same `outbox.json`, so swapping mid-flight would let
  /// the stale completion clobber the new file (last-writer-wins) and drop
  /// entries the new engine also pushes. The swap therefore waits for the
  /// old engine's quiescence (`isSyncing == false`) with a bounded ~2s poll
  /// on the main actor; on timeout the swap still proceeds so the UI never
  /// wedges (the stale completion then touches only the detached old
  /// instances, never the new ones).
  private func rebuild(accountID: String?, monthKey newMonth: String) {
    let oldEngine = engine
    guard oldEngine.isSyncing else {
      performRebuild(accountID: accountID, monthKey: newMonth)
      return
    }
    Task { @MainActor in
      let deadline = Date().addingTimeInterval(2)
      while oldEngine.isSyncing, Date() < deadline {
        try? await Task.sleep(for: .milliseconds(100))
      }
      performRebuild(accountID: accountID, monthKey: newMonth)
    }
  }

  private func performRebuild(accountID: String?, monthKey newMonth: String) {
    let directory = Self.directory(for: accountID)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let box = OutboxStore(directory: directory)
    let currentToken = session.token
    let client = SyncClient(
      baseURL: Config.shimBaseURL, tokenProvider: { currentToken })
    monthKey = newMonth
    outbox = box
    store = BudgetStore(monthKey: newMonth, directory: directory, outbox: box)
    engine = SyncEngine(client: client, outbox: box, accountID: accountID)
  }

  public var body: some Scene {
    WindowGroup {
      Group {
        if session.isSignedIn {
          MonthlyPlanView(store: store, outbox: outbox, session: session)
        } else {
          SignInView(session: session)
        }
      }
      .environment(\.syncEngine, engine)
      .onChange(of: scenePhase) { _, newPhase in
        // Month rollover: recompute the key when the scene becomes active
        // and rebuild the budget store if the month changed.
        guard newPhase == .active else { return }
        let current = MonthKey.current
        guard current != monthKey else { return }
        rebuild(accountID: session.accountID, monthKey: current)
      }
      .onChange(of: session.isSignedIn) { _, _ in
        // Sign-out tears down to the empty signed-out state; sign-in builds
        // the new account's stores. Previous account files stay on disk.
        rebuild(accountID: session.accountID, monthKey: MonthKey.current)
      }
      .onChange(of: session.accountID) { _, _ in
        // Same-user re-login keeps `isSignedIn` true; a changed account ID
        // still needs fresh stores (and a fresh sync cursor).
        rebuild(accountID: session.accountID, monthKey: MonthKey.current)
      }
    }
  }
}
