import Foundation
import SwiftUI

// MARK: - Transaction entry sheets (plan 12 §2)
//
// One sheet for add + edit: type toggle (spending / income / transfer),
// amount, clamped date, payee autocomplete, last-used account default,
// budget-item picker (single, or multi-row split editor with remaining
// guidance + sum guard), transfer account pair, check field, notes, cleared
// toggle, and validation-first Save with inline errors (never a blocking
// alert; disabled Save explains itself via the first invalid caption).

/// Entry kind. Income arrives as positive amounts in income-group
/// categories (plan 05 semantics); transfers are account-pair moves that
/// never count as spending.
public enum EntryType: String, CaseIterable {
  case spending, income, transfer
}

/// One split row draft: a budget item + a dollars string. Pure for testing.
public struct SplitDraft: Equatable, Identifiable {
  public var id: UUID
  public var categoryID: UUID?
  public var amountText: String

  public init(id: UUID = UUID(), categoryID: UUID? = nil, amountText: String = "") {
    self.id = id
    self.categoryID = categoryID
    self.amountText = amountText
  }
}

/// Sum of valid split rows (invalid rows count 0 so the guard message shows
/// the gap honestly).
public func splitRowsTotal(_ rows: [SplitDraft]) -> Int {
  rows.reduce(0) { $0 + (centsFromDollars($1.amountText) ?? 0) }
}

/// First validation failure for the entry, or nil when savable. Pure —
/// covered by `TransactionEntryTests`.
public func entryValidation(
  type: EntryType,
  payee: String,
  amountCents: Int?,
  categoryID: UUID?,
  isIncomeCategory: Bool,
  transferFrom: UUID?,
  transferTo: UUID?,
  useSplits: Bool,
  splitRows: [SplitDraft]
) -> String? {
  if payee.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
    return "Enter a name."
  }
  guard let amountCents, amountCents > 0 else {
    return "Enter an amount greater than zero."
  }
  switch type {
  case .transfer:
    if transferFrom == nil || transferTo == nil {
      return "Choose both accounts."
    }
    if transferFrom == transferTo {
      return "Pick two different accounts."
    }
    return nil
  case .income:
    guard categoryID != nil else { return "Choose an income category." }
    if !isIncomeCategory { return "Income needs an income-group category." }
    return nil
  case .spending:
    if useSplits {
      if splitRows.count > 20 { return "Splits cap at 20 rows." }
      for row in splitRows {
        if row.categoryID == nil { return "Each split needs a budget item." }
        guard let cents = centsFromDollars(row.amountText), cents > 0 else {
          return "Each split needs an amount greater than zero."
        }
      }
      let total = splitRowsTotal(splitRows)
      if total != amountCents {
        return "Splits total \(Money.string(cents: total)) — needs \(Money.string(cents: amountCents))."
      }
      return nil
    }
    guard categoryID != nil else { return "Choose a budget item." }
    return nil
  }
}

/// Whether a category id lives in an income group. Pure for testing.
public func isIncomeCategoryID(_ id: UUID?, in month: BudgetMonth) -> Bool {
  guard let id else { return false }
  return month.groups.contains(where: { group in
    CategoryGroup.isIncomeGroupName(group.name)
      && group.categories.contains(where: { $0.id == id })
  })
}

/// Fixed transfer endpoints for the edit sheet (plan 12 review P1-2):
/// direction derives from the canonical signed pair — the positive leg
/// leaves the source account, the negative leg arrives into its own account.
/// Nil unless this is a transfer leg with both sides resolvable — the sheet
/// falls back to the live pickers (add flow) when nil. Covered by
/// `TransactionEntryTests`.
@MainActor
public func transferEditEndpoints(
  for tx: BudgetTransaction, in store: BudgetStore
) -> (from: String, to: String)? {
  guard tx.transferID != nil, let ownID = tx.accountID,
    let partnerID = tx.transferAccountID,
    let own = store.account(id: ownID)?.nickname,
    let partner = store.account(id: partnerID)?.nickname
  else { return nil }
  // Incoming leg (negative amount): money arrives from the partner account
  // into this leg's own account — reading it as own → partner would show the
  // direction backwards.
  if tx.amountCents < 0 { return (partner, own) }
  return (own, partner)
}

/// Add-or-edit sheet. Edit mode takes the stored row (transfer legs lock
/// type/accounts/category; splits stay editable with the sum guard).
public struct TransactionEntrySheet: View {
  @ObservedObject var store: BudgetStore
  public var existing: BudgetTransaction?
  @Environment(\.dismiss) private var dismiss

  @State private var type: EntryType = .spending
  @State private var typeLocked = false
  @State private var payee = ""
  @State private var payeeID: UUID?
  @State private var amount = ""
  @State private var categoryID: UUID?
  @State private var useSplits = false
  @State private var splitRows: [SplitDraft] = []
  @State private var accountID: UUID?
  @State private var toAccountID: UUID?
  @State private var date = Date()
  @State private var note = ""
  @State private var checkNumber = ""
  @State private var cleared = false

  public init(store: BudgetStore, existing: BudgetTransaction? = nil) {
    self.store = store
    self.existing = existing
  }

  private var isEdit: Bool { existing != nil }

  private var expenseCategories: [(group: String, category: BudgetCategory)] {
    store.month.groups.filter { !CategoryGroup.isIncomeGroupName($0.name) }.flatMap { group in
      group.categories.map { (group: group.name, category: $0) }
    }
  }

  private var incomeCategories: [BudgetCategory] {
    store.month.groups.filter { CategoryGroup.isIncomeGroupName($0.name) }.flatMap(\.categories)
  }

  private var amountCents: Int? {
    guard let cents = centsFromDollars(amount), cents > 0 else { return nil }
    return cents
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

  private var firstError: String? {
    entryValidation(
      type: type,
      payee: payee,
      amountCents: amountCents,
      categoryID: categoryID,
      isIncomeCategory: isIncomeCategoryID(categoryID, in: store.month),
      transferFrom: accountID,
      transferTo: toAccountID,
      useSplits: useSplits,
      splitRows: splitRows)
  }

  private var typeLabel: String {
    switch type {
    case .spending: return "What did you spend?"
    case .income: return "What did you receive?"
    case .transfer: return "What are you moving?"
    }
  }

  private var nameLabel: String {
    switch type {
    case .spending: return "Payee"
    case .income: return "Source"
    case .transfer: return "Memo"
    }
  }

  public var body: some View {
    NavigationStack {
      Form {
        if !typeLocked {
          Section("Type") {
            Picker("Type", selection: $type) {
              Text("Spending").tag(EntryType.spending)
              Text("Income").tag(EntryType.income)
              Text("Transfer").tag(EntryType.transfer)
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Entry type")
          }
        } else if type == .transfer {
          Section {
            Text("Transfer legs move together — accounts and category are fixed here.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        } else {
          Section {
            Text("Type is fixed on edits — trash and re-add to change it.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        Section(typeLabel) {
          PayeeAutocompleteField(
            store: store, text: $payee, payeeID: $payeeID, categoryID: $categoryID)
          TextField("Amount", text: $amount)
            .decimalKeyboard()
        }
        if type == .transfer {
          transferSection
        } else if type == .income {
          incomeCategorySection
        } else {
          categorySection
        }
        if type != .transfer {
          AccountPickerSection(store: store, accountID: $accountID)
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
        if type != .transfer {
          Section("Check (optional)") {
            TextField("Check number", text: $checkNumber)
              .neverAutocapitalize()
            Text("Paper checks only — leave blank otherwise. Leading zeros are kept.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
          Section("Status") {
            Toggle("Cleared", isOn: $cleared)
            Text("New entries arrive pending — flip this once confirmed against your statement.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        if isEdit, let existing, existing.transferID == nil,
          !existing.isOpeningBalance
        {
          Section {
            Button(role: .destructive) {
              store.trashTransaction(id: existing.id)
              dismiss()
            } label: {
              Label("Move to Trash", systemImage: "trash")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.red)
            .accessibilityHint("Moves this transaction to the trash; restore it later from Track → Trash")
          }
        }
        if let firstError {
          Section {
            Text(firstError)
              .font(.footnote)
              .foregroundStyle(.red)
              .accessibilityLabel("Cannot save yet: \(firstError)")
          }
        }
      }
      .navigationTitle(isEdit ? "Edit transaction" : (type == .transfer ? "Transfer" : "Add transaction"))
      .onAppear(perform: seed)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save", action: save)
            .disabled(firstError != nil)
        }
      }
    }
  }

  // MARK: Sections

  private var transferSection: some View {
    // On transfer edit the pair is fixed (the store mirrors descriptors
    // only): static text instead of live pickers (P1-2).
    if isEdit, typeLocked, let existing,
      let ends = transferEditEndpoints(for: existing, in: store)
    {
      return AnyView(
        Section("Accounts") {
          Text("From \(ends.from) → To \(ends.to) (fixed)")
            .foregroundStyle(.secondary)
          Text("To move different accounts, trash this transfer and add a new one.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        })
    }
    return AnyView(
      Section("Accounts") {
        Picker("From", selection: $accountID) {
          Text("Choose account").tag(nil as UUID?)
          ForEach(store.openAccounts) { account in
            Text(account.nickname).tag(account.id as UUID?)
          }
        }
        Picker("To", selection: $toAccountID) {
          Text("Choose account").tag(nil as UUID?)
          ForEach(store.openAccounts) { account in
            Text(account.nickname).tag(account.id as UUID?)
          }
        }
        if store.openAccounts.count < 2 {
          Text("Transfers need two open accounts.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      })
  }

  private var incomeCategorySection: some View {
    Section("Income category") {
      if incomeCategories.isEmpty {
        Text("No income categories yet — add one in the Budget tab first.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        Picker("Income category", selection: $categoryID) {
          ForEach(incomeCategories) { category in
            Text(category.name).tag(category.id as UUID?)
          }
        }
      }
    }
  }

  private var categorySection: some View {
    Section("Budget item") {
      if expenseCategories.isEmpty {
        Text("No categories yet — add some in the Budget tab first.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        Picker("Budget item", selection: useSplitsBinding) {
          Text("Single item").tag(false)
          Text("Split").tag(true)
        }
        .pickerStyle(.segmented)
        if !useSplits {
          Picker("Category", selection: $categoryID) {
            ForEach(expenseCategories, id: \.category.id) { entry in
              singleItemLabel(entry)
                .tag(entry.category.id as UUID?)
            }
          }
        } else {
          splitEditor
        }
      }
    }
  }

  /// Single/multi toggle that keeps state coherent: turning splits off
  /// keeps the picked category; turning on seeds one row from it.
  private var useSplitsBinding: Binding<Bool> {
    Binding(
      get: { useSplits },
      set: { on in
        useSplits = on
        if on, splitRows.isEmpty {
          splitRows = [SplitDraft(categoryID: categoryID)]
        }
      }
    )
  }

  private func singleItemLabel(
    _ entry: (group: String, category: BudgetCategory)
  ) -> some View {
    let remaining = entry.category.remaining
    return Text(
      remaining < 0
        ? "\(entry.group) · \(entry.category.name) (\(Money.string(cents: remaining)) left)"
        : "\(entry.group) · \(entry.category.name)"
    )
  }

  /// Split editor (plan 12 §2): per-row budget-item picker with remaining
  /// guidance + amount, running sum vs the total with the guard inline.
  private var splitEditor: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach($splitRows) { $row in
        VStack(alignment: .leading, spacing: 4) {
          Picker("Item", selection: $row.categoryID) {
            Text("Choose item").tag(nil as UUID?)
            ForEach(expenseCategories, id: \.category.id) { entry in
              singleItemLabel(entry)
                .tag(entry.category.id as UUID?)
            }
          }
          HStack {
            TextField("Amount", text: $row.amountText)
              .decimalKeyboard()
            Button {
              splitRows.removeAll(where: { $0.id == row.id })
            } label: {
              Image(systemName: "minus.circle")
                .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove split row")
          }
        }
        .padding(.vertical, 4)
        Divider()
      }
      Button {
        if splitRows.count < 20 {
          splitRows.append(SplitDraft())
        }
      } label: {
        Label("Add split row", systemImage: "plus.circle")
          .font(.footnote)
          .foregroundStyle(.green)
      }
      .buttonStyle(.plain)
      .disabled(splitRows.count >= 20)
      if let total = amountCents {
        let running = splitRowsTotal(splitRows)
        Text(
          running == total
            ? "Splits total \(Money.string(cents: running)) ✓"
            : "Splits total \(Money.string(cents: running)) — needs \(Money.string(cents: total))."
        )
        .font(.footnote)
        .monospacedDigit()
        .foregroundStyle(running == total ? .green : .orange)
      }
    }
  }

  // MARK: Seed + save

  private func seed() {
    if let existing {
      // Type is fixed on every edit (P1-1): switching to `.transfer` here
      // used to be silently discarded on save — trash and re-add instead.
      typeLocked = true
      if existing.transferID != nil {
        type = .transfer
        // Legs are account-fixed; the static pair text derives direction
        // from the signed amount (see `transferEditEndpoints`).
        accountID = existing.accountID
        toAccountID = existing.transferAccountID
      } else if isIncomeCategoryID(existing.categoryID, in: store.month) {
        type = .income
      } else {
        type = .spending
      }
      payee = existing.payee
      payeeID = existing.payeeID
      amount = dollarsText(cents: abs(existing.amountCents))
      categoryID = existing.categoryID
      if let splits = existing.splits, !splits.isEmpty {
        useSplits = true
        splitRows = splits.map {
          SplitDraft(categoryID: $0.categoryID, amountText: dollarsText(cents: $0.amountCents))
        }
      }
      accountID = existing.accountID
      date = existing.date
      note = existing.note
      checkNumber = existing.checkNumber ?? ""
      cleared = existing.cleared
    } else {
      if accountID == nil {
        accountID = store.defaultAccountID()
      }
      if let range = monthRange {
        date = min(max(date, range.lowerBound), range.upperBound)
      }
      cleared = false
    }
  }

  private func save() {
    guard firstError == nil, let cents = amountCents else { return }
    let trimmedPayee = payee.trimmingCharacters(in: .whitespacesAndNewlines)
    if isEdit, let original = existing {
      if original.transferID != nil {
        // Transfer legs: descriptors + date + magnitude only (the store
        // mirrors the partner; linkage and accounts stay fixed).
        var next = original
        next.date = date
        next.payee = trimmedPayee
        next.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        next.amountCents = original.amountCents < 0 ? -cents : cents
        next.cleared = cleared
        store.updateTransaction(next)
        dismiss()
        return
      }
      var next = original
      next.date = date
      next.payee = trimmedPayee
      if let pid = payeeID, store.payee(id: pid)?.name != trimmedPayee {
        next.payeeID = nil
      } else {
        next.payeeID = payeeID
      }
      next.accountID = accountID
      if type == .spending, useSplits {
        next.splits = splitRows.map { row in
          TransactionSplit(
            categoryID: row.categoryID,
            amountCents: centsFromDollars(row.amountText) ?? 0)
        }
        next.categoryID = nil
      } else {
        next.splits = nil
        next.categoryID = categoryID
      }
      next.amountCents = cents
      next.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
      next.checkNumber = BudgetTransaction.normalizeCheckNumber(checkNumber)
      next.cleared = cleared
      store.updateTransaction(next)
      dismiss()
      return
    }
    if type == .transfer {
      guard let from = accountID, let to = toAccountID else { return }
      if store.createTransfer(
        from: from, to: to, cents: cents, date: date, payee: trimmedPayee,
        note: note.trimmingCharacters(in: .whitespacesAndNewlines))
      {
        dismiss()
      }
      return
    }
    let linkedID: UUID? = payeeID.flatMap {
      store.payee(id: $0)?.name == trimmedPayee ? $0 : nil
    }
    let payeeDefault: UUID? = {
      if let pid = linkedID { return store.payee(id: pid)?.defaultCategoryID }
      return store.matchPayee(raw: trimmedPayee)?.defaultCategoryID
    }()
    let resolved = resolvedCategoryID(
      picked: categoryID, payeeDefault: payeeDefault, first: nil)
    store.addTransaction(
      BudgetTransaction(
        date: date,
        payee: trimmedPayee,
        categoryID: type == .spending && useSplits ? nil : resolved,
        amountCents: cents,
        note: note.trimmingCharacters(in: .whitespacesAndNewlines),
        checkNumber: BudgetTransaction.normalizeCheckNumber(checkNumber),
        cleared: cleared,
        payeeID: linkedID,
        accountID: accountID,
        splits: type == .spending && useSplits
          ? splitRows.map { row in
            TransactionSplit(
              categoryID: row.categoryID,
              amountCents: centsFromDollars(row.amountText) ?? 0)
          } : nil
      ))
    dismiss()
  }
}
