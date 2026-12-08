import Foundation
import SwiftUI

// MARK: - Bulk select + bulk bar (plan 12 §2, plan 09 bulk contract)
//
// Select mode over the query list: capped multi-select (200, matching the
// store's chunked writes), one-tap bulk bar (trash/restore, clear/unclear,
// recategorize, reassign), and view-level undo via `BulkUndo`. Chunked
// writes + one snapshot write total per bulk call happen in the store; the UI never
// blocks.

/// Bottom bulk bar: count + actions. Category/account picks open list
/// sheets (long lists don't fit menus or dialogs); destructive deletes
/// confirm inline in the sheet.
public struct BulkBar: View {
  @ObservedObject public var store: BudgetStore
  public var selection: BulkSelection
  public var trashScope: Bool
  public var onDelete: () -> Void
  public var onRestore: () -> Void
  public var onClear: (Bool) -> Void
  public var onRecategorize: (UUID?) -> Void
  public var onReassign: (UUID?) -> Void

  @State private var pickingCategory = false
  @State private var pickingAccount = false

  public init(
    store: BudgetStore, selection: BulkSelection, trashScope: Bool = false,
    onDelete: @escaping () -> Void = {}, onRestore: @escaping () -> Void = {},
    onClear: @escaping (Bool) -> Void = { _ in },
    onRecategorize: @escaping (UUID?) -> Void = { _ in },
    onReassign: @escaping (UUID?) -> Void = { _ in }
  ) {
    self.store = store
    self.selection = selection
    self.trashScope = trashScope
    self.onDelete = onDelete
    self.onRestore = onRestore
    self.onClear = onClear
    self.onRecategorize = onRecategorize
    self.onReassign = onReassign
  }

  public var body: some View {
    VStack(spacing: 4) {
      if selection.isFull {
        Text("Selection capped at 200 — narrow the list to pick more.")
          .font(.caption)
          .foregroundStyle(.orange)
          .accessibilityLabel("Selection capped at 200 transactions")
      }
      HStack(spacing: 16) {
        if trashScope {
          bulkButton("Restore", system: "arrow.uturn.backward", action: onRestore)
        } else {
          bulkButton("Clear", system: "checkmark.circle") { onClear(true) }
          bulkButton("Unclear", system: "circle") { onClear(false) }
          bulkButton("Item", system: "tag") { pickingCategory = true }
          bulkButton("Account", system: "banknote") { pickingAccount = true }
          bulkButton("Trash", system: "trash", role: .destructive, action: onDelete)
        }
      }
      .disabled(selection.isEmpty)
      Text("\(selection.count) selected")
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }
    .padding(.vertical, 10)
    .padding(.horizontal)
    .background(.bar)
    .sheet(isPresented: $pickingCategory) {
      BulkCategoryPicker(store: store) { onRecategorize($0) }
    }
    .sheet(isPresented: $pickingAccount) {
      BulkAccountPicker(store: store) { onReassign($0) }
    }
  }
}

  /// Labeled icon button with a visible caption (icon-only bars are
  /// VoiceOver-hostile; the caption keeps the action obvious one-handed).
  private func bulkButton(
    _ title: String, system: String,
    role: ButtonRole? = nil, action: @escaping () -> Void
  ) -> some View {
    Button(role: role, action: action) {
      VStack(spacing: 2) {
        Image(systemName: system)
          .font(.title3)
        Text(title)
          .font(.caption2.bold())
      }
      .frame(minWidth: 52)
      .padding(.vertical, 4)
    }
    .buttonStyle(.plain)
    .foregroundStyle(role == .destructive ? .red : .blue)
    .accessibilityLabel(title)
  }

/// Undo banner for the last bulk op (plan 08 phase 4 contract): restores
/// exactly the rows the op moved.
public struct BulkUndoBanner: View {
  public var appliedCount: Int
  public var onUndo: () -> Void
  public var onDismiss: () -> Void

  public init(appliedCount: Int, onUndo: @escaping () -> Void, onDismiss: @escaping () -> Void) {
    self.appliedCount = appliedCount
    self.onUndo = onUndo
    self.onDismiss = onDismiss
  }

  public var body: some View {
    HStack {
      Text("\(appliedCount) transaction\(appliedCount == 1 ? "" : "s") updated")
        .font(.footnote)
      Spacer()
      Button("Undo", action: onUndo)
        .font(.footnote.bold())
      Button {
        onDismiss()
      } label: {
        Image(systemName: "xmark")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Dismiss")
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(appliedCount) transactions updated. Undo available.")
  }
}

// MARK: Pickers (sheet lists backed by the live month)

public struct BulkCategoryPicker: View {
  @ObservedObject var store: BudgetStore
  var onPick: (UUID?) -> Void
  @Environment(\.dismiss) private var dismiss

  public init(store: BudgetStore, onPick: @escaping (UUID?) -> Void) {
    self.store = store
    self.onPick = onPick
  }

  public var body: some View {
    NavigationStack {
      List {
        Button("No category") {
          onPick(nil)
          dismiss()
        }
        ForEach(store.month.groups) { group in
          Section(group.name) {
            ForEach(group.categories) { category in
              Button(
                "\(category.name) (\(Money.string(cents: category.remaining)) left)"
              ) {
                onPick(category.id)
                dismiss()
              }
            }
          }
        }
      }
      .navigationTitle("Move to budget item")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
      }
    }
  }
}

public struct BulkAccountPicker: View {
  @ObservedObject var store: BudgetStore
  var onPick: (UUID?) -> Void
  @Environment(\.dismiss) private var dismiss

  public init(store: BudgetStore, onPick: @escaping (UUID?) -> Void) {
    self.store = store
    self.onPick = onPick
  }

  public var body: some View {
    NavigationStack {
      List {
        Button("No account") {
          onPick(nil)
          dismiss()
        }
        ForEach(store.openAccounts) { account in
          Button(account.nickname) {
            onPick(account.id)
            dismiss()
          }
        }
      }
      .navigationTitle("Move to account")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
      }
    }
  }
}
