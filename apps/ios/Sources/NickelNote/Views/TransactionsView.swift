import SwiftUI

/// Step 3 — track spending: the month's transaction list.
public struct TransactionsView: View {
  @ObservedObject var store: BudgetStore
  @State private var showingAdd = false

  public init(store: BudgetStore) { self.store = store }

  public var body: some View {
    List {
      ForEach(store.transactions.sorted(by: { $0.date > $1.date })) { tx in
        VStack(alignment: .leading) {
          HStack {
            Text(tx.payee).bold()
            Spacer()
            Text(Money.string(cents: tx.amountCents))
          }
          if !tx.note.isEmpty {
            Text(tx.note).font(.footnote).foregroundStyle(.secondary)
          }
        }
      }
    }
    .navigationTitle("Track")
    .toolbar {
      Button("Add", systemImage: "plus") { showingAdd = true }
    }
    .sheet(isPresented: $showingAdd) {
      AddTransactionView(store: store)
    }
  }
}

private struct AddTransactionView: View {
  @ObservedObject var store: BudgetStore
  @Environment(\.dismiss) private var dismiss
  @State private var payee = ""
  @State private var amount = ""

  init(store: BudgetStore) { self.store = store }

  var body: some View {
    NavigationStack {
      Form {
        TextField("Payee", text: $payee)
        TextField("Amount", text: $amount)
          .keyboardType(.decimalPad)
      }
      .navigationTitle("Add transaction")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            let cents = Int((Double(amount) ?? 0) * 100)
            store.addTransaction(BudgetTransaction(payee: payee, amountCents: cents))
            dismiss()
          }
          .disabled(payee.isEmpty)
        }
      }
    }
  }
}
