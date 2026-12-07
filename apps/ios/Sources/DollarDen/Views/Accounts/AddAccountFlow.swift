import Foundation
import SwiftUI

// MARK: - Guided add-account flow (plan 13 §2)
//
// Kind picker (Banking | Cash with a forgiving scope note) → details
// (banking subtype radio, institution, nickname with examples, starting
// balance with an explicit $0 default). Disabled-Next/Add until valid with
// inline guidance. Cash hides the institution field.

/// Two-step flow: kind first, then details. One sheet, step state local.
public struct AddAccountFlow: View {
  @ObservedObject var store: BudgetStore
  @Environment(\.dismiss) private var dismiss
  @State private var step = 0
  @State private var kind: AccountKind = .banking
  @State private var subtype: BankingSubtype = .checking
  @State private var institution = ""
  @State private var nickname = ""
  @State private var balanceText = ""

  public init(store: BudgetStore) {
    self.store = store
  }

  private var trimmedNickname: String {
    nickname.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var balanceCents: Int? {
    let t = balanceText.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { return 0 }
    return centsFromDollars(t, signed: true)
  }

  private var nicknameError: String? {
    if trimmedNickname.isEmpty { return nil }
    if store.openAccounts.contains(where: { $0.nickname == trimmedNickname })
      || store.closedAccounts.contains(where: { $0.nickname == trimmedNickname })
    {
      return "You already have an account with that nickname — pick another so lists stay readable."
    }
    return nil
  }

  private var canContinue: Bool {
    !trimmedNickname.isEmpty && nicknameError == nil && balanceCents != nil
  }

  public var body: some View {
    NavigationStack {
      Group {
        if step == 0 {
          kindStep
        } else {
          detailsStep
        }
      }
      .navigationTitle(step == 0 ? "Add account" : "Account details")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          if step == 0 {
            Button("Next") { step = 1 }
          } else {
            Button("Add") {
              guard canContinue else { return }
              let id = store.addAccount(
                kind: kind,
                subtype: kind == .banking ? subtype : nil,
                institutionName: kind == .banking
                  ? institution.trimmingCharacters(in: .whitespacesAndNewlines) : "",
                nickname: trimmedNickname,
                startingBalance: balanceCents ?? 0)
              if id != nil { dismiss() }
            }
            .disabled(!canContinue)
          }
        }
      }
    }
  }

  private var kindStep: some View {
    Form {
      Section("Where is this money?") {
        Picker("Kind", selection: $kind) {
          Text("Banking").tag(AccountKind.banking)
          Text("Cash").tag(AccountKind.cash)
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("Account kind")
      }
      Section {
        Text(
          kind == .banking
            ? "Checking, savings, money market — any bank account you track by hand."
            : "Physical cash — an envelope, a wallet, a safe. No bank involved, no institution name needed."
        )
        .font(.footnote)
        .foregroundStyle(.secondary)
      }
    }
  }

  private var detailsStep: some View {
    Form {
      if kind == .banking {
        Section("Account type") {
          ForEach(BankingSubtype.allCases, id: \.self) { option in
            Button {
              subtype = option
            } label: {
              HStack {
                Text(subtypeLabel(option))
                  .foregroundStyle(.primary)
                Spacer()
                if subtype == option {
                  Image(systemName: "checkmark")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel("Selected")
                }
              }
              .padding(.vertical, 4)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(subtypeLabel(option))\(subtype == option ? ", selected" : "")")
          }
        }
        Section("Bank") {
          TextField("Institution (e.g. First Bank)", text: $institution)
            .accessibilityLabel("Institution")
        }
      }
      Section("Nickname") {
        TextField("e.g. Joint checking", text: $nickname)
          .accessibilityLabel("Nickname")
        if let nicknameError {
          Text(nicknameError)
            .font(.footnote)
            .foregroundStyle(.orange)
        } else {
          Text("Shown everywhere — pick something you recognize at a glance.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      Section("Starting balance") {
        TextField("$0.00", text: $balanceText)
          .decimalKeyboard()
          .monospacedDigit()
          .accessibilityLabel("Starting balance")
        if balanceCents == nil {
          Text("That amount didn't parse — try like 1250.00. Negative is fine for overdrawn accounts.")
            .font(.footnote)
            .foregroundStyle(.red)
        } else {
          Text("Defaults to $0 — enter what the account holds right now.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      if !canContinue {
        Section {
          Text(missingGuidance)
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
    }
  }

  private var missingGuidance: String {
    if trimmedNickname.isEmpty { return "Give the account a nickname to continue." }
    if nicknameError != nil { return "Pick a unique nickname to continue." }
    if balanceCents == nil { return "Fix the starting balance to continue." }
    return "Fill in the details above to continue."
  }

  private func subtypeLabel(_ subtype: BankingSubtype) -> String {
    switch subtype {
    case .checking: return "Checking"
    case .savings: return "Savings"
    case .moneyMarket: return "Money Market"
    case .other: return "Other"
    }
  }
}
