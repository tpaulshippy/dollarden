import SwiftUI

/// Track spending: the month's transactions grouped by day, with a full
/// add-transaction sheet (payee + amount + category + date).
public struct TransactionsView: View {
  @ObservedObject var store: BudgetStore
  @State private var showingAdd = false
  @State private var searchText = ""
  @State private var editingTransaction: BudgetTransaction?

  public init(store: BudgetStore) { self.store = store }

  private var visibleTransactions: [BudgetTransaction] {
    let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return store.transactions }
    return store.transactions.filter { $0.matchesSearch(q) }
  }

  private var days: [(date: Date, items: [BudgetTransaction])] {
    let calendar = Calendar.current
    let grouped = Dictionary(grouping: visibleTransactions) { tx in
      calendar.startOfDay(for: tx.date)
    }
    return grouped
      .map { (date: $0.key, items: $0.value.sorted(by: { $0.date > $1.date })) }
      .sorted(by: { $0.date > $1.date })
  }

  private var isSearching: Bool {
    !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        } else if days.isEmpty {
          VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
              .font(.largeTitle)
              .foregroundStyle(.secondary)
            Text("No matches")
              .font(.headline)
            Text("No transactions match “\(searchText)” — payee, notes, and check numbers are searched.")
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
                  Button { editingTransaction = tx } label: {
                    HStack {
                      VStack(alignment: .leading, spacing: 2) {
                        Text(tx.payee)
                          .font(.subheadline.bold())
                        Text(categoryName(for: tx))
                          .font(.caption)
                          .foregroundStyle(.secondary)
                        if let check = tx.checkNumber {
                          Text("Check \(check)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        }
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
                  }
                  .buttonStyle(.plain)
                  .accessibilityLabel("\(tx.payee), \(categoryName(for: tx)), \(Money.string(cents: tx.amountCents))")
                  .accessibilityHint("Edit transaction")
                }
              }
            }
          }
        }
      }
      // Search stays attached at the top level (not on the List branch), so
      // the field remains editable on the "No matches" screen too.
      .searchable(text: $searchText, prompt: "Payee, note, or check number")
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
      .sheet(item: $editingTransaction) { tx in
        EditTransactionView(store: store, transaction: tx)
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
  @State private var checkNumber = ""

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
        Section("Check (optional)") {
          TextField("Check number", text: $checkNumber)
            .neverAutocapitalize()
          Text("Paper checks only — leave blank otherwise. Leading zeros are kept.")
            .font(.footnote)
            .foregroundStyle(.secondary)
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
                note: note.trimmingCharacters(in: .whitespacesAndNewlines),
                checkNumber: BudgetTransaction.normalizeCheckNumber(checkNumber)
              ))
            dismiss()
          }
          .disabled(!isValid)
        }
      }
    }
  }
}

/// Edit sheet for an existing transaction (plan 01: payee/amount/category/
/// date/note plus the check-number field). Saves via
/// `BudgetStore.updateTransaction`, which re-folds category `spent` and
/// enqueues the full row for blind sync.
struct EditTransactionView: View {
  @ObservedObject var store: BudgetStore
  let transactionID: UUID
  @Environment(\.dismiss) private var dismiss
  @State private var payee: String
  @State private var amount: String
  @State private var categoryID: UUID?
  @State private var date: Date
  @State private var note: String
  @State private var checkNumber: String

  init(store: BudgetStore, transaction: BudgetTransaction) {
    self.store = store
    self.transactionID = transaction.id
    _payee = State(initialValue: transaction.payee)
    _amount = State(initialValue: dollarsText(cents: transaction.amountCents))
    _categoryID = State(initialValue: transaction.categoryID)
    _date = State(initialValue: transaction.date)
    _note = State(initialValue: transaction.note)
    _checkNumber = State(initialValue: transaction.checkNumber ?? "")
  }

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
          } else {
            DatePicker("Date", selection: $date, displayedComponents: .date)
          }
        }
        Section("Note (optional)") {
          TextField("Note", text: $note)
        }
        Section("Check (optional)") {
          TextField("Check number", text: $checkNumber)
            .neverAutocapitalize()
          Text("Paper checks only — leave blank otherwise. Leading zeros are kept.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Edit transaction")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            guard let cents = amountCents else { return }
            guard let original = store.transactions.first(where: { $0.id == transactionID })
            else { return }
            var next = original
            next.date = date
            next.payee = payee.trimmingCharacters(in: .whitespacesAndNewlines)
            next.categoryID = categoryID
            next.amountCents = cents
            next.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
            next.checkNumber = BudgetTransaction.normalizeCheckNumber(checkNumber)
            store.updateTransaction(next)
            dismiss()
          }
          .disabled(!isValid)
        }
      }
    }
  }
}
