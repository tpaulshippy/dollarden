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
public struct AccountDetailView: View {
  @ObservedObject var store: BudgetStore
  public var accountID: UUID
  @Environment(\.dismiss) private var dismiss

  @State private var editingNickname = false
  @State private var nicknameDraft = ""
  @State private var editingInstitution = false
  @State private var institutionDraft = ""
  @State private var closing = false
  @State private var receivingID: UUID?
  @State private var confirmingDelete = false
  @State private var deleteDraft = ""
  @State private var fundDetailID: UUID?
  @State private var assigning = false

  public init(store: BudgetStore, accountID: UUID) {
    self.store = store
    self.accountID = accountID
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
        Button("Done") { dismiss() }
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
      .sheet(isPresented: $editingNickname) {
        RenameSheet(title: "Nickname", initialName: account.nickname) { newName in
          store.renameAccount(id: account.id, nickname: newName)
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
            receivingID = store.openAccounts.first(where: { $0.id != account.id })?.id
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
        onDeleted: { dismiss() })
    }
  }
}

/// Close-with-transfer sheet (plan 13 §2): a nonzero balance must move to
/// an open receiving account first (transfer pair, mirroring upstream);
/// zero-balance accounts close immediately.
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
        if balance != 0 {
          Section("Move balance to") {
            if receivers.isEmpty {
              Text("You need another open account to receive the balance — add one first.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            } else {
              Picker("Receiving account", selection: $receivingID) {
                ForEach(receivers) { account in
                  Text(account.nickname).tag(account.id as UUID?)
                }
              }
              if let receivingID,
                let name = store.account(id: receivingID)?.nickname
              {
                Text(
                  balance > 0
                    ? "\(Money.string(cents: balance)) moves from this account to \(name)."
                    : "\(Money.string(cents: -balance)) moves from \(name) to cover this account."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
              }
            }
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
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Close") {
            if store.closeAccount(
              id: accountID,
              receivingAccountID: balance == 0 ? nil : receivingID)
            {
              dismiss()
            } else {
              failed = true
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
  private var matches: Bool { draft == account.nickname }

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
              dismiss()
              onDeleted()
            }
          }
          .disabled(!matches || balance != 0)
        }
      }
    }
  }
}
