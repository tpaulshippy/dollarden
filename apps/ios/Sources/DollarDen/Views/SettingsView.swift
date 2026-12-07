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

  /// Local household file identifier: the canonical `HouseholdIdentity` id,
  /// else the pre-identity lane-B key, else the legacy signed-in username,
  /// else `"local"`.
  private var householdFileID: String {
    if let stored = HouseholdIdentity.storedHouseholdId, !stored.isEmpty {
      return stored
    }
    if let legacy = UserDefaults.standard.string(forKey: "den.dollar.householdID"),
      !legacy.isEmpty
    {
      return legacy
    }
    return session.accountID ?? "local"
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
              // Prefer the blind v2 transport when a household identity
              // exists: enroll the device, then push-then-pull envelopes.
              // Only `missingIdentity` falls back to the legacy JWT path;
              // any other v2 failure surfaces as today.
              if let v2 = Self.v2Identity() {
                do {
                  try await DeviceAuth.enrollIfNeeded(
                    baseURL: Config.shimBaseURL, householdHash: v2.hash)
                  let applied = try await engine.syncNowV2(
                    hash: v2.hash, householdId: v2.householdId, kid: v2.kid,
                    store: store)
                  syncMessage = "Synced (\(applied) remote change(s))."
                  syncFailed = false
                } catch let authError as DeviceAuth.AuthError
                  where authError == .http(403)
                {
                  // Occupied household, this device not enrolled: the host
                  // must mint a fresh server code (Devices → Host a new
                  // device → Show server code) and this device must re-join
                  // with it. Rotating or retrying cannot fix a 403.
                  syncMessage =
                    "Sync not enrolled for this household — open Devices and join with a fresh server code from the host."
                  syncFailed = true
                } catch let engineError as SyncEngine.SyncEngineError
                  where engineError == .alreadySyncing
                {
                  syncMessage = "Sync already in progress — try again in a moment."
                  syncFailed = true
                } catch {
                  if case SyncClient.SyncError.replayStranded = error {
                    syncMessage =
                      "Sync paused: this device's clock is behind the server. Wait a few minutes and tap Sync now again — if it keeps failing, re-enroll the device."
                    syncFailed = true
                  } else if case SyncClient.SyncError.http(403) = error {
                    // PUT-side household-mismatch: same guidance as the
                    // enroll-side 403 above (e.g. enrollment lapsed or the
                    // device was rebound elsewhere).
                    syncMessage =
                      "Sync not enrolled for this household — open Devices and join with a fresh server code from the host."
                    syncFailed = true
                  } else if Self.isMissingIdentity(error) {
                    await runLegacy(engine: engine)
                  } else {
                    syncMessage = "Sync failed: \(error.localizedDescription)"
                    syncFailed = true
                  }
                }
              } else {
                await runLegacy(engine: engine)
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
        // keep-cooking: Devices is ALWAYS visible — QR enrollment is the
        // only "login", so it must never be gated on a legacy session.
        // `fileID` is the local household (stable per-household identifier,
        // NOT the rotating monthKey — enrollment wraps the household's file
        // key, and monthKey changes every month which would orphan it).
        Section("Devices") {
          NavigationLink {
            DeviceEnrollmentView(fileID: householdFileID)
          } label: {
            Label("Enroll a device", systemImage: "qr.code")
          }
        }
        Section("About") {
          LabeledContent("Budget month", value: monthTitle(store.month.monthKey))
        }
        // Minimal account list affordance (plan 04 §4.3; the full Accounts
        // tab ships in plan 13's lane): balances, closed section, add flow,
        // close/reopen/delete — plus the picker in the transaction sheet.
        AccountsSection(store: store)
        // Legacy JWT sign-out only: hidden when there is no session (the
        // normal keep-cooking state — the budget never needs a login). Kept
        // for installs still signed in via the old username/password gate.
        if session.isSignedIn {
          Section("Account") {
            Button("Sign out", role: .destructive) {
              do {
                try session.signOut()
                // Success flips `isSignedIn`; the app root observes that and
                // refreshes the sync token path (see DollarDenApp). The
                // budget stays open on the local household.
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
      }
      .navigationTitle("Settings")
    }
  }

  // MARK: - v2 sync helpers

  struct V2Identity {
    var householdId: String
    var hash: String
    var kid: String
  }

  /// Best-known v2 identity without minting: nil when no household exists
  /// yet (legacy path then applies). Non-minting so Settings never creates
  /// a household as a side effect of tapping Sync.
  static func v2Identity() -> V2Identity? {
    guard let householdId = HouseholdIdentity.storedHouseholdId, !householdId.isEmpty,
      let code = try? HouseholdIdentity.loadSyncCode(householdId: householdId)
    else { return nil }
    let hash = HouseholdIdentity.householdHash(syncCode: code, householdId: householdId)
    guard hash.count == 64 else { return nil }
    return V2Identity(
      householdId: householdId, hash: hash, kid: HouseholdIdentity.kid(for: code))
  }

  /// `missingIdentity` arrives as `SyncClient.SyncError.missingIdentity`,
  /// `DeviceAuth.AuthError.missingIdentity`, or (across module boundaries)
  /// any error whose description names it. Only that case falls back.
  static func isMissingIdentity(_ error: Error) -> Bool {
    if let syncError = error as? SyncClient.SyncError, case .missingIdentity = syncError {
      return true
    }
    if let authError = error as? DeviceAuth.AuthError, authError == .missingIdentity {
      return true
    }
    return String(describing: error).contains("missingIdentity")
  }

  @MainActor
  private func runLegacy(engine: SyncEngine) async {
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
}

// MARK: - Manual accounts (plan 04, minimal list affordance)

/// Manual badge + balance row. Closed accounts render under their own
/// header; tombstoned rows never list.
struct AccountsSection: View {
  @ObservedObject var store: BudgetStore
  @State private var showingAdd = false
  @State private var selectedAccount: Account?

  var body: some View {
    Section("Accounts") {
      if store.openAccounts.isEmpty && store.closedAccounts.isEmpty {
        Text("No accounts yet — add a manual account to track balances here.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      ForEach(store.openAccounts) { account in
        Button { selectedAccount = account } label: {
          accountRow(account)
        }
        .buttonStyle(.plain)
      }
      if !store.closedAccounts.isEmpty {
        Text("Closed")
          .font(.caption)
          .foregroundStyle(.secondary)
        ForEach(store.closedAccounts) { account in
          Button { selectedAccount = account } label: {
            accountRow(account)
          }
          .buttonStyle(.plain)
        }
      }
      Button { showingAdd = true } label: {
        Label("Add account", systemImage: "plus")
      }
    }
    .sheet(isPresented: $showingAdd) {
      AddAccountSheet(store: store)
    }
    .sheet(item: $selectedAccount) { account in
      AccountDetailSheet(store: store, accountID: account.id)
    }
  }

  private func accountRow(_ account: Account) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(account.nickname)
            .font(.subheadline.bold())
          Text("Manual")
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
              RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.2)))
            .foregroundStyle(.secondary)
        }
        Text(accountSubtitle(account))
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer()
      Text(Money.string(cents: store.currentBalance(accountID: account.id) ?? 0))
        .font(.subheadline)
        .monospacedDigit()
    }
    .accessibilityLabel(
      "\(account.nickname), manual account, balance \(Money.string(cents: store.currentBalance(accountID: account.id) ?? 0))")
  }

  private func accountSubtitle(_ account: Account) -> String {
    switch account.kind {
    case .banking:
      let subtype: String = {
        switch account.subtype ?? .other {
        case .checking: return "Checking"
        case .savings: return "Savings"
        case .moneyMarket: return "Money Market"
        case .other: return "Other"
        }
      }()
      return account.institutionName.isEmpty
        ? subtype : "\(account.institutionName) · \(subtype)"
    case .cash:
      return "Cash"
    }
  }
}

private struct AddAccountSheet: View {
  @ObservedObject var store: BudgetStore
  @Environment(\.dismiss) private var dismiss
  @State private var kind: AccountKind = .banking
  @State private var subtype: BankingSubtype = .checking
  @State private var institutionName = ""
  @State private var nickname = ""
  @State private var startingBalance = ""

  private var isValid: Bool {
    !nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && centsFromDollars(startingBalance, signed: true) != nil
  }

  var body: some View {
    NavigationStack {
      Form {
        Section("Kind") {
          Picker("Kind", selection: $kind) {
            Text("Banking").tag(AccountKind.banking)
            Text("Cash").tag(AccountKind.cash)
          }
          .pickerStyle(.segmented)
          if kind == .banking {
            Picker("Subtype", selection: $subtype) {
              Text("Checking").tag(BankingSubtype.checking)
              Text("Savings").tag(BankingSubtype.savings)
              Text("Money Market").tag(BankingSubtype.moneyMarket)
              Text("Other").tag(BankingSubtype.other)
            }
          }
        }
        Section("Details") {
          if kind == .banking {
            TextField("Institution name", text: $institutionName)
          }
          TextField("Nickname", text: $nickname)
          TextField("Starting balance", text: $startingBalance)
            .decimalKeyboard()
          Text("Overdrawn? Enter a negative balance (e.g. -250.00).")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Add account")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            guard let cents = centsFromDollars(startingBalance, signed: true) else { return }
            // `offBudget` stays false: the toggle is hidden until plan 04
            // §4.4 (groups + off-budget filtering) lands, so no account can
            // advertise an exclusion the totals do not apply (cubic PR #11).
            let id = store.addAccount(
              kind: kind,
              subtype: kind == .banking ? subtype : nil,
              institutionName: institutionName.trimmingCharacters(in: .whitespacesAndNewlines),
              nickname: nickname,
              startingBalance: cents)
            if id != nil { dismiss() }
          }
          .disabled(!isValid)
        }
      }
    }
  }
}

/// Account detail (plan 04 §4.3): balance header, close (with receiving
/// account when nonzero) / reopen / delete flows. Delete stays disabled
/// until the derived balance is zero.
private struct AccountDetailSheet: View {
  @ObservedObject var store: BudgetStore
  let accountID: UUID
  @Environment(\.dismiss) private var dismiss
  @State private var receivingID: UUID?
  @State private var confirmingDelete = false
  @State private var showingAssign = false

  private var account: Account? {
    store.accounts.first(where: { $0.id == accountID })
  }

  var body: some View {
    NavigationStack {
      Form {
        if let account {
          Section("Balance") {
            Text(Money.string(cents: store.currentBalance(accountID: account.id) ?? 0))
              .font(.largeTitle.bold())
              .monospacedDigit()
            Text(account.closedAt == nil ? "Open" : "Closed")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
          if account.closedAt == nil, !store.liveFunds.isEmpty {
            Section("Funds") {
              Button { showingAssign = true } label: {
                Label("Assign Funds", systemImage: "tray.and.arrow.down")
              }
              .accessibilityHint("Choose which funds live in this account")
            }
          }
          if account.closedAt == nil {
            Section("Close account") {
              let balance = store.currentBalance(accountID: account.id) ?? 0
              if balance != 0 {
                Text("Balance \(Money.string(cents: balance)) must move to another open account (transfer pair).")
                  .font(.footnote)
                  .foregroundStyle(.secondary)
                Picker("Receiving account", selection: $receivingID) {
                  Text("Choose account").tag(nil as UUID?)
                  ForEach(store.openAccounts.filter { $0.id != account.id }) { other in
                    Text(other.nickname).tag(other.id as UUID?)
                  }
                }
              }
              Button("Close account") {
                if store.closeAccount(id: account.id, receivingAccountID: receivingID) {
                  dismiss()
                }
              }
              .disabled(balance != 0 && receivingID == nil)
            }
          } else {
            Section {
              Button("Reopen account") {
                store.reopenAccount(id: account.id)
                dismiss()
              }
            }
          }
          Section {
            Button(role: .destructive) { confirmingDelete = true } label: {
              Label("Delete account", systemImage: "trash")
            }
            .disabled((store.currentBalance(accountID: account.id) ?? 0) != 0)
            if (store.currentBalance(accountID: account.id) ?? 0) != 0 {
              Text("Move the balance to zero (close with a transfer) before deleting.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
          }
        }
      }
      .navigationTitle(account?.nickname ?? "Account")
      .sheet(isPresented: $showingAssign) {
        AssignFundsSheet(store: store, accountID: accountID)
      }
      .confirmationDialog(
        "Delete this account?",
        isPresented: $confirmingDelete,
        titleVisibility: .visible
      ) {
        Button("Delete account", role: .destructive) {
          if let account, store.deleteAccount(id: account.id) { dismiss() }
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("The row tombstones and syncs away. Linked transactions keep their history.")
      }
    }
  }
}
