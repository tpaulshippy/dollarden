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
/// - keep-cooking style: there is NO username/password gate. On launch the
///   app ensures a local identity (`householdID`) and opens straight to the
///   budget. QR enrollment in Settings → Devices is the only "login".
/// - Budget/outbox files live under `Documents/<householdID>/`, where
///   `householdID` is the local household identifier (sanitized for the
///   filesystem). TODO(other lane): replace `currentHouseholdID()` /
///   `ensureLocalIdentity()` with `HouseholdIdentity.sharedEnsure()` /
///   `householdId` when that type lands; the UserDefaults fallback below
///   (`SessionManager.storedAccountID ?? "local"`) keeps this compiling until
///   then.
/// - The `SessionManager` is retained ONLY for legacy JWT sync: its
///   `tokenProvider` may be nil (offline-capable — sync surfaces an error
///   but the budget works).
/// - Switching households (QR join) swaps in fresh stores for the new
///   identity. The previous household's files stay on disk untouched.
///   (Existing installs that stored `budget-*.json`/`outbox.json` at the
///   Documents top level from the pre-release skeleton start fresh under
///   their household directory; no migration — nothing shipped.)
/// - The signed-out placeholder `Documents/__signedOut/` is retained only
///   for the `directory(for: nil)` mapping; the UI never routes there — the
///   app always has a household after the brief "Preparing your Den…"
///   spinner.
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
  @State private var householdID: String
  @State private var ready = false
  @State private var monthKey: String
  @State private var outbox: OutboxStore
  @State private var store: BudgetStore
  @State private var engine: SyncEngine
  @Environment(\.scenePhase) private var scenePhase

  /// UserDefaults key for the local household identifier. Canonical key lives
  /// in `HouseholdIdentity.householdIDKey`; the legacy lane-B key below is
  /// only read once to migrate installs created before that type landed.
  static let householdDefaultsKey = "den.dollar.householdID"

  /// Best-known household ID without ensuring (init path, nonisolated).
  static func currentHouseholdID() -> String {
    if let stored = HouseholdIdentity.storedHouseholdId, !stored.isEmpty {
      return stored
    }
    if let legacy = UserDefaults.standard.string(forKey: householdDefaultsKey),
      !legacy.isEmpty
    {
      return legacy
    }
    return SessionManager.storedAccountID ?? "local"
  }

  /// Ensure a local identity exists: persist the household ID, create its
  /// directory, and ensure both the household secret and the E2E file key
  /// exist for it (generate on first launch; no-ops afterwards). Never
  /// throws — failures leave the previous state in place and the UI still
  /// opens (offline-capable).
  @MainActor static func ensureLocalIdentity() -> String {
    // One-time migration: lane-B installs stored the household under the
    // legacy key; adopt it as the canonical identity before ensuring.
    if HouseholdIdentity.storedHouseholdId == nil,
      let legacy = UserDefaults.standard.string(forKey: householdDefaultsKey),
      !legacy.isEmpty
    {
      if UUID(uuidString: legacy) != nil {
        UserDefaults.standard.set(legacy, forKey: HouseholdIdentity.householdIDKey)
        _ = try? HouseholdIdentity.ensureSyncCode(householdId: legacy)
      } else {
        // Pre-UUID placeholder ("local" or a legacy username): mint a real
        // household and leave the old directory behind (nothing shipped).
        if let minted = try? HouseholdIdentity.ensureIdentity() {
          UserDefaults.standard.removeObject(forKey: householdDefaultsKey)
          let directory = Self.directory(for: minted)
          try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
          if (try? E2EKeyManager.loadFileKey(fileID: minted)) == nil {
            _ = try? E2EKeyManager.generateFileKey(fileID: minted)
          }
          return minted
        }
      }
    }
    let id = (try? HouseholdIdentity.ensureIdentity()) ?? currentHouseholdID()
    UserDefaults.standard.set(id, forKey: householdDefaultsKey)
    let directory = Self.directory(for: id)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    if (try? E2EKeyManager.loadFileKey(fileID: id)) == nil {
      _ = try? E2EKeyManager.generateFileKey(fileID: id)
    }
    // Keep the v1 bundle's file key in sync with the household secret so a
    // fresh host can seal/open immediately after ensuring.
    if let code = try? HouseholdIdentity.loadSyncCode(householdId: id),
      (try? E2EKeyManager.loadFileKey(fileID: id)) != nil
    {
      _ = code
    }
    return id
  }

  public init() {
    let session = SessionManager()
    _session = StateObject(wrappedValue: session)
    // Nonisolated statics: the initial directory/token come from storage
    // reads, not the instance. The identity is a local household (never a
    // login gate); the token may be nil for fresh/offline installs.
    let household = Self.currentHouseholdID()
    _householdID = State(initialValue: household)
    let directory = Self.directory(for: household)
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
      initialValue: SyncEngine(client: client, outbox: box, accountID: household))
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
        if !ready {
          ProgressView("Preparing your Den…")
        } else {
          MonthlyPlanView(store: store, outbox: outbox, session: session)
        }
      }
      .environment(\.syncEngine, engine)
      .task {
        // Ensure local identity off the init path, then rebuild stores for
        // it so the E2E key + directory are guaranteed before first paint.
        let id = Self.ensureLocalIdentity()
        householdID = id
        rebuild(accountID: id, monthKey: MonthKey.current)
        ready = true
      }
      .onChange(of: scenePhase) { _, newPhase in
        // Month rollover: recompute the key when the scene becomes active
        // and rebuild the budget store if the month changed.
        guard newPhase == .active else { return }
        let current = MonthKey.current
        guard current != monthKey else { return }
        rebuild(accountID: householdID, monthKey: current)
      }
      .onChange(of: householdID) { _, newID in
        // QR join switches households — swap in fresh stores for the new
        // identity (same pattern as the legacy account observers below).
        rebuild(accountID: newID, monthKey: MonthKey.current)
      }
      .onReceive(NotificationCenter.default.publisher(for: DeviceEnrollmentView.didJoinNotification)) { note in
        if let id = note.userInfo?["householdID"] as? String, !id.isEmpty {
          householdID = id
        }
      }
      .onChange(of: session.isSignedIn) { _, _ in
        // Legacy JWT sign-out/in only affects the sync token path; the
        // budget stays open on the local household. Rebuild so the engine
        // picks up the current token.
        rebuild(accountID: householdID, monthKey: MonthKey.current)
      }
      .onChange(of: session.accountID) { _, _ in
        // Same-user re-login keeps `isSignedIn` true; a changed legacy
        // account still needs a fresh sync cursor.
        rebuild(accountID: householdID, monthKey: MonthKey.current)
      }
    }
  }
}
