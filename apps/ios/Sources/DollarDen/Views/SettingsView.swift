import SwiftUI

/// Environment key carrying the single shared `SyncEngine` owned by the app
/// root (`DollarDenApp` sets it; `MonthlyPlanView` passes environment through
/// untouched, so no intermediary changes are needed). `nil` when presented
/// outside the app root (previews) — the Sync button then falls back to a
/// throwaway engine so the view still renders and builds.
public struct SyncEngineKey: EnvironmentKey {
  public static let defaultValue: SyncEngine? = nil
}

extension EnvironmentValues {
  public var syncEngine: SyncEngine? {
    get { self[SyncEngineKey.self] }
    set { self[SyncEngineKey.self] = newValue }
  }
}

public struct SettingsView: View {
  @ObservedObject var store: BudgetStore
  @ObservedObject var outbox: OutboxStore
  @ObservedObject var session: SessionManager
  @Environment(\.syncEngine) private var sharedEngine
  @State private var syncMessage: String?
  @State private var syncFailed = false
  @State private var syncing = false
  @State private var signOutError: String?

  public init(store: BudgetStore, outbox: OutboxStore, session: SessionManager) {
    self.store = store
    self.outbox = outbox
    self.session = session
  }

  public var body: some View {
    NavigationStack {
      List {
        Section("Sync") {
          LabeledContent("Server", value: Config.shimBaseURL.absoluteString)
          LabeledContent("Pending changes", value: "\(outbox.pending.count)")
          Button {
            guard !syncing else { return }
            Task {
              syncing = true
              defer { syncing = false }
              // The shared engine (owned by the app root) persists the
              // since/merkle cursor across launches; the fallback only serves
              // previews that provide no environment engine.
              let engine = sharedEngine
                ?? SyncEngine(
                  client: SyncClient(
                    baseURL: Config.shimBaseURL, tokenProvider: { session.token }),
                  outbox: outbox,
                  accountID: session.accountID)
              do {
                let decision = try await engine.syncNow()
                syncMessage = "Synced (\(String(describing: decision)))."
                syncFailed = false
              } catch let engineError as SyncEngine.SyncEngineError
                where engineError == .alreadySyncing
              {
                syncMessage = "Sync already in progress — try again in a moment."
                syncFailed = true
              } catch {
                syncMessage = "Sync failed: \(error.localizedDescription)"
                syncFailed = true
              }
            }
          } label: {
            Label(
              syncing ? "Syncing…" : "Sync now", systemImage: "arrow.triangle.2.circlepath")
          }
          .disabled(syncing || (sharedEngine?.isSyncing ?? false))
          if let syncMessage {
            Text(syncMessage).font(.footnote)
              .foregroundStyle(syncFailed ? .red : .secondary)
          }
        }
        // No shared "default" account: without a signed-in account ID there
        // is no file key to wrap, so enrollment stays hidden until sign-in
        // provides one (never `session.accountID ?? "default"`).
        if let accountID = session.accountID, !accountID.isEmpty {
          Section("Devices") {
            NavigationLink {
              // Stable per-account file identifier, NOT the rotating monthKey:
              // enrollment wraps the account's file key, and monthKey changes
              // every month (which would orphan the wrapped key). Any key
              // provisioning beyond this placeholder is future work owned by
              // the E2EKeyManager lane (see its honesty docs).
              DeviceEnrollmentView(fileID: accountID)
            } label: {
              Label("Enroll a device", systemImage: "qr.code")
            }
          }
        }
        Section("About") {
          LabeledContent("Budget month", value: monthTitle(store.month.monthKey))
        }
        Section("Account") {
          Button("Sign out", role: .destructive) {
            do {
              try session.signOut()
              // Success flips `isSignedIn`; the app root observes that and
              // tears down the account-scoped stores (see DollarDenApp).
            } catch {
              signOutError =
                "Sign-out failed (\(error.localizedDescription)). Your session was kept — try again."
            }
          }
          if let signOutError {
            Text(signOutError).font(.footnote).foregroundStyle(.red)
          }
        }
      }
      .navigationTitle("Settings")
    }
  }
}
