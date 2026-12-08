import Foundation
import SwiftUI

// MARK: - Cross-tab router (plan 14 §2)
//
// Today + Insights are glanceable, not dead cards: every number links to
// its backing surface. One shared router (owned by `MonthlyPlanView`)
// carries the selected tab, a one-shot transaction-edit request, a
// one-shot Track filter, and a one-shot month jump.

/// Top-level tabs.
public enum DenTab: Hashable {
  case today, budget, track, accounts, insights, settings
}

public final class DenRouter: ObservableObject {
  @Published public var tab: DenTab
  /// One-shot: open this transaction in the entry sheet (consumed by
  /// TransactionsView, then cleared).
  @Published public var editTransactionID: UUID?
  /// One-shot: open Track with this query (consumed on display, cleared
  /// by the "Clear filter" control).
  @Published public var trackQuery: TransactionQuery?
  /// One-shot: jump the Budget tab to this month (consumed by the month
  /// switch path, then cleared).
  @Published public var monthKey: String?

  public init(
    tab: DenTab = .today, editTransactionID: UUID? = nil,
    trackQuery: TransactionQuery? = nil, monthKey: String? = nil
  ) {
    self.tab = tab
    self.editTransactionID = editTransactionID
    self.trackQuery = trackQuery
    self.monthKey = monthKey
  }

  /// Deep link to a filtered Track list (plan 14 §2: tap a bar → filtered
  /// Transactions list per plan 09).
  public func showTransactions(_ query: TransactionQuery) {
    trackQuery = query
    tab = .track
  }

  /// Deep link to the entry sheet for one transaction.
  public func editTransaction(_ id: UUID) {
    editTransactionID = id
    tab = .track
  }

  /// Consume the pending edit request (plan 14 review P0-1): returns the id
  /// and clears the one-shot so a re-render never re-presents the sheet.
  /// Covered by `DenRouterTests`.
  public func consumeEditTransactionID() -> UUID? {
    defer { editTransactionID = nil }
    return editTransactionID
  }

  /// Consume the pending month jump (plan 14 review P1-3): returns the key
  /// and clears the one-shot so a re-render never re-fires the navigation.
  /// Mirrors `consumeEditTransactionID`. Covered by `DenRouterTests`.
  public func consumeMonthJump() -> String? {
    defer { monthKey = nil }
    return monthKey
  }
}
