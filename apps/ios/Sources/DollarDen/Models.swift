import Foundation

/// Zero-based monthly plan models (EveryDollar-style UX).
///
/// The plan is a pure value model so envelope math is unit-testable without
/// any persistence or UI. Amounts are integer minor units (cents).

public struct BudgetMonth: Codable, Equatable, Identifiable {
  public var id: String { monthKey }
  public let monthKey: String  // "2026-12"
  public var plannedIncome: Int
  public var groups: [CategoryGroup]

  public init(monthKey: String, plannedIncome: Int = 0, groups: [CategoryGroup] = []) {
    self.monthKey = monthKey
    self.plannedIncome = plannedIncome
    self.groups = groups
  }
}

public struct CategoryGroup: Codable, Equatable, Identifiable {
  public let id: UUID
  public var name: String
  public var categories: [BudgetCategory]

  public init(id: UUID = UUID(), name: String, categories: [BudgetCategory] = []) {
    self.id = id
    self.name = name
    self.categories = categories
  }
}

public struct BudgetCategory: Codable, Equatable, Identifiable {
  public let id: UUID
  public var name: String
  public var planned: Int
  public var spent: Int

  public init(id: UUID = UUID(), name: String, planned: Int = 0, spent: Int = 0) {
    self.id = id
    self.name = name
    self.planned = planned
    self.spent = spent
  }

  public var remaining: Int { planned - spent }
  public var isOverspent: Bool { spent > planned }
}

public struct BudgetTransaction: Codable, Equatable, Identifiable {
  public let id: UUID
  public var date: Date
  public var payee: String
  public var categoryID: UUID?
  public var amountCents: Int  // outflow positive
  public var note: String

  public init(
    id: UUID = UUID(), date: Date = Date(), payee: String, categoryID: UUID? = nil,
    amountCents: Int, note: String = ""
  ) {
    self.id = id
    self.date = date
    self.payee = payee
    self.categoryID = categoryID
    self.amountCents = amountCents
    self.note = note
  }
}

/// Pure envelope math for the monthly plan. No I/O, no dependencies.
public enum EnvelopeMath {
  public static func totalPlanned(_ month: BudgetMonth) -> Int {
    month.groups.flatMap(\.categories).reduce(0) { $0 + $1.planned }
  }

  public static func totalSpent(_ month: BudgetMonth) -> Int {
    month.groups.flatMap(\.categories).reduce(0) { $0 + $1.spent }
  }

  /// Every-dollar rule: income minus assigned must reach exactly zero.
  public static func leftToAssign(_ month: BudgetMonth) -> Int {
    month.plannedIncome - totalPlanned(month)
  }

  public static func overspentCategories(_ month: BudgetMonth) -> [BudgetCategory] {
    month.groups.flatMap(\.categories).filter(\.isOverspent)
  }
}

public enum MonthKey {
  public static var current: String {
    let parts = Calendar.current.dateComponents([.year, .month], from: Date())
    return String(format: "%04d-%02d", parts.year ?? 2000, parts.month ?? 1)
  }
}

public enum Money {
  public static func string(cents: Int) -> String {
    let f = NumberFormatter()
    f.numberStyle = .currency
    f.currencyCode = Locale.current.currencyCode ?? "USD"
    return f.string(from: NSNumber(value: Double(cents) / 100.0)) ?? "\(cents)"
  }
}
