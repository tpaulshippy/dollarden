import Foundation
import SwiftUI

// MARK: - Accounts tab (plan 13)
//
// Owns money locations: manual account list, guided add flow, account
// detail, close/reopen/delete, and the fund-to-account balancer. Balances
// are always derived (starting + Σ signed transactions) and labeled as
// such — the UI never shows a stored balance that could drift.

/// Accounts tab root: unassigned-fund banner, open account cards, closed
/// section, and the full balancer. ScrollView + cards (renderer-safe).
///
/// Sheet-dismissal contract (plan 13 review P1-1/P2-9): this view owns the
/// `detailAccountID` routing id and every `.sheet` here hangs off a single
/// presenter (the root content). The detail sheet only clears by nil-ing the
/// id — the detail's Done/delete paths report back via `onDismissDetail`,
/// which does exactly that, so a dismissed id never lingers as a zombie that
/// blocks re-presenting the same account. `showingAdd` is the only boolean
/// sheet and never fires alongside the detail sheet.
public struct AccountListView: View {
  @ObservedObject var store: BudgetStore
  @State private var showingAdd = false
  @State private var detailAccountID: UUID?
  @State private var collapsedClosed = true

  public init(store: BudgetStore) {
    self.store = store
  }

  private var open: [Account] { store.openAccounts }
  private var closed: [Account] { store.closedAccounts }
  private var unassigned: [(category: BudgetCategory, state: FundState)] {
    store.unassignedFunds
  }

  public var body: some View {
    NavigationStack {
      listContent
        .navigationTitle("Accounts")
        .toolbar {
          ToolbarItem(placement: .primaryAction) {
            Button { showingAdd = true } label: {
              Label("Add account", systemImage: "plus")
            }
            .accessibilityLabel("Add account")
          }
        }
        .sheet(isPresented: $showingAdd) {
          AddAccountFlow(store: store)
        }
        .sheet(item: $detailAccountID) { id in
          NavigationStack {
            AccountDetailView(store: store, accountID: id) {
              detailAccountID = nil
            }
          }
        }
    }
  }

  /// List content without navigation chrome, for the screenshot harness
  /// (same `ImageRenderer`-vs-`NavigationStack` reason as the Budget home).
  /// Public for the harness only.
  public var listContent: some View {
    ScrollView {
      listStack
    }
  }

  /// The accounts column without scrolling chrome, for the harness
  /// renderer (`ImageRenderer` cannot host `ScrollView` either).
  public var listStack: some View {
    VStack(spacing: 16) {
      if !unassigned.isEmpty {
        balancerWorklistBanner
      }
      if open.isEmpty && closed.isEmpty {
        emptyAccountsCard
      } else {
        ForEach(open) { account in
          Button { detailAccountID = account.id } label: {
            AccountCard(store: store, account: account)
          }
          .buttonStyle(.plain)
          .accessibilityHint("Show details for \(account.nickname)")
        }
        if !closed.isEmpty {
          closedSection
        }
      }
      balancerSection
    }
    .padding()
  }

  // MARK: Cards + sections

  private var emptyAccountsCard: some View {
    VStack(spacing: 10) {
      Image(systemName: "banknote")
        .font(.largeTitle)
        .foregroundStyle(.secondary)
      Text("Track where your money lives")
        .font(.headline)
      Text("Add your checking, savings, or cash — balances derive from your starting amount plus every transaction.")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      Button {
        showingAdd = true
      } label: {
        Label("Add account", systemImage: "plus.circle")
      }
      .font(.footnote.bold())
      .foregroundStyle(.green)
      .buttonStyle(.plain)
      .padding(.top, 4)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 24)
    .padding(.horizontal)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
  }

  private var closedSection: some View {
    VStack(alignment: .leading, spacing: 0) {
      Button {
        collapsedClosed.toggle()
      } label: {
        HStack {
          Image(systemName: collapsedClosed ? "chevron.right" : "chevron.down")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(width: 16)
          Text("Closed (\(closed.count))")
            .font(.subheadline)
            .foregroundStyle(.secondary)
          Spacer()
        }
        .padding()
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(
        "\(collapsedClosed ? "Expand" : "Collapse") closed accounts, \(closed.count)")
      if !collapsedClosed {
        Divider().padding(.horizontal)
        ForEach(closed) { account in
          Button { detailAccountID = account.id } label: {
            AccountCard(store: store, account: account)
              .padding(.horizontal)
              .padding(.vertical, 4)
          }
          .buttonStyle(.plain)
        }
      }
    }
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.08))
    )
  }

  /// Step-1 worklist banner (plan 13 §2): names every unassigned fund.
  private var balancerWorklistBanner: some View {
    VStack(alignment: .leading, spacing: 4) {
      Label(
        "\(unassigned.count) fund\(unassigned.count == 1 ? "" : "s") left to assign",
        systemImage: "tray.and.arrow.down"
      )
      .font(.subheadline.bold())
      .foregroundStyle(.orange)
      Text(
        "Each fund should represent real money saved in bank accounts — assign each fund to the account where it's located! (\(unassigned.map(\.category.name).joined(separator: ", ")))"
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.orange.opacity(0.12))
    )
    .accessibilityLabel(
      "\(unassigned.count) funds left to assign: \(unassigned.map(\.category.name).joined(separator: ", "))")
  }

  /// Full balancer (plan 13 §2): per-account Difference cards with
  /// over/under copy, Total Funds Balance breakdowns with unassign +
  /// jump-to-fund, and the balanced success state (the release gate).
  @ViewBuilder
  private var balancerSection: some View {
    if !store.liveFunds.isEmpty {
      let accounts = store.balancerAccounts
      let allBalanced =
        unassigned.isEmpty
        && accounts.allSatisfy { store.difference(accountID: $0.id) == 0 }
      VStack(alignment: .leading, spacing: 12) {
        if allBalanced {
          Label(
            "Balanced — every fund has a home and every account reconciles.",
            systemImage: "checkmark.circle"
          )
          .font(.footnote)
          .foregroundStyle(.green)
          .accessibilityLabel("Balanced. Every fund has a home and every account reconciles.")
        } else if unassigned.isEmpty {
          Label(
            "Every fund has a home — now match the account balances below.",
            systemImage: "info.circle"
          )
          .font(.footnote)
          .foregroundStyle(.secondary)
        }
        ForEach(accounts) { account in
          AccountDifferenceCard(store: store, account: account)
        }
      }
      .padding()
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color.secondary.opacity(0.12))
      )
      .accessibilityLabel("Fund balancer")
    }
  }
}

/// Per-account card: icon, nickname, manual badge, derived balance, and —
/// when the account holds funds — its assigned total. Closed rows badge.
public struct AccountCard: View {
  @ObservedObject var store: BudgetStore
  public var account: Account

  public init(store: BudgetStore, account: Account) {
    self.store = store
    self.account = account
  }

  private var balance: Int { store.currentBalance(accountID: account.id) ?? 0 }
  private var assigned: Int { store.assignedBalance(accountID: account.id) }

  public var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 10) {
        Image(systemName: account.kind == .banking ? "building.columns" : "banknote")
          .font(.title2)
          .foregroundStyle(.secondary)
          .frame(width: 32)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            Text(account.nickname)
              .font(.headline)
              .foregroundStyle(.primary)
            Text("Manual")
              .font(.caption2.bold())
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(
                RoundedRectangle(cornerRadius: 6)
                  .fill(Color.blue.opacity(0.15)))
              .foregroundStyle(.blue)
              .accessibilityLabel("Manual account")
            if account.closedAt != nil {
              Text("Closed")
                .font(.caption2.bold())
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                  RoundedRectangle(cornerRadius: 6)
                    .fill(Color.secondary.opacity(0.2)))
                .foregroundStyle(.secondary)
            }
          }
          Text(account.kind == .banking ? bankSubtitle : "Cash")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        VStack(alignment: .trailing, spacing: 2) {
          Text(Money.string(cents: balance))
            .font(.headline)
            .monospacedDigit()
            .foregroundStyle(balance < 0 ? .red : .primary)
          Text("derived balance")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }
      if assigned > 0 || store.liveFunds.contains(where: {
        store.assignedAccountID(for: $0.state.id) == account.id
      }) {
        HStack {
          Text("Funds here")
            .font(.caption)
            .foregroundStyle(.secondary)
          Spacer()
          Text(Money.string(cents: assigned))
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
    .accessibilityElement(children: .combine)
    .accessibilityLabel(
      "\(account.nickname), \(account.kind == .banking ? "banking" : "cash") account, balance \(Money.string(cents: balance))\(account.closedAt != nil ? ", closed" : "")")
  }

  private var bankSubtitle: String {
    var parts: [String] = []
    switch account.subtype {
    case .checking: parts.append("Checking")
    case .savings: parts.append("Savings")
    case .moneyMarket: parts.append("Money Market")
    case .other, nil: parts.append("Banking")
    }
    if !account.institutionName.isEmpty {
      parts.append("· \(account.institutionName)")
    }
    return parts.joined(separator: " ")
  }
}

/// Per-account Difference card (plan 13 §2): `balance − assigned funds`
/// with over/under copy, Total Funds Balance breakdown (per-fund unassign +
/// jump-to-fund), and Assign Funds entry.
public struct AccountDifferenceCard: View {
  @ObservedObject var store: BudgetStore
  public var account: Account
  @State private var assigning = false
  @State private var fundDetailID: UUID?

  public init(store: BudgetStore, account: Account) {
    self.store = store
    self.account = account
  }

  private var assigned: [(category: BudgetCategory, state: FundState)] {
    store.liveFunds.filter {
      store.assignedAccountID(for: $0.state.id) == account.id
    }
  }

  private var assignedTotal: Int { assigned.reduce(0) { $0 + $1.category.remaining } }
  private var balance: Int { store.currentBalance(accountID: account.id) ?? 0 }
  /// Balancer difference via the store (plan 13 review P2-1): the single
  /// `balance − assigned` definition — `nil` (unknown/deleted account)
  /// renders as 0 rather than local math drifting from the store.
  private var difference: Int { store.difference(accountID: account.id) ?? 0 }

  public var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(account.nickname)
          .font(.subheadline.bold())
        if account.closedAt != nil {
          Text("Closed")
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
              RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.2)))
            .foregroundStyle(.secondary)
        }
        Spacer()
        Text(Money.string(cents: balance))
          .font(.subheadline)
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }
      HStack {
        Text("Difference")
          .font(.footnote.bold())
        Spacer()
        Text(Money.string(cents: difference))
          .font(.footnote.bold())
          .monospacedDigit()
          .foregroundStyle(difference == 0 ? .green : .orange)
      }
      .accessibilityLabel(
        "\(account.nickname) difference, \(Money.string(cents: difference))")
      Text(differenceCopy)
        .font(.caption)
        .foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 4) {
        Text("Total Funds Balance: \(Money.string(cents: assignedTotal))")
          .font(.caption.bold())
          .foregroundStyle(.secondary)
        ForEach(assigned, id: \.state.id) { entry in
          HStack {
            Button { fundDetailID = entry.category.id } label: {
              Text(entry.category.name)
                .font(.caption)
                .foregroundStyle(.primary)
            }
            .buttonStyle(.plain)
            Spacer()
            Text(Money.string(cents: entry.category.remaining))
              .font(.caption)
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
        Button { assigning = true } label: {
          Label("Assign Funds", systemImage: "tray.and.arrow.down")
            .font(.footnote.bold())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.green)
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(Color.secondary.opacity(0.08))
    )
    .sheet(isPresented: $assigning) {
      AssignFundsSheet(store: store, accountID: account.id)
    }
    .sheet(item: $fundDetailID) { categoryID in
      NavigationStack {
        BudgetItemDetailSheet(store: store, categoryID: categoryID)
      }
    }
  }

  private var differenceCopy: String {
    if difference == 0 {
      return "This account holds exactly its assigned funds."
    }
    if difference > 0 {
      return "\(Money.string(cents: difference)) in this account isn't assigned to a fund yet."
    }
    return "\(Money.string(cents: -difference)) over-assigned — the funds expect more than this account holds."
  }
}
