import Foundation
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

// MARK: - Budget structure sheets (plan 11 §4.2–4.3)
//
// Add/rename/move/delete for groups and categories, plus the budget-item
// detail sheet (On hand hero, activity, footer). All writes go through
// the plan-11 store CRUD (offline-first + `.structure` envelope); delete
// undo is view-level state restored via the store's restore APIs.

/// Lightweight haptic helper (plan 11 §4.4): success on cover, light on
/// destructive confirms. No-ops off-iOS (macOS previews/tests).
public enum BudgetHaptics {
  public static func success() {
    #if canImport(UIKit)
      UINotificationFeedbackGenerator().notificationOccurred(.success)
    #endif
  }

  public static func light() {
    #if canImport(UIKit)
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
    #endif
  }
}

// MARK: Add group

public struct AddGroupSheet: View {
  @ObservedObject var store: BudgetStore
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""

  public init(store: BudgetStore) {
    self.store = store
  }

  private var trimmed: String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Generic adders stay out of the Income group (its categories back
  /// paycheck expectations via the Add-income flow).
  private var targetGroups: [CategoryGroup] {
    store.month.groups.filter { !$0.isIncomeGroup }
  }

  private var error: String? {
    if trimmed.isEmpty { return nil }
    if CategoryGroup.isIncomeGroupName(trimmed),
      store.month.groups.contains(where: \.isIncomeGroup)
    {
      return "There is already an Income group — add your category there instead."
    }
    return nil
  }

  public var body: some View {
    NavigationStack {
      Form {
        Section("Group name") {
          TextField("e.g. Giving", text: $name)
            .accessibilityLabel("Group name")
          if let error {
            Text(error)
              .font(.footnote)
              .foregroundStyle(.red)
          }
        }
        Section {
          Text("Groups organize your plan — add categories inside each group next.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Add group")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Add") {
            if store.addGroup(name: trimmed) != nil {
              BudgetHaptics.light()
              dismiss()
            }
          }
          .disabled(trimmed.isEmpty || error != nil)
        }
      }
    }
  }
}

// MARK: Add category

public struct AddCategorySheet: View {
  @ObservedObject var store: BudgetStore
  public var initialGroupID: UUID?
  @Environment(\.dismiss) private var dismiss
  @State private var groupID: UUID?
  @State private var name = ""
  @State private var plannedText = ""

  public init(store: BudgetStore, initialGroupID: UUID? = nil) {
    self.store = store
    self.initialGroupID = initialGroupID
    self._groupID = State(initialValue: initialGroupID)
  }

  private var trimmed: String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Generic adders stay out of the Income group (its categories back
  /// paycheck expectations via the Add-income flow).
  private var targetGroups: [CategoryGroup] {
    store.month.groups.filter { !$0.isIncomeGroup }
  }

  private var plannedCents: Int? {
    let t = plannedText.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { return 0 }
    return centsFromDollars(t)
  }

  public var body: some View {
    NavigationStack {
      Form {
        Section("Group") {
          if targetGroups.isEmpty {
            Text("No groups yet — add a group first.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            Picker("Group", selection: $groupID) {
              Text("Choose a group").tag(nil as UUID?)
              ForEach(targetGroups) { group in
                Text(group.name).tag(group.id as UUID?)
              }
            }
          }
        }
        Section("Category") {
          TextField("e.g. Groceries", text: $name)
            .accessibilityLabel("Category name")
          MoneyField(
            label: "Planned amount", text: $plannedText, allowZero: true)
        }
      }
      .navigationTitle("Add category")
      .onAppear {
        if groupID == nil {
          let fallback = targetGroups.first(where: { $0.id == initialGroupID })
            ?? targetGroups.first
          groupID = fallback?.id
        }
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Add") {
            guard let groupID, !trimmed.isEmpty else { return }
            if store.addCategory(
              groupID: groupID, name: trimmed, planned: plannedCents ?? 0) != nil
            {
              BudgetHaptics.light()
              dismiss()
            }
          }
          .disabled(groupID == nil || trimmed.isEmpty || plannedCents == nil)
        }
      }
    }
  }
}

// MARK: Rename (group, category, or institution). `allowBlank` clears to
// "" (institution); names stay non-blank by default. `validate` surfaces an
// inline error for names the store would silently refuse (e.g. renaming
// toward "Income" while another income group exists) — Save stays off
// instead of no-op'ing on tap.
public struct RenameSheet: View {
  public var title: String
  public var initialName: String
  public var allowBlank: Bool
  public var onSave: (String) -> Void
  public var validate: ((String) -> String?)?
  @Environment(\.dismiss) private var dismiss
  @State private var name: String

  public init(
    title: String, initialName: String, allowBlank: Bool = false,
    onSave: @escaping (String) -> Void,
    validate: ((String) -> String?)? = nil
  ) {
    self.title = title
    self.initialName = initialName
    self.allowBlank = allowBlank
    self.onSave = onSave
    self.validate = validate
    self._name = State(initialValue: initialName)
  }

  private var trimmed: String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var validationError: String? {
    validate?(trimmed)
  }

  public var body: some View {
    NavigationStack {
      Form {
        Section("Name") {
          TextField("Name", text: $name)
            .accessibilityLabel(title)
          if let validationError {
            Text(validationError)
              .font(.footnote)
              .foregroundStyle(.red)
          }
        }
      }
      .navigationTitle(title)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            if trimmed != initialName || (allowBlank && trimmed.isEmpty) {
              onSave(trimmed)
            }
            dismiss()
          }
          .disabled(
            !allowBlank && trimmed.isEmpty || validationError != nil)
        }
      }
    }
  }
}

// MARK: Budget-item detail

/// Budget-item detail sheet (plan 11 §2): On hand hero, spent-of-planned,
/// due-date chip for funds, fund toggle entry, activity this month
/// (actuals, incl. split children) with a spent footer, and manage actions
/// (rename, hide/unhide, delete with confirm).
public struct BudgetItemDetailSheet: View {
  @ObservedObject var store: BudgetStore
  public var categoryID: UUID
  public var onDelete: ((BudgetCategory) -> Void)?
  @Environment(\.dismiss) private var dismiss
  @State private var renaming = false
  @State private var confirmingDelete = false
  @State private var showFundDetails = false

  public init(
    store: BudgetStore, categoryID: UUID,
    onDelete: ((BudgetCategory) -> Void)? = nil
  ) {
    self.store = store
    self.categoryID = categoryID
    self.onDelete = onDelete
  }

  private var category: BudgetCategory? {
    store.month.groups.flatMap(\.categories).first(where: { $0.id == categoryID })
  }

  private var groupName: String? {
    store.month.groups.first(where: { group in
      group.categories.contains(where: { $0.id == categoryID })
    })?.name
  }

  private var activity: [BudgetTransaction] {
    store.transactions.filter { tx in
      guard tx.deletedAt == nil, !tx.isOpeningBalance, tx.transferID == nil else {
        return false
      }
      if tx.categoryID == categoryID { return true }
      return tx.splits?.contains(where: { $0.categoryID == categoryID }) == true
    }.sorted(by: { $0.date > $1.date })
  }

  /// Trashed (restorable) rows referencing this category. The Activity list
  /// shows live rows only while the footer (`spent`) stays historical — so
  /// when live activity is empty but trashed rows exist, say so instead of
  /// claiming nothing happened.
  private var trashedActivityCount: Int {
    store.trashedTransactions.filter { tx in
      if tx.categoryID == categoryID { return true }
      return tx.splits?.contains(where: { $0.categoryID == categoryID }) == true
    }.count
  }

  private func activityAmount(_ tx: BudgetTransaction) -> Int {
    if let splits = tx.splits, !splits.isEmpty {
      return splits.filter { $0.categoryID == categoryID }.reduce(0) {
        $0 + $1.amountCents
      }
    }
    return tx.amountCents
  }

  public var body: some View {
    NavigationStack {
      Group {
        if let category {
          detailForm(category)
        } else {
          Text("This budget item no longer exists.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle(category?.name ?? "Budget item")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Done") { dismiss() }
        }
      }
      .sheet(isPresented: $renaming) {
        if let category {
          RenameSheet(title: "Rename category", initialName: category.name) { newName in
            store.renameCategory(id: category.id, name: newName)
          }
        }
      }
      .sheet(isPresented: $showFundDetails) {
        FundDetailsSheet(store: store, categoryID: categoryID)
      }
      .confirmationDialog(
        "Delete this category?",
        isPresented: $confirmingDelete,
        titleVisibility: .visible
      ) {
        Button("Delete category", role: .destructive) {
          if let category {
            BudgetHaptics.light()
            onDelete?(category)
            store.deleteCategory(id: category.id)
            dismiss()
          }
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text(
          "Planned money for this category returns to Ready to place. Past transactions keep their history."
        )
      }
    }
  }

  private func detailForm(_ category: BudgetCategory) -> some View {
    let progress =
      category.planned > 0
      ? Double(category.spent) / Double(category.planned) : 0
    let fund = store.fundState(for: category.id)
    return Form {
      Section {
        VStack(alignment: .leading, spacing: 4) {
          Text("Remaining")
            .font(.caption)
            .foregroundStyle(.secondary)
          Text(Money.string(cents: category.remaining))
            .font(.largeTitle.bold())
            .monospacedDigit()
            .foregroundStyle(category.isOverspent ? .red : .primary)
          Text(
            "\(Money.string(cents: category.spent)) spent of \(Money.string(cents: category.planned)) planned"
          )
          .font(.footnote)
          .monospacedDigit()
          .foregroundStyle(.secondary)
          BudgetProgressBar(
            progress: progress,
            tint: category.isOverspent ? .red : .green
          )
          .accessibilityLabel(
            "Spent \(Money.string(cents: category.spent)) of \(Money.string(cents: category.planned)) planned"
          )
        }
        .padding(.vertical, 4)
      }
      if let groupName {
        Section("Group") {
          HStack {
            Label("Group", systemImage: "folder")
            Spacer()
            Text(groupName)
              .foregroundStyle(.secondary)
          }
        }
      }
      if let fund, fund.isAlive {
        Section("Fund") {
          HStack {
            Label("Current vs Target", systemImage: "star.circle")
            Spacer()
            Text(
              "\(Money.string(cents: category.remaining)) of \(fund.targetAmount.map { Money.string(cents: $0) } ?? "no target")"
            )
            .monospacedDigit()
            .foregroundStyle(.secondary)
          }
          if let due = fund.dueDate {
            HStack {
              Label("Due", systemImage: "calendar")
              Spacer()
              Text(due.formatted(.dateTime.month(.abbreviated).day().year()))
                .foregroundStyle(.secondary)
            }
          }
          Button("Fund details") { showFundDetails = true }
            .foregroundStyle(.green)
            .buttonStyle(.plain)
        }
      } else {
        Section("Fund") {
          Button("Make this a fund") { showFundDetails = true }
            .foregroundStyle(.green)
            .buttonStyle(.plain)
          Text("Funds track Current vs Target for saving goals.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      Section("Activity This Month") {
        if activity.isEmpty {
          if trashedActivityCount > 0 {
            Text("Only trashed rows mention this category — restore them from Trash to see them here. The spent total below still counts their history.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            Text("No spending yet — transactions in this category appear here.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        } else {
          ForEach(activity) { tx in
            HStack {
              VStack(alignment: .leading, spacing: 1) {
                Text(tx.payee)
                  .font(.subheadline)
                Text(tx.date.formatted(.dateTime.month(.abbreviated).day()))
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              Spacer()
              Text(Money.string(cents: activityAmount(tx)))
                .font(.subheadline)
                .monospacedDigit()
            }
            .accessibilityLabel(
              "\(tx.payee), \(Money.string(cents: activityAmount(tx)))")
          }
        }
      }
      Section {
        HStack {
          Text("Spent total")
            .font(.subheadline.bold())
          Spacer()
          Text(Money.string(cents: category.spent))
            .font(.subheadline.bold())
            .monospacedDigit()
            .foregroundStyle(category.isOverspent ? .red : .primary)
        }
        .accessibilityLabel(
          "Spent total, \(Money.string(cents: category.spent))")
      }
      Section("Manage") {
        if store.isClosed {
          Label("This month is locked — reopen it to rename, hide, or delete.", systemImage: "lock.fill")
            .font(.footnote)
            .foregroundStyle(.secondary)
        } else {
          Button("Rename") { renaming = true }
            .buttonStyle(.plain)
          Button(category.isHidden ? "Unhide" : "Hide") {
            store.setCategoryHidden(id: category.id, hidden: !category.isHidden)
          }
          .buttonStyle(.plain)
          if category.isHidden {
            Text("Hidden categories stay in totals and appear in a Hidden section.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            Text(
              "Hiding warns but allows a nonzero balance — the row moves to a Hidden section."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
          }
          Button("Delete", role: .destructive) { confirmingDelete = true }
            .buttonStyle(.plain)
        }
      }
    }
  }
}
