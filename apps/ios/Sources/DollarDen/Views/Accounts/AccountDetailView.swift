import Foundation
import SwiftUI

// MARK: - Account detail (plan 13 §2)
//
// Balance header (derived), fund assignment section, recent transactions
// (filterable to the account via the plan-09 query engine), edit
// nickname/institution, close (requires zero balance or a receiving-account
// transfer), reopen, and explicit delete (zero-balance only, typed
// nickname).

/// Detail for one account, by id (live-looked-up so close/reopen/delete
/// states stay fresh).
///
/// Sheet-dismissal contract (plan 13 review P1-1): this view never owns its
/// own presentation — the list presents it via `.sheet(item:)` and passes
/// `onDismissDetail`, which nils the routing id. Done/delete funnel through
/// that callback (plus the environment dismiss as a belt-and-braces); the
/// delete child sheet likewise never dismisses itself — it reports via
/// `onDeleted` and the detail layer owns the dismissal. One dismissal per
/// layer, no `detailAccountID` zombie.
public struct AccountDetailView: View {
  @ObservedObject var store: BudgetStore
  public var accountID: UUID
  public var onDismissDetail: () -> Void = {}
  @Environment(\.dismiss) private var dismiss

  @State private var editingNickname = false
  @State private var nicknameDraft = ""
  @State private var editingInstitution = false
  @State private var institutionDraft = ""
  @State private var editingSubtype = false
  @State private var closing = false
  @State private var receivingID: UUID?
  @State private var confirmingDelete = false
  @State private var deleteDraft = ""
  @State private var fundDetailID: UUID?
  @State private var assigning = false

  public init(store: BudgetStore, accountID: UUID, onDismissDetail: @escaping () -> Void = {}) {
    self.store = store
    self.accountID = accountID
    self.onDismissDetail = onDismissDetail
  }

  private var account: Account? { store.account(id: accountID) }
  private var balance: Int { store.currentBalance(accountID: accountID) ?? 0 }

  /// Recent transactions in this account (plan 13 §2): alive activity,
  /// newest first, top 10. Opening-balance markers are ledger baselines,
  /// not activity, so they stay out of this list.
  private var recent: [BudgetTransaction] {
    Array(
      store.runQuery(
        TransactionQuery(accountIDs: [accountID], scope: .alive)
      ).allItems.filter { !$0.isOpeningBalance }.prefix(10))
  }

  private var assigned: [(category: BudgetCategory, state: FundState)] {
    store.liveFunds.filter {
      store.assignedAccountID(for: $0.state.id) == accountID
    }
  }

  public var body: some View {
    Group {
      if let account {
        detailForm(account)
      } else {
        VStack(spacing: 8) {
          Image(systemName: "banknote")
            .font(.largeTitle)
            .foregroundStyle(.secondary)
          Text("Account not found")
            .font(.headline)
          Text("It may have been deleted on another device.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .navigationTitle(account?.nickname ?? "Account")
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Done") {
          dismiss()
          onDismissDetail()
        }
      }
    }
    .sheet(isPresented: $assigning) {
      AssignFundsSheet(store: store, accountID: accountID)
    }
    .sheet(item: $fundDetailID) { categoryID in
      NavigationStack {
        BudgetItemDetailSheet(store: store, categoryID: categoryID)
      }
    }
  }

  private func detailForm(_ account: Account) -> some View {
    Form {
      Section {
        VStack(alignment: .leading, spacing: 4) {
          Text("Balance")
            .font(.caption)
            .foregroundStyle(.secondary)
          Text(Money.string(cents: balance))
            .font(.largeTitle.bold())
            .monospacedDigit()
            .foregroundStyle(balance < 0 ? .red : .primary)
            .accessibilityLabel("Balance, \(Money.string(cents: balance))")
          Text("Derived from the starting balance plus every transaction — never stored.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
      }
      if account.closedAt != nil {
        Section {
          Label("This account is closed — balances stay in net worth with a closed marker.", systemImage: "lock.fill")
            .font(.footnote)
            .foregroundStyle(.secondary)
          Button("Reopen account") {
            store.reopenAccount(id: account.id)
          }
          .buttonStyle(.plain)
          .foregroundStyle(.green)
        }
      }
      Section("Funds here") {
        if assigned.isEmpty {
          Text("No funds assigned to this account yet.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        } else {
          ForEach(assigned, id: \.state.id) { entry in
            HStack {
              Button { fundDetailID = entry.category.id } label: {
                Text(entry.category.name)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
              }
              .buttonStyle(.plain)
              Spacer()
              Text(Money.string(cents: entry.category.remaining))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
              Button {
                store.unassignFund(entry.state.id)
              } label: {
                Image(systemName: "xmark.circle")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)
              .accessibilityLabel("Unassign \(entry.category.name) from \(account.nickname)")
            }
          }
        }
        if account.closedAt == nil {
          Button("Assign Funds") { assigning = true }
            .buttonStyle(.plain)
            .foregroundStyle(.green)
        }
      }
      Section("Recent transactions") {
        if recent.isEmpty {
          Text("Nothing here yet — new entries in this account appear here.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        } else {
          ForEach(recent) { tx in
            HStack {
              VStack(alignment: .leading, spacing: 1) {
                Text(tx.payee)
                  .font(.subheadline)
                Text(tx.date.formatted(.dateTime.month(.abbreviated).day()))
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              Spacer()
              Text(Money.string(cents: tx.amountCents))
                .font(.subheadline)
                .monospacedDigit()
            }
            .accessibilityLabel("\(tx.payee), \(Money.string(cents: tx.amountCents))")
          }
        }
      }
      Section("Edit") {
        Button {
          nicknameDraft = account.nickname
          editingNickname = true
        } label: {
          HStack {
            Text("Nickname")
            Spacer()
            Text(account.nickname)
              .foregroundStyle(.secondary)
          }
        }
        .buttonStyle(.plain)
        if account.kind == .banking {
          Button {
            editingSubtype = true
          } label: {
            HStack {
              Text("Account type")
              Spacer()
              Text(subtypeLabel(account.subtype))
                .foregroundStyle(.secondary)
            }
          }
          .buttonStyle(.plain)
          Button {
            institutionDraft = account.institutionName
            editingInstitution = true
          } label: {
            HStack {
              Text("Institution")
              Spacer()
              Text(account.institutionName.isEmpty ? "None" : account.institutionName)
                .foregroundStyle(.secondary)
            }
          }
          .buttonStyle(.plain)
        }
      }
      // Sheet invariant (plan 13 review P2-9): every modal here hangs off a
      // distinct presenter (body vs. form sections) and only one fires at a
      // time — `assigning`/`fundDetailID` on the body, the edit/close/delete
      // family on the form. Never hoist two onto the same presenter.
      .sheet(isPresented: $editingNickname) {
        RenameSheet(title: "Nickname", initialName: account.nickname) { newName in
          store.renameAccount(id: account.id, nickname: newName)
        }
      }
      .sheet(isPresented: $editingSubtype) {
        SubtypeSheet(current: account.subtype) { newSubtype in
          store.setBankingSubtype(id: account.id, subtype: newSubtype)
        }
      }
      .sheet(isPresented: $editingInstitution) {
        RenameSheet(title: "Institution", initialName: account.institutionName, allowBlank: true) { newName in
          store.setInstitutionName(id: account.id, institutionName: newName)
        }
      }
      Section("Danger zone") {
        if account.closedAt == nil {
          Button("Close account") {
            receivingID = defaultReceiver(excluding: account.id)
            closing = true
          }
          .buttonStyle(.plain)
          .foregroundStyle(.orange)
        }
        Button("Delete account", role: .destructive) {
          deleteDraft = ""
          confirmingDelete = true
        }
        .buttonStyle(.plain)
      }
    }
    .sheet(isPresented: $closing) {
      CloseAccountSheet(store: store, accountID: account.id, receivingID: $receivingID)
    }
    .sheet(isPresented: $confirmingDelete) {
      DeleteAccountSheet(
        store: store, account: account, draft: $deleteDraft,
        onDeleted: {
          // Parent owns dismissal (P1-1): drop the child sheet, close the
          // detail, and nil the list's routing id in one place.
          confirmingDelete = false
          dismiss()
          onDismissDetail()
        })
    }
  }

  /// Default close receiver (plan 13 review P2-10): the smart default
  /// account when it isn't the closing one, else the nickname-sorted first
  /// open account — deterministic across devices, not insertion order.
  private func defaultReceiver(excluding id: UUID) -> UUID? {
    let candidates = store.openAccounts.filter { $0.id != id }
    guard !candidates.isEmpty else { return nil }
    if let smart = store.defaultAccountID(),
      smart != id,
      candidates.contains(where: { $0.id == smart })
    {
      return smart
    }
    return candidates.sorted {
      $0.nickname.localizedCaseInsensitiveCompare($1.nickname) == .orderedAscending
    }.first?.id
  }

  private func subtypeLabel(_ subtype: BankingSubtype?) -> String {
    switch subtype {
    case .checking: return "Checking"
    case .savings: return "Savings"
    case .moneyMarket: return "Money Market"
    case .other: return "Other"
    case nil: return "Banking"
    }
  }
}

/// Banking subtype correction sheet (plan 13 review P2-6): the Add flow
/// captures subtype, but imports/mistaps happen — editing here beats
/// delete/recreate (which would orphan history).
public struct SubtypeSheet: View {
  public var current: BankingSubtype?
  public var onSave: (BankingSubtype) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var picked: BankingSubtype

  public init(current: BankingSubtype?, onSave: @escaping (BankingSubtype) -> Void) {
    self.current = current
    self.onSave = onSave
    self._picked = State(initialValue: current ?? .checking)
  }

  public var body: some View {
    NavigationStack {
      Form {
        Section("Account type") {
          ForEach(BankingSubtype.allCases, id: \.self) { option in
            Button {
              picked = option
            } label: {
              HStack {
                Text(label(option))
                  .foregroundStyle(.primary)
                Spacer()
                if picked == option {
                  Image(systemName: "checkmark")
                    .foregroundStyle(Color.accentColor)
                }
              }
              .padding(.vertical, 4)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
      }
      .navigationTitle("Account type")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            onSave(picked)
            dismiss()
          }
          .disabled(picked == current)
        }
      }
    }
  }

  private func label(_ subtype: BankingSubtype) -> String {
    switch subtype {
    case .checking: return "Checking"
    case .savings: return "Savings"
    case .moneyMarket: return "Money Market"
    case .other: return "Other"
    }
  }
}

/// Close-with-transfer sheet (plan 13 §2): a nonzero balance must move to
/// an open receiving account first (transfer pair, mirroring upstream);
/// zero-balance accounts close immediately. The receiver pick is always
/// carried through (never forced to nil at zero balance) so assigned funds
/// follow the money even when no transfer posts. A stale (tombstoned or
/// newly-closed) pick repairs to the first live receiver on appear/change.
public struct CloseAccountSheet: View {
  @ObservedObject var store: BudgetStore
  public var accountID: UUID
  @Binding public var receivingID: UUID?
  @Environment(\.dismiss) private var dismiss
  @State private var failed = false

  public init(store: BudgetStore, accountID: UUID, receivingID: Binding<UUID?>) {
    self.store = store
    self.accountID = accountID
    self._receivingID = receivingID
  }

  private var balance: Int { store.currentBalance(accountID: accountID) ?? 0 }
  private var receivers: [Account] {
    store.openAccounts.filter { $0.id != accountID }
  }

  /// The live receiver, if the pick still resolves to an open account.
  private var liveReceiver: Account? {
    guard let receivingID else { return nil }
    return receivers.first(where: { $0.id == receivingID })
  }

  /// Repair a stale pick (plan 13 review P1-4): tombstoned/closed receivers
  /// fail `closeAccount` — fall back to the first live receiver instead of
  /// leaving a dead selection behind.
  private func repairReceiver() {
    if liveReceiver == nil {
      receivingID = receivers.first?.id
    }
  }

  public var body: some View {
    NavigationStack {
      Form {
        Section {
          Text("Closing is reversible — reopen any time. The balance has to go somewhere first.")
            .font(.footnote)
            .foregroundStyle(.secondary)
          HStack {
            Text("Current balance")
            Spacer()
            Text(Money.string(cents: balance))
              .monospacedDigit()
              .font(.headline)
          }
        }
        if !receivers.isEmpty {
          Section(balance != 0 ? "Move balance to" : "Funds go to") {
            Picker("Receiving account", selection: $receivingID) {
              ForEach(receivers) { account in
                Text(account.nickname).tag(account.id as UUID?)
              }
            }
            if balance != 0 {
              if let receiver = liveReceiver {
                Text(
                  balance > 0
                    ? "\(Money.string(cents: balance)) moves from this account to \(receiver.nickname)."
                    : "\(Money.string(cents: -balance)) moves from \(receiver.nickname) to cover this account."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
              }
            } else {
              Text("No money moves, but any funds assigned here follow to the picked account.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
          }
        } else if balance != 0 {
          Section("Move balance to") {
            Text("You need another open account to receive the balance — add one first.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        if failed {
          Section {
            Text("Couldn't close — pick a valid receiving account.")
              .font(.footnote)
              .foregroundStyle(.red)
          }
        }
      }
      .navigationTitle("Close account")
      .onAppear { repairReceiver() }
      .onChange(of: store.openAccounts.map(\.id)) { _, _ in repairReceiver() }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Close") {
            // The receiver rides along even at zero balance (plan 13 review
            // P1-2): funds follow the money without a transfer posting.
            if store.closeAccount(id: accountID, receivingAccountID: receivingID) {
              dismiss()
            } else {
              failed = true
              repairReceiver()
            }
          }
          .disabled(balance != 0 && (receivingID == nil || receivers.isEmpty))
        }
      }
    }
  }
}

/// Explicit delete (plan 13 §2): zero-balance only (the store enforces),
/// typed-nickname confirm, framed as permanent where close is reversible.
///
/// Dismissal contract (plan 13 review P1-1): this sheet never dismisses
/// itself — on success it reports via `onDeleted` and the presenting detail
/// layer owns the dismissal (single dismissal per layer).
public struct DeleteAccountSheet: View {
  @ObservedObject var store: BudgetStore
  public var account: Account
  @Binding public var draft: String
  public var onDeleted: () -> Void
  @Environment(\.dismiss) private var dismiss

  public init(
    store: BudgetStore, account: Account, draft: Binding<String>,
    onDeleted: @escaping () -> Void = {}
  ) {
    self.store = store
    self.account = account
    self._draft = draft
    self.onDeleted = onDeleted
  }

  private var balance: Int { store.currentBalance(accountID: account.id) ?? 0 }
  /// Trimmed comparison (plan 13 review P2-8): autocorrect/autofill padding
  /// must not brick the confirm — the hint shows the trimmed value.
  private var trimmedDraft: String {
    draft.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  private var matches: Bool { trimmedDraft == account.nickname }

  public var body: some View {
    NavigationStack {
      Form {
        Section {
          Text("Deleting is permanent — history rows keep their account link, but the account is gone for good. Close instead if you might need it back.")
            .font(.footnote)
            .foregroundStyle(.secondary)
          if balance != 0 {
            Text("This account still holds \(Money.string(cents: balance)) — move or spend it to zero first (close-with-transfer does this in one step).")
              .font(.footnote)
              .foregroundStyle(.red)
          }
        }
        Section("Type “\(account.nickname)” to confirm") {
          TextField("Account nickname", text: $draft)
            .accessibilityLabel("Type the account nickname to confirm delete")
          if !trimmedDraft.isEmpty, !matches {
            Text("Doesn't match yet — check extra spaces or capitalization.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
      }
      .navigationTitle("Delete account")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .destructiveAction) {
          Button("Delete") {
            if store.deleteAccount(id: account.id) {
              onDeleted()
            }
          }
          .disabled(!matches || balance != 0)
        }
      }
    }
  }
}
