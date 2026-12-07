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
  /// Outflow in minor units (cents). Positive = money spent.
  ///
  /// Uncategorized transactions (`categoryID == nil`) never land on a
  /// category's `spent`; include them via
  /// `EnvelopeMath.totalSpentIncludingUnassigned`. `BudgetStore.addTransaction`
  /// ignores negative amounts (UI validates separately).
  public var amountCents: Int
  public var note: String
  /// Optional check number (plan 01). Free text, trimmed, max 32 chars —
  /// never coerced to a number so leading zeros survive. `nil` = not a check.
  /// Normalization runs in `didSet`, so every mutation path (store edits,
  /// sync merges, tests) funnels through `normalizeCheckNumber`; `init` and
  /// `init(from:)` normalize explicitly (observers don't fire in inits).
  public var checkNumber: String? {
    didSet { checkNumber = Self.normalizeCheckNumber(checkNumber) }
  }
  /// Cleared lifecycle (plan 02): `false` = pending confirmation against the
  /// statement, `true` = cleared. Display + reconcile state only — never
  /// moves any budget total. New transactions default `false`; pre-02
  /// snapshots decode missing keys as `true` (never rewrite history).
  public var cleared: Bool
  /// Trash bin state (plan 02): `nil` = alive, set = in trash (restorable).
  /// Emptying the trash removes the row and records a tombstone; a tombstone
  /// is NOT display state — it only suppresses older-or-equal live versions.
  public var deletedAt: Date?
  /// Last local mutation time. Set at construction for adds, bumped by
  /// `BudgetStore` on every local edit; remote apply resolves same-id races
  /// last-writer-wins on this clock (ties keep the stored row, so
  /// re-delivery is a no-op).
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), date: Date = Date(), payee: String, categoryID: UUID? = nil,
    amountCents: Int, note: String = "", checkNumber: String? = nil,
    cleared: Bool = false, deletedAt: Date? = nil,
    updatedAt: Date = Date()
  ) {
    self.id = id
    self.date = date
    self.payee = payee
    self.categoryID = categoryID
    self.amountCents = amountCents
    self.note = note
    self.checkNumber = Self.normalizeCheckNumber(checkNumber)
    self.cleared = cleared
    self.deletedAt = deletedAt
    self.updatedAt = updatedAt
  }

  private enum CodingKeys: String, CodingKey {
    case id, date, payee, categoryID, amountCents, note, checkNumber, cleared,
      deletedAt, updatedAt
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    date = try c.decode(Date.self, forKey: .date)
    payee = try c.decode(String.self, forKey: .payee)
    categoryID = try c.decodeIfPresent(UUID.self, forKey: .categoryID)
    amountCents = try c.decode(Int.self, forKey: .amountCents)
    note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
    // Missing key (pre-01 snapshots) decodes as nil — no migration, no
    // envelope version bump. Unknown keys are ignored by construction.
    checkNumber = Self.normalizeCheckNumber(
      try c.decodeIfPresent(String.self, forKey: .checkNumber))
    // Missing key (pre-02 snapshots) decodes as cleared — those transactions
    // were never pending-tracked, so history is not rewritten.
    cleared = try c.decodeIfPresent(Bool.self, forKey: .cleared) ?? true
    deletedAt = try c.decodeIfPresent(Date.self, forKey: .deletedAt)
    // Pre-updatedAt snapshots sort as oldest, so any real edit wins LWW.
    updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(date, forKey: .date)
    try c.encode(payee, forKey: .payee)
    try c.encodeIfPresent(categoryID, forKey: .categoryID)
    try c.encode(amountCents, forKey: .amountCents)
    try c.encode(note, forKey: .note)
    try c.encodeIfPresent(checkNumber, forKey: .checkNumber)
    try c.encode(cleared, forKey: .cleared)
    try c.encodeIfPresent(deletedAt, forKey: .deletedAt)
    try c.encode(updatedAt, forKey: .updatedAt)
  }

  /// Normalize a raw check-number string: trim, empty → nil, cap 32 chars,
  /// then trim again (a cap landing mid-whitespace must not keep trailing
  /// spaces). Leading zeros are preserved (never numeric).
  public static func normalizeCheckNumber(_ raw: String?) -> String? {
    guard
      let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmed.isEmpty
    else { return nil }
    let capped = String(trimmed.prefix(32)).trimmingCharacters(in: .whitespacesAndNewlines)
    return capped.isEmpty ? nil : capped
  }

  /// Alive = not in trash. Trash is display/retention state only.
  public var isAlive: Bool { deletedAt == nil }
  /// Pending = alive but not yet confirmed against the statement.
  public var isPending: Bool { deletedAt == nil && !cleared }

  /// List search (plan 01 §2): payee and notes match case-insensitive
  /// substring; check numbers match EXACT (after trim), so a query for
  /// "123" never hits check "000123". Empty query matches everything.
  public func matchesSearch(_ query: String) -> Bool {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return true }
    if payee.localizedCaseInsensitiveContains(q) { return true }
    if !note.isEmpty, note.localizedCaseInsensitiveContains(q) { return true }
    if let check = checkNumber, check == q { return true }
    return false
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

  /// Total spent including unassigned (uncategorized) transactions.
  ///
  /// Categorized transactions are already folded into their category's
  /// `spent` by `BudgetStore.addTransaction`, so only `categoryID == nil`
  /// entries are added on top (no double-counting).
  public static func totalSpentIncludingUnassigned(
    _ month: BudgetMonth, transactions: [BudgetTransaction]
  ) -> Int {
    totalSpent(month)
      + transactions.filter { $0.categoryID == nil }.reduce(0) { $0 + $1.amountCents }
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
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    let parts = calendar.dateComponents([.year, .month], from: Date())
    return String(format: "%04d-%02d", parts.year ?? 2000, parts.month ?? 1)
  }
}

public enum Money {
  private static let formatter: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .currency
    return f
  }()

  /// Device-locale currency by default; pass `currencyCode` to override.
  /// Call-site behavior is unchanged when the parameter is omitted.
  public static func string(cents: Int, currencyCode: String? = nil) -> String {
    let f = formatter
    f.currencyCode = currencyCode ?? Locale.current.currencyCode ?? "USD"
    return f.string(from: NSNumber(value: Double(cents) / 100.0)) ?? "\(cents)"
  }
}
