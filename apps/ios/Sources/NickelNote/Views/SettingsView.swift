import SwiftUI

public struct SettingsView: View {
  @ObservedObject var store: BudgetStore
  @ObservedObject var outbox: OutboxStore
  @ObservedObject var session: SessionManager
  @State private var syncMessage: String?

  public init(store: BudgetStore, outbox: OutboxStore, session: SessionManager) {
    self.store = store
    self.outbox = outbox
    self.session = session
  }

  public var body: some View {
    List {
      Section("Sync") {
        LabeledContent("Server", value: Config.shimBaseURL.absoluteString)
        LabeledContent("Pending changes", value: "\(outbox.pending.count)")
        Button("Sync now") {
          Task {
            let client = SyncClient(
              baseURL: Config.shimBaseURL, tokenProvider: { session.token })
            let engine = SyncEngine(client: client, outbox: outbox)
            do {
              let decision = try await engine.syncNow()
              syncMessage = "Synced (\(String(describing: decision)))."
            } catch {
              syncMessage = "Sync failed: \(error.localizedDescription)"
            }
          }
        }
        if let syncMessage {
          Text(syncMessage).font(.footnote).foregroundStyle(.secondary)
        }
      }
      Section("Devices") {
        NavigationLink("Enroll a device") {
          DeviceEnrollmentView(fileID: store.month.monthKey)
        }
      }
      Section("Account") {
        Button("Sign out", role: .destructive) { session.signOut() }
      }
    }
    .navigationTitle("Settings")
  }
}
