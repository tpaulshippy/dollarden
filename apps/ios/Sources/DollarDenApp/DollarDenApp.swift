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
///   filesystem via `HouseholdPaths`).
/// - The `SessionManager` is retained ONLY for legacy JWT sync: its
///   `tokenProvider` may be nil (offline-capable — sync surfaces an error
///   but the budget works).
/// - Switching households (QR join) swaps in fresh stores for the new
///   identity. The previous household's files stay on disk untouched.
///   (Existing installs that stored `budget-*.json`/`outbox.json` at the
///   Documents top level from the pre-release skeleton start fresh under
///   their household directory; no migration — nothing shipped.)
/// - The signed-out placeholder `Documents/__signedOut/` is retained only
///   for the `directory(for: nil)` mapping; the UI never routes there for
///   edits — the app opens its household after the brief "Preparing your
///   Den…" spinner, and a failed first identity mint keeps the UI unready
///   with an error + Retry instead of opening the placeholder.
/// - The visible month follows `MonthKey.current`: when the scene returns to
///   active after a month rollover, the budget store is rebuilt for the new
///   key. The outbox is account-wide (not per-month) and survives the
///   rollover. After every rebuild the deferred queue for the new month is
///   replayed.
/// - The single shared `SyncEngine` is created here (its since/merkle cursor
///   persists per account via UserDefaults — see `SyncEngine`) and injected
///   down the hierarchy with `\.syncEngine`; `SettingsView` uses the injected
///   engine instead of minting one per tap.
@main
public struct DollarDenApp: App {
  @StateObject private var session: SessionManager
  @State private var householdID: String
  @State private var ready = false
  @State private var identityError: String?
  @State private var monthKey: String
  @State private var outbox: OutboxStore
  @State private var store: BudgetStore
  @State private var engine: SyncEngine
  @State private var coordinator: MonthStore
  @Environment(\.scenePhase) private var scenePhase

  /// UserDefaults key for the local household identifier. Canonical key lives
  /// in `HouseholdIdentity.householdIDKey`; the legacy lane-B key below is
  /// only read once to migrate installs created before that type landed.
  static let householdDefaultsKey = "den.dollar.householdID"

  /// Best-known household ID without ensuring (init path, nonisolated).
  /// Never mints; empty when no identity exists yet (the `.task` mints and
  /// rebuilds — init stays empty so no `local-<hash>` directory is ever
  /// created).
  static func currentHouseholdID() -> String {
    if let stored = HouseholdIdentity.storedHouseholdId, !stored.isEmpty {
      return stored
    }
    if let legacy = UserDefaults.standard.string(forKey: householdDefaultsKey),
      !legacy.isEmpty, UUID(uuidString: legacy) != nil
    {
      return legacy
    }
    return ""
  }

  /// Ensure a local identity exists: persist the household ID and ensure both
  /// the household secret and the E2E file key exist for it (generate on
  /// first launch; no-ops afterwards). Never throws — failures leave the
  /// previous state in place and the UI still opens (offline-capable).
  /// Creates NO directories (the rebuild owns directory creation).
  @MainActor static func ensureLocalIdentity() throws -> String {
    // One-time migration: lane-B installs stored the household under the
    // legacy key; adopt it as the canonical identity before ensuring.
    if HouseholdIdentity.storedHouseholdId == nil,
      let legacy = UserDefaults.standard.string(forKey: householdDefaultsKey),
      !legacy.isEmpty
    {
      if UUID(uuidString: legacy) != nil {
        UserDefaults.standard.set(legacy, forKey: HouseholdIdentity.householdIDKey)
        _ = try HouseholdIdentity.ensureSyncCode(householdId: legacy)
      } else {
        // Pre-UUID placeholder ("local" or a legacy username): mint a real
        // household and drop the legacy key (nothing shipped — no migration
        // of the old directory, which is left behind untouched). A mint
        // failure throws — the caller keeps the UI unready instead of
        // opening `__signedOut` for edits.
        let minted = try HouseholdIdentity.ensureIdentity()
        UserDefaults.standard.removeObject(forKey: householdDefaultsKey)
        return minted
      }
    }
    do {
      let id = try HouseholdIdentity.ensureIdentity()
      if !id.isEmpty {
        UserDefaults.standard.set(id, forKey: householdDefaultsKey)
        // Backfill a missing file key only (never overwrites a differing
        // one); the seal path falls back to the secret when absent.
        if let code = try? HouseholdIdentity.loadSyncCode(householdId: id),
          (try? E2EKeyManager.loadFileKey(fileID: id)) == nil
        {
          _ = try? E2EKeyManager.storeRawKey(code, fileID: id)
        }
        return id
      }
    } catch {
      // An existing household still opens offline (budget works; sync
      // surfaces the error). Only a first mint with no identity throws —
      // the caller must NOT fall back to `__signedOut` for edits.
      let fallback = currentHouseholdID()
      if !fallback.isEmpty { return fallback }
      throw error
    }
    // `ensureIdentity` never returns empty on success; reaching here with an
    // empty id and no throw means no identity could be established.
    let fallback = currentHouseholdID()
    if !fallback.isEmpty { return fallback }
    throw CocoaError(.fileNoSuchFile)
  }

  public init() {
    let session = SessionManager()
    _session = StateObject(wrappedValue: session)
    // Init creates NO directories and performs no Keychain/UserDefaults
    // writes: stores start empty (or from existing files) until the `.task`
    // ensures the identity and rebuilds. No `local-<hash>` leftover: an
    // empty household maps to the `__signedOut` placeholder, never a
    // `local-` directory.
    let household = Self.currentHouseholdID()
    _householdID = State(initialValue: household)
    let directory = Self.directory(for: household.isEmpty ? nil : household)
    let box = OutboxStore(directory: directory)
    let current = MonthKey.current
    let capturedToken = SessionManager.storedToken
    let client = SyncClient(
      baseURL: Config.shimBaseURL, tokenProvider: { capturedToken })
    _monthKey = State(initialValue: current)
    _outbox = State(initialValue: box)
    let freshStore = BudgetStore(monthKey: current, directory: directory, outbox: box)
    _store = State(initialValue: freshStore)
    let freshEngine = SyncEngine(client: client, outbox: box, accountID: household)
    // Route blind household entities (payees/aliases/…) to THIS store. The
    // engine is rebuilt alongside the store, so appliers never go stale.
    freshStore.registerSyncEntities(on: freshEngine)
    _engine = State(initialValue: freshEngine)
    // Multi-month coordinator (plan 11): owns descriptors, rollover, and the
    // open-month cache. It registers the `month` applier on the engine.
    let freshCoordinator = MonthStore(
      directory: directory, outbox: box, engine: freshEngine)
    freshCoordinator.registerSyncEntities(on: freshEngine)
    _coordinator = State(initialValue: freshCoordinator)
  }

  /// Account-scoped container (single source of truth:
  /// `HouseholdPaths.directory(for:)`). `nil`/empty maps to `__signedOut`.
  public static func directory(for accountID: String?) -> URL {
    HouseholdPaths.directory(for: accountID)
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
  ///
  /// After every rebuild the deferred queue for the new month is replayed
  /// (applies + clears) so cross-month envelopes pulled while another month
  /// was open land as soon as that month is viewed.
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
    let newStore = BudgetStore(monthKey: newMonth, directory: directory, outbox: box)
    store = newStore
    let newEngine = SyncEngine(client: client, outbox: box, accountID: accountID)
    // Route blind household entities to the new store (see init).
    newStore.registerSyncEntities(on: newEngine)
    engine = newEngine
    // Coordinator follows the same rebuild (descriptors are household state;
    // the cache drops with the old directory).
    let newCoordinator = MonthStore(directory: directory, outbox: box, engine: newEngine)
    newCoordinator.registerSyncEntities(on: newEngine)
    coordinator = newCoordinator
    // Replay any deferred cross-month payloads for the month just opened.
    Task { @MainActor in
      _ = try? await newEngine.replayDeferred(monthKey: newMonth, store: newStore)
    }
  }

  /// Switch the visible month (plan 11 switcher): open (or create-view) the
  /// month through the coordinator — deferred replay runs on first open —
  /// and swap it in as the visible store. The previous month's snapshot is
  /// already persisted (stores persist on every mutation), so the swap is
  /// lossless.
  @MainActor private func selectMonth(_ key: String) async {
    guard key != monthKey else { return }
    guard let opened = try? await coordinator.open(key) else { return }
    opened.registerSyncEntities(on: engine)
    monthKey = key
    store = opened
  }

  /// Single rebuild path: ensure identity off the init path, then rebuild
  /// stores for it (E2E key + directory guaranteed before first paint),
  /// replay deferred, and mark ready. A first-mint failure throws: the UI
  /// stays unready with a retry instead of opening `__signedOut` for edits.
  @MainActor private func boot() async {
    do {
      let id = try Self.ensureLocalIdentity()
      identityError = nil
      householdID = id
      rebuild(accountID: id.isEmpty ? nil : id, monthKey: MonthKey.current)
      ready = true
    } catch {
      identityError = error.localizedDescription
      ready = false
    }
  }

  public var body: some Scene {
    WindowGroup {
      Group {
        if !ready {
          if let identityError {
            VStack(spacing: 12) {
              Text("Could not set up this device's identity.")
                .font(.headline)
              Text(identityError)
                .font(.footnote)
                .foregroundStyle(.secondary)
              Button("Retry") {
                Task { await boot() }
              }
              .buttonStyle(.borderedProminent)
            }
            .padding()
          } else {
            ProgressView("Preparing your Den…")
          }
        } else {
          MonthlyPlanView(
            store: store, outbox: outbox, session: session,
            coordinator: coordinator,
            onSelectMonth: { key in
              Task { @MainActor in await selectMonth(key) }
            }
          )
        }
      }
      .environment(\.syncEngine, engine)
      .task {
        await boot()
      }
      .onChange(of: scenePhase) { _, newPhase in
        // Month rollover: recompute the key when the scene becomes active
        // and rebuild the budget store if the month changed.
        guard newPhase == .active else { return }
        let current = MonthKey.current
        guard current != monthKey else { return }
        rebuild(accountID: householdID.isEmpty ? nil : householdID, monthKey: current)
      }
      .onChange(of: householdID) { _, newID in
        // QR join switches households — swap in fresh stores for the new
        // identity (same pattern as the legacy account observers below).
        // Rebuilds only on change (`onChange` never fires for equal values).
        rebuild(
          accountID: newID.isEmpty ? nil : newID, monthKey: MonthKey.current)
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
        rebuild(
          accountID: householdID.isEmpty ? nil : householdID,
          monthKey: MonthKey.current)
      }
      .onChange(of: session.accountID) { _, _ in
        // Same-user re-login keeps `isSignedIn` true; a changed legacy
        // account still needs a fresh sync cursor.
        rebuild(
          accountID: householdID.isEmpty ? nil : householdID,
          monthKey: MonthKey.current)
      }
    }
  }
}
