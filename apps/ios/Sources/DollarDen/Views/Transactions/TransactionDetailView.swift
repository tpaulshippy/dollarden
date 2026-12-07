import Foundation
import SwiftUI

// MARK: - Transaction detail (plan 12 §2)
//
// Read-first surface for one transaction: full field list, split breakdown
// with per-child amounts, linked transfer counterpart jump, and a short
// history footer. Edits happen in the entry sheet (Edit button); nothing
// here mutates.

/// Detail for one transaction, by id (live-looked-up so counterpart jumps
/// and restores stay fresh). `onEdit` opens the entry sheet for the shown
/// row; transfer legs offer a counterpart jump instead of category UI.
public struct TransactionDetailView: View {
  @ObservedObject var store: BudgetStore
  public var transactionID: UUID
  public var onEdit: ((BudgetTransaction) -> Void)?

  @State private var counterpartID: UUID?

  public init(
    store: BudgetStore, transactionID: UUID,
    onEdit: ((BudgetTransaction) -> Void)? = nil
  ) {
    self.store = store
    self.transactionID = transactionID
    self.onEdit = onEdit
  }

  private var transaction: BudgetTransaction? {
    store.transactions.first(where: { $0.id == transactionID })
  }

  private func categoryName(for id: UUID?) -> String {
    guard let id else { return "No category" }
    for group in store.month.groups {
      if let match = group.categories.first(where: { $0.id == id }) {
        return "\(group.name) · \(match.name)"
      }
    }
    return "Unknown category"
  }

  private var isPendingUpload: Bool {
    store.pendingUploadTransactionIDs.contains(transactionID)
  }

  public var body: some View {
    Group {
      if let tx = transaction {
        detailForm(tx)
      } else {
        VStack(spacing: 8) {
          Image(systemName: "tray")
            .font(.largeTitle)
            .foregroundStyle(.secondary)
          Text("Transaction not found")
            .font(.headline)
          Text("It may have been permanently deleted on another device.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .navigationTitle("Details")
    .toolbar {
      if let tx = transaction, onEdit != nil {
        ToolbarItem(placement: .primaryAction) {
          Button("Edit") { onEdit?(tx) }
            .disabled(tx.isOpeningBalance)
        }
      }
    }
    .sheet(item: $counterpartID) { id in
      NavigationStack {
        TransactionDetailView(store: store, transactionID: id, onEdit: onEdit)
      }
    }
  }

  private func detailForm(_ tx: BudgetTransaction) -> some View {
    Form {
      Section {
        HStack {
          VStack(alignment: .leading, spacing: 4) {
            Text(tx.payee)
              .font(.headline)
            Text(tx.date.formatted(.dateTime.month(.wide).day().year()))
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }
          Spacer()
          VStack(alignment: .trailing, spacing: 4) {
            Text(Money.string(cents: tx.amountCents))
              .font(.title2.bold())
              .monospacedDigit()
              .foregroundStyle(tx.amountCents < 0 ? .green : .primary)
            statusLine(tx)
          }
        }
        .padding(.vertical, 4)
      }

      if tx.transferID != nil {
        transferSection(tx)
      } else if tx.isSplit {
        splitSection(tx)
      } else {
        Section("Budget item") {
          HStack {
            Label("Category", systemImage: "tag")
            Spacer()
            Text(categoryName(for: tx.categoryID))
              .foregroundStyle(.secondary)
          }
        }
      }

      Section("Details") {
        if let account = tx.accountID.flatMap({ store.account(id: $0) }) {
          HStack {
            Label("Account", systemImage: "banknote")
            Spacer()
            Text(account.nickname)
              .foregroundStyle(.secondary)
          }
        } else {
          HStack {
            Label("Account", systemImage: "banknote")
            Spacer()
            Text("No account")
              .foregroundStyle(.secondary)
          }
        }
        if let check = tx.checkNumber {
          HStack {
            Label("Check", systemImage: "checkmark.rectangle")
            Spacer()
            Text(check)
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }
        }
        if !tx.note.isEmpty {
          HStack(alignment: .top) {
            Label("Note", systemImage: "note.text")
            Spacer()
            Text(tx.note)
              .foregroundStyle(.secondary)
              .multilineTextAlignment(.trailing)
          }
        }
        HStack {
          Label("Cleared", systemImage: tx.cleared ? "checkmark.circle.fill" : "circle")
          Spacer()
          Text(tx.cleared ? "Cleared" : "Pending")
            .foregroundStyle(tx.cleared ? .green : .secondary)
        }
      }

      Section("History") {
        HStack {
          Label("Last updated", systemImage: "clock")
          Spacer()
          Text(tx.updatedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
            .foregroundStyle(.secondary)
        }
        if isPendingUpload {
          Label("Waiting to sync", systemImage: "cloud")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        if tx.deletedAt != nil {
          Label("In trash — restore from Track → Trash", systemImage: "trash")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
    }
  }

  private func statusLine(_ tx: BudgetTransaction) -> some View {
    HStack(spacing: 4) {
      Circle()
        .fill(tx.cleared ? Color.green : Color.secondary)
        .frame(width: 8, height: 8)
        .accessibilityHidden(true)
      Text(tx.cleared ? "Cleared" : "Pending")
        .font(.caption)
        .foregroundStyle(tx.cleared ? .green : .secondary)
      if isPendingUpload {
        Image(systemName: "cloud")
          .font(.caption)
          .foregroundStyle(.secondary)
          .accessibilityLabel("Waiting to sync")
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(tx.cleared ? "Cleared" : "Pending")
  }

  /// Transfer counterpart section (plan 12 §2): the partner leg's account +
  /// amount with a jump. Legs move atomically; the pair nets to zero.
  private func transferSection(_ tx: BudgetTransaction) -> some View {
    Section("Transfer") {
      if let partnerID = tx.transferID,
        let partner = store.transactions.first(where: { $0.id == partnerID })
      {
        let partnerAccount =
          partner.accountID.flatMap { store.account(id: $0)?.nickname } ?? "Unknown account"
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(partnerAccount)
              .font(.subheadline)
            Text(Money.string(cents: partner.amountCents))
              .font(.caption)
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button("View counterpart") { counterpartID = partner.id }
            .font(.footnote.bold())
            .buttonStyle(.plain)
            .foregroundStyle(.blue)
        }
        .accessibilityLabel("Transfer counterpart in \(partnerAccount)")
      } else {
        Text("Counterpart unavailable — it may have been deleted on another device.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      Text("Transfers move money between accounts; they never count as spending.")
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
  }

  /// Split breakdown (plan 12 §2): per-child category + amount; the parent
  /// amount always equals the sum (store-enforced on every write).
  private func splitSection(_ tx: BudgetTransaction) -> some View {
    Section("Split") {
      ForEach(tx.splits ?? []) { child in
        HStack {
          Text(categoryName(for: child.categoryID))
            .font(.subheadline)
          Spacer()
          Text(Money.string(cents: child.amountCents))
            .font(.subheadline)
            .monospacedDigit()
          if !child.note.isEmpty {
            Text(child.note)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        .accessibilityLabel(
          "\(categoryName(for: child.categoryID)), \(Money.string(cents: child.amountCents))")
      }
      HStack {
        Text("Total")
          .font(.subheadline.bold())
        Spacer()
        Text(Money.string(cents: tx.amountCents))
          .font(.subheadline.bold())
          .monospacedDigit()
      }
    }
  }
}

extension UUID: Identifiable {
  public var id: UUID { self }
}
