import SwiftUI

/// Track spending: the month's transactions grouped by day, with a full
/// add-transaction sheet (payee + amount + category + date).
public struct TransactionsView: View {
  @ObservedObject var store: BudgetStore
  @State private var showingAdd = false

  public init(store: BudgetStore) { self.store = store }

  private var days: [(date: Date, items: [BudgetTransaction])] {
    let calendar = Calendar.current
    let grouped = Dictionary(grouping: store.transactions) { tx in
      calendar.startOfDay(for: tx.date)
    }
    return grouped
      .map { (date: $0.key, items: $0.value.sorted(by: { $0.date > $1.date })) }
      .sorted(by: { $0.date > $1.date })
  }

  func categoryName(for tx: BudgetTransaction) -> String {
    guard let id = tx.categoryID else { return "No category" }
    for group in store.month.groups {
      if let match = group.categories.first(where: { $0.id == id }) {
        return match.name
      }
    }
    return "No category"
  }

  public var body: some View {
    NavigationStack {
      Group {
        if store.transactions.isEmpty {
          VStack(spacing: 8) {
            Image(systemName: "arrow.left.arrow.right")
              .font(.largeTitle)
              .foregroundStyle(.secondary)
            Text("No spending tracked yet")
              .font(.headline)
            Text("Tap + to log what you spend — each transaction counts against its category's planned amount.")
              .font(.footnote)
              .foregroundStyle(.secondary)
              .multilineTextAlignment(.center)
              .padding(.horizontal)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          List {
            ForEach(days, id: \.date) { day in
              Section(header: dayHeader(for: day)) {
                ForEach(day.items) { tx in
                  HStack {
                    VStack(alignment: .leading, spacing: 2) {
                      Text(tx.payee)
                        .font(.subheadline.bold())
                      Text(categoryName(for: tx))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                      if !tx.note.isEmpty {
                        Text(tx.note)
                          .font(.caption)
                          .foregroundStyle(.secondary)
                      }
                    }
                    Spacer()
                    Text(Money.string(cents: tx.amountCents))
                      .font(.subheadline)
                      .monospacedDigit()
                  }
                  .accessibilityLabel("\(tx.payee), \(categoryName(for: tx)), \(Money.string(cents: tx.amountCents))")
                }
              }
            }
          }
        }
      }
      .navigationTitle("Track")
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button { showingAdd = true } label: {
            Label("Add transaction", systemImage: "plus")
          }
        }
      }
      .sheet(isPresented: $showingAdd) {
        AddTransactionView(store: store)
      }
    }
  }

  private func dayHeader(for day: (date: Date, items: [BudgetTransaction])) -> some View {
    let calendar = Calendar.current
    let label: String
    if calendar.isDateInToday(day.date) {
      label = "Today"
    } else if calendar.isDateInYesterday(day.date) {
      label = "Yesterday"
    } else {
      label = day.date.formatted(.dateTime.weekday(.wide).month().day())
    }
    let total = day.items.reduce(0) { $0 + $1.amountCents }
    return HStack {
      Text(label)
      Spacer()
      Text(Money.string(cents: total))
        .monospacedDigit()
    }
  }
}

struct AddTransactionView: View {
  @ObservedObject var store: BudgetStore
  @Environment(\.dismiss) private var dismiss
  @State private var payee = ""
  @State private var amount = ""
  @State private var categoryID: UUID?
  @State private var date = Date()
  @State private var note = ""

  init(store: BudgetStore) { self.store = store }

  private var allCategories: [(group: String, category: BudgetCategory)] {
    store.month.groups.flatMap { group in
      group.categories.map { (group: group.name, category: $0) }
    }
  }

  private var amountCents: Int? {
    guard let cents = centsFromDollars(amount), cents > 0 else { return nil }
    return cents
  }

  private var isValid: Bool {
    !payee.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && amountCents != nil
  }

  /// Closed date range for the budget month ("YYYY-MM"), e.g. 2026-12-01
  /// through the last second of 2026-12-31. Nil when the key won't parse.
  private var monthRange: ClosedRange<Date>? {
    let parts = store.month.monthKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return nil }
    var comps = DateComponents()
    comps.year = parts[0]
    comps.month = parts[1]
    comps.day = 1
    let calendar = Calendar.current
    guard let start = calendar.date(from: comps),
      let next = calendar.date(byAdding: .month, value: 1, to: start)
    else { return nil }
    return start...(next.addingTimeInterval(-1))
  }

  var body: some View {
    NavigationStack {
      Form {
        Section("What did you spend?") {
          TextField("Payee", text: $payee)
          TextField("Amount", text: $amount)
            .decimalKeyboard()
        }
        Section("Category") {
          if allCategories.isEmpty {
            Text("No categories yet — the transaction will be unassigned until you add some.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            Picker("Category", selection: $categoryID) {
              Text("No category").tag(nil as UUID?)
              ForEach(allCategories, id: \.category.id) { entry in
                Text("\(entry.group) · \(entry.category.name)").tag(entry.category.id as UUID?)
              }
            }
          }
        }
        Section("When (\(monthTitle(store.month.monthKey)))") {
          if let range = monthRange {
            DatePicker("Date", selection: $date, in: range, displayedComponents: .date)
            Text("Only dates in \(monthTitle(store.month.monthKey)) count toward this plan.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            DatePicker("Date", selection: $date, displayedComponents: .date)
          }
        }
        Section("Note (optional)") {
          TextField("Note", text: $note)
        }
      }
      .navigationTitle("Add transaction")
      .onAppear {
        if categoryID == nil {
          categoryID = allCategories.first?.category.id
        }
        if let range = monthRange {
          date = min(max(date, range.lowerBound), range.upperBound)
        }
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            guard let cents = amountCents else { return }
            store.addTransaction(
              BudgetTransaction(
                date: date,
                payee: payee.trimmingCharacters(in: .whitespacesAndNewlines),
                categoryID: categoryID,
                amountCents: cents,
                note: note.trimmingCharacters(in: .whitespacesAndNewlines)
              ))
            dismiss()
          }
          .disabled(!isValid)
        }
      }
    }
  }
}
