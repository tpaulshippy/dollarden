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

  /// Upstream has exactly one income group by convention ("Only one income
  /// group can ever exist"); iOS has no group management (groups are
  /// web-owned), so the convention here is name-based (case-insensitive).
  /// Income activity is money IN (received), never spending: envelope math
  /// excludes these groups from `totalSpent`/`overspentCategories`, and the
  /// Budget tab renders received wording for them.
  public var isIncomeGroup: Bool { Self.isIncomeGroupName(name) }

  /// Shared income-group predicate (cubic PR #12): every path — math,
  /// migration, selection, validation — trims and folds case identically,
  /// so a legacy `"  Income "` group never leaks into expense handling.
  public static func isIncomeGroupName(_ name: String) -> Bool {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
      .localizedCaseInsensitiveCompare("Income") == .orderedSame
  }
}

public struct BudgetCategory: Codable, Equatable, Identifiable {
  public let id: UUID
  public var name: String
  public var planned: Int
  public var spent: Int
  /// Rollover marker (plan 06): forced on while the category is a fund
  /// (leftover carries month-to-month); kept as history when unmade.
  /// Projects to upstream `carryover` for the web client.
  public var carryover: Bool
  /// Hidden from the default Budget list (plan 11): the row collapses into a
  /// "Hidden" section instead of the main flow. Hiding warns but allows a
  /// nonzero balance; hidden rows still count in totals and stay editable.
  public var isHidden: Bool
  public init(
    id: UUID = UUID(), name: String, planned: Int = 0, spent: Int = 0,
    carryover: Bool = false, isHidden: Bool = false
  ) {
    self.id = id
    self.name = name
    self.planned = planned
    self.spent = spent
    self.carryover = carryover
    self.isHidden = isHidden
  }

  public var remaining: Int { planned - spent }
  public var isOverspent: Bool { spent > planned }

  private enum CodingKeys: String, CodingKey {
    case id, name, planned, spent, carryover, isHidden
  }

  /// Tolerant decoder (plan 06): pre-carryover snapshots (missing key)
  /// decode as ordinary non-rollover categories — legacy default
  /// `isFund = false` needs no migration.
  /// (plan 11): pre-hidden snapshots (missing key) decode as visible.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    planned = try c.decodeIfPresent(Int.self, forKey: .planned) ?? 0
    spent = try c.decodeIfPresent(Int.self, forKey: .spent) ?? 0
    carryover = try c.decodeIfPresent(Bool.self, forKey: .carryover) ?? false
    isHidden = try c.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
  }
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
  /// Canonical payee link (plan 03): `nil` = unresolved legacy row (the
  /// `payee` display string still renders). New/edited rows always resolve
  /// to a `Payee.id`; the id rides the transaction envelope nil-safe so old
  /// clients keep showing `payee`.
  public var payeeID: UUID?
  /// Raw entered/imported text before canonicalization (plan 03). Tracks the
  /// latest entered/imported text for audit. Resolution reads the CURRENT
  /// display text (`payee`, falling back to this when blank); re-resolution
  /// refreshes this to the new raw text, so it names the latest entry text,
  /// not necessarily the very first one.
  public var importedName: String?
  /// Optional account link (plan 04): `nil` = unassigned (legacy, or the
  /// sheet's explicit "No account"). The entry UI defaults new rows via
  /// `defaultAccountID()` (last-used open account); the store never
  /// backfills, so explicit nils survive.
  public var accountID: UUID?
  /// Transfer link (plan 04 close flow; generalized in plan 08): mutual
  /// pointers — each leg's `transferID` is its partner's transaction id.
  /// `nil` = ordinary transaction.
  public var transferID: UUID?
  /// Counterparty account of a transfer leg (plan 04/08). The two legs live
  /// in distinct accounts with equal-magnitude opposite-sign amounts.
  public var transferAccountID: UUID?
  /// Starting-balance marker (plan 04): the creation opening entry. Excluded
  /// from spend totals and balance deltas (the starting balance itself is the
  /// baseline); ordinary history/search still see it.
  public var isOpeningBalance: Bool
  /// Split children (plan 08): `nil`/empty = unsplit. Children carry their
  /// own category + amount (+ optional note); the parent amount always
  /// equals Σ children (store-enforced), the parent category is forced nil
  /// when split, and at most 20 children ride one parent. Children are
  /// embedded (not separate transactions), so one transaction envelope
  /// carries the whole split atomically — a partial page apply can never
  /// leave a half-split visible. Spent fans out per child category.
  public var splits: [TransactionSplit]?
  /// Last local mutation time. Set at construction for adds, bumped by
  /// `BudgetStore` on every local edit; remote apply resolves same-id races
  /// last-writer-wins on this clock (ties keep the stored row, so
  /// re-delivery is a no-op).
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), date: Date = Date(), payee: String, categoryID: UUID? = nil,
    amountCents: Int, note: String = "", checkNumber: String? = nil,
    cleared: Bool = false, deletedAt: Date? = nil,
    payeeID: UUID? = nil, importedName: String? = nil,
    accountID: UUID? = nil, transferID: UUID? = nil, transferAccountID: UUID? = nil,
    isOpeningBalance: Bool = false, splits: [TransactionSplit]? = nil,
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
    self.payeeID = payeeID
    self.importedName = importedName?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.accountID = accountID
    self.transferID = transferID
    self.transferAccountID = transferAccountID
    self.isOpeningBalance = isOpeningBalance
    self.splits = splits
    self.updatedAt = updatedAt
  }

  private enum CodingKeys: String, CodingKey {
    case id, date, payee, categoryID, amountCents, note, checkNumber, cleared,
      deletedAt, payeeID, importedName, accountID, transferID, transferAccountID,
      isOpeningBalance, splits, updatedAt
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
    // Pre-03 snapshots carry no canonical link — nil keeps the `payee`
    // display string rendering; the store synthesizes rows on load.
    payeeID = try c.decodeIfPresent(UUID.self, forKey: .payeeID)
    importedName = try c.decodeIfPresent(String.self, forKey: .importedName)
    // Pre-04 snapshots carry no account link (nil = unassigned), no transfer
    // legs, and no opening markers — all decode to the ordinary-transaction
    // defaults.
    accountID = try c.decodeIfPresent(UUID.self, forKey: .accountID)
    transferID = try c.decodeIfPresent(UUID.self, forKey: .transferID)
    transferAccountID = try c.decodeIfPresent(UUID.self, forKey: .transferAccountID)
    isOpeningBalance = try c.decodeIfPresent(Bool.self, forKey: .isOpeningBalance) ?? false
    // Pre-08 snapshots carry no splits — nil/empty decodes as unsplit.
    splits = try c.decodeIfPresent([TransactionSplit].self, forKey: .splits)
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
    try c.encodeIfPresent(payeeID, forKey: .payeeID)
    try c.encodeIfPresent(importedName, forKey: .importedName)
    try c.encodeIfPresent(accountID, forKey: .accountID)
    try c.encodeIfPresent(transferID, forKey: .transferID)
    try c.encodeIfPresent(transferAccountID, forKey: .transferAccountID)
    try c.encode(isOpeningBalance, forKey: .isOpeningBalance)
    try c.encodeIfPresent(splits, forKey: .splits)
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

  /// Split parent: carries children whose amounts sum to this row's amount.
  public var isSplit: Bool { !(splits ?? []).isEmpty }
}

/// Split child (plan 08): one budget line inside a split parent. Children
/// are embedded in the parent row (not separate transactions): they carry
/// their own category + amount + note, and Σ children == parent amount
/// (store-enforced, cap 20). Spent fans out per child category; children
/// with `nil` category count as unassigned spend.
public struct TransactionSplit: Codable, Equatable, Identifiable {
  public let id: UUID
  public var categoryID: UUID?
  /// Cents, non-negative (store-enforced). Signedness lives on the parent.
  public var amountCents: Int
  public var note: String

  public init(
    id: UUID = UUID(), categoryID: UUID? = nil, amountCents: Int, note: String = ""
  ) {
    self.id = id
    self.categoryID = categoryID
    self.amountCents = amountCents
    self.note = note
  }
}

/// Canonical payees (plan 03): merchants/sources promoted from a raw string
/// to an entity. Transactions reference by id with a cached display string
/// for offline-safe, back-compat rendering; the raw entry text is kept for
/// audit. Income sources use the same list.
public enum AliasMatch: String, Codable {
  case exact
  case contains
}

/// Planned income line items (plan 05): expected paychecks. One row names
/// an expected amount (and optional date) against a category in the income
/// group; actuals are ordinary month transactions in that category, so
/// `received`/`remaining` derive without new transaction machinery.
///
/// Sync: month-scoped `income-expectation` envelopes, LWW on `updatedAt`,
/// soft delete rides in-row (`tombstone`). Legacy scalar months synthesize
/// exactly one canonical row (deterministic id per month) so math is
/// unchanged and offline devices converge without traffic.
public struct IncomeExpectation: Codable, Equatable, Identifiable {
  public let id: UUID
  /// Category in the income group whose transactions count as received.
  public var incomeCategoryID: UUID
  /// Owning month ("2026-12"). Rows never move months; off-month payloads
  /// defer through the engine's queue like transactions.
  public var monthKey: String
  /// Display name ("paycheck"). Trimmed, non-blank (store validates).
  public var name: String
  /// Cents expected this month. Positive (store validates).
  public var expectedAmount: Int
  /// Expected pay date; `nil` = any time this month.
  public var expectedDate: Date?
  /// Forward link to the schedule this was created from (plan 05 §6 locks
  /// the link; schedule-driven auto-post is a follow-up — no schedule
  /// machinery exists yet, so nothing reads this today).
  public var scheduleID: UUID?
  /// Set aside for next month (mirrors upstream `buffered`): excluded from this
  /// month's derived income, surfaced via `heldForNextMonthTotal` for the
  /// next month's pickup (cross-month carry is plan 10's lane).
  public var heldForNextMonth: Bool
  /// Soft delete. Rows persist (tombstoned) so deletes converge and
  /// migration never re-synthesizes a deleted canonical row.
  public var tombstone: Bool
  /// LWW clock. Synthesized rows stamp `.distantPast` so any real edit wins.
  public var updatedAt: Date
  public init(
    id: UUID = UUID(), incomeCategoryID: UUID, monthKey: String, name: String,
    expectedAmount: Int, expectedDate: Date? = nil, scheduleID: UUID? = nil,
    heldForNextMonth: Bool = false, tombstone: Bool = false,
    updatedAt: Date = Date()
  ) {
    self.id = id
    self.incomeCategoryID = incomeCategoryID
    self.monthKey = monthKey
    self.name = name
    self.expectedAmount = expectedAmount
    self.expectedDate = expectedDate
    self.scheduleID = scheduleID
    self.heldForNextMonth = heldForNextMonth
    self.tombstone = tombstone
    self.updatedAt = updatedAt
  }

  public var isAlive: Bool { !tombstone }
}

public struct Payee: Codable, Equatable, Identifiable {
  public let id: UUID
  /// Canonical display name (first-seen spelling for synthesized rows).
  public var name: String
  public var favorite: Bool
  /// Auto-fill on entry: picked payees preset the transaction category
  /// when the sheet has none selected.
  public var defaultCategoryID: UUID?
  /// Merged/deleted. History stays intact (transactions keep their
  /// reassigned ids); restoring un-tombstones for undo.
  public var tombstone: Bool
  /// Merge forwarding (plan 03 §3, same idea as upstream `payee_mapping` but
  /// as data): when this row was merged away, the winner's id. Lets rows in
  /// OTHER month files — which this store never rewrites — resolve through
  /// the shared ledger to the live winner. `nil` for live and plain-deleted
  /// rows; cleared on restore.
  public var mergedInto: UUID?
  /// LWW clock. Synthesized rows stamp `.distantPast` so any real edit wins.
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), name: String, favorite: Bool = false,
    defaultCategoryID: UUID? = nil, tombstone: Bool = false,
    mergedInto: UUID? = nil, updatedAt: Date = Date()
  ) {
    self.id = id
    self.name = name
    self.favorite = favorite
    self.defaultCategoryID = defaultCategoryID
    self.tombstone = tombstone
    self.mergedInto = mergedInto
    self.updatedAt = updatedAt
  }

  public var isAlive: Bool { !tombstone }

  // Explicit Codable so pre-`mergedInto` ledgers (missing key) still decode
  // instead of failing the whole file load.
  private enum CodingKeys: String, CodingKey {
    case id, name, favorite, defaultCategoryID, tombstone, mergedInto, updatedAt
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    favorite = try c.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
    defaultCategoryID = try c.decodeIfPresent(UUID.self, forKey: .defaultCategoryID)
    tombstone = try c.decodeIfPresent(Bool.self, forKey: .tombstone) ?? false
    mergedInto = try c.decodeIfPresent(UUID.self, forKey: .mergedInto)
    updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(favorite, forKey: .favorite)
    try c.encodeIfPresent(defaultCategoryID, forKey: .defaultCategoryID)
    try c.encode(tombstone, forKey: .tombstone)
    try c.encodeIfPresent(mergedInto, forKey: .mergedInto)
    try c.encode(updatedAt, forKey: .updatedAt)
  }
}

public struct PayeeAlias: Codable, Equatable, Identifiable {
  public let id: UUID
  /// Canonical target (same forwarding idea as upstream `payee_mapping`,
  /// but as data, not a separate table — repoints are idempotent).
  public var payeeID: UUID
  /// Raw text or substring that resolves to the target.
  public var pattern: String
  public var match: AliasMatch
  /// Evaluation order for `contains` rules (exact always wins first).
  public var position: Int
  /// LWW clock. Synthesized rows stamp `.distantPast`.
  public var updatedAt: Date
  public var tombstone: Bool

  public init(
    id: UUID = UUID(), payeeID: UUID, pattern: String,
    match: AliasMatch = .exact, position: Int = 0,
    updatedAt: Date = Date(), tombstone: Bool = false
  ) {
    self.id = id
    self.payeeID = payeeID
    self.pattern = pattern
    self.match = match
    self.position = position
    self.updatedAt = updatedAt
    self.tombstone = tombstone
  }

  public var isAlive: Bool { !tombstone }
}

/// Manual accounts (plan 04): validated kind/subtype taxonomy, institution
/// name distinct from the nickname, starting balance, close/reopen and
/// delete semantics. Synced (bank-connected) accounts reuse this entity
/// later; every manual row carries its manual nature by construction.
public enum AccountKind: String, Codable, CaseIterable {
  case banking, cash
}

public enum BankingSubtype: String, Codable, CaseIterable {
  case checking, savings, moneyMarket, other
}

public struct Account: Codable, Equatable, Identifiable {
  public let id: UUID
  public var kind: AccountKind
  /// Validated: banking always carries a subtype (`.other` when unspecified);
  /// cash is always `nil`.
  public var subtype: BankingSubtype?
  /// The bank; `""` when not applicable (cash hides the field).
  public var institutionName: String
  /// Display name. Renames edit this only; `institutionName` is immutable.
  public var nickname: String
  /// Cents at creation. Materializes as an opening entry (an
  /// `isOpeningBalance` transaction) so history and math see one ledger.
  public var startingBalance: Int
  /// Mirrors upstream off-budget semantics (groups/off-budget filtering is
  /// plan 04 §4.4 follow-up).
  public var offBudget: Bool
  /// `nil` = open; set = closed (reopenable by clearing the date).
  public var closedAt: Date?
  /// Explicit destructive delete (separate from close). History rows keep
  /// their `accountID`; balance queries return `nil` for tombstoned rows.
  public var tombstone: Bool
  /// LWW clock for the blind `account` envelope.
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), kind: AccountKind, subtype: BankingSubtype? = nil,
    institutionName: String = "", nickname: String, startingBalance: Int = 0,
    offBudget: Bool = false, closedAt: Date? = nil, tombstone: Bool = false,
    updatedAt: Date = Date()
  ) {
    self.id = id
    self.kind = kind
    // Validated taxonomy at the model boundary: banking always has a
    // subtype, cash never does, cash hides the institution field.
    switch kind {
    case .banking:
      self.subtype = subtype ?? .other
      self.institutionName = institutionName
    case .cash:
      self.subtype = nil
      self.institutionName = ""
    }
    self.nickname = nickname
    self.startingBalance = startingBalance
    self.offBudget = offBudget
    self.closedAt = closedAt
    self.tombstone = tombstone
    self.updatedAt = updatedAt
  }

  public var isOpen: Bool { closedAt == nil && !tombstone }
  public var isAlive: Bool { !tombstone }

  private enum CodingKeys: String, CodingKey {
    case id, kind, subtype, institutionName, nickname, startingBalance,
      offBudget, closedAt, tombstone, updatedAt
  }

  /// Validating decoder (cubic PR #11): the synthesized `Decodable` would
  /// assign `kind`/`subtype`/`institutionName` directly, letting ledger loads
  /// and remote applies persist invalid combinations (cash with a subtype,
  /// banking with none). Routing through the memberwise `init` re-applies
  /// the taxonomy normalization, so every `Account` in memory is valid no
  /// matter which path materialized it. `encode` stays synthesized.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: try c.decode(UUID.self, forKey: .id),
      kind: try c.decode(AccountKind.self, forKey: .kind),
      subtype: try c.decodeIfPresent(BankingSubtype.self, forKey: .subtype),
      institutionName: try c.decodeIfPresent(String.self, forKey: .institutionName) ?? "",
      nickname: try c.decode(String.self, forKey: .nickname),
      startingBalance: try c.decodeIfPresent(Int.self, forKey: .startingBalance) ?? 0,
      offBudget: try c.decodeIfPresent(Bool.self, forKey: .offBudget) ?? false,
      closedAt: try c.decodeIfPresent(Date.self, forKey: .closedAt),
      tombstone: try c.decodeIfPresent(Bool.self, forKey: .tombstone) ?? false,
      updatedAt: try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast)
  }
}

/// Fund attributes on a budget item (plan 06 Part A): savings with a target
/// and rollover. One row per category (`id` = `BudgetCategory.id`, 1:1);
/// absence means ordinary envelope (`isFund = false`).
///
/// `Current Balance` is derived (category leftover incl. rollover), never
/// stored — `Goal Amount` is the only new money value (soft progress
/// display; envelope math stays authoritative). Making an item a fund forces
/// the category's carryover marker on (leftover carries month-to-month);
/// unmaking keeps history (goal/due/favorite preserved) and hides the
/// row from Place funds.
///
/// Sync: month-scoped `fund` envelopes, LWW on `updatedAt`, soft delete
/// rides in-row. Month-local like expectations (categories live in the month
/// file; cross-month fund carry is plan 10's lane).
public struct FundState: Codable, Equatable, Identifiable {
  public let id: UUID
  public var isFund: Bool
  /// Cents; `nil` = no target.
  public var targetAmount: Int?
  public var dueDate: Date?
  public var isFavorite: Bool
  public var tombstone: Bool
  /// LWW clock. Bumped on every local mutation.
  public var updatedAt: Date

  public init(
    id: UUID, isFund: Bool = false, targetAmount: Int? = nil,
    dueDate: Date? = nil, isFavorite: Bool = false, tombstone: Bool = false,
    updatedAt: Date = Date()
  ) {
    self.id = id
    self.isFund = isFund
    self.targetAmount = targetAmount
    self.dueDate = dueDate
    self.isFavorite = isFavorite
    self.tombstone = tombstone
    self.updatedAt = updatedAt
  }

  /// Counts for the balancer/worklist: flagged and not deleted.
  public var isAlive: Bool { isFund && !tombstone }
}

/// Fund→account location map (plan 06 Part B): where the envelope's money
/// physically sits. One row per fund (`id` = `FundState.id`, 1:1 — one fund
/// lives in at most one account; one account holds many funds). Unassign =
/// tombstoned mapping (the fund returns to the step-1 worklist).
///
/// Sync: month-scoped `fund-assignment` envelopes, LWW on `updatedAt`.
public struct FundAssignment: Codable, Equatable, Identifiable {
  public let id: UUID
  public var accountID: UUID
  public var updatedAt: Date
  public var tombstone: Bool

  public init(
    id: UUID, accountID: UUID, updatedAt: Date = Date(), tombstone: Bool = false
  ) {
    self.id = id
    self.accountID = accountID
    self.updatedAt = updatedAt
    self.tombstone = tombstone
  }

  public var isAlive: Bool { !tombstone }
}

/// Deterministic entity ids for synthesized rows (plan 03 §3).
///
/// Legacy string → row synthesis must converge across devices WITHOUT sync
/// traffic: two offline devices seeing the same raw name must mint the SAME
/// payee id, or their transaction `payeeID`s would diverge. Two independent
/// 64-bit FNV-1a lanes (distinct seeds) over `"domain:key"` bytes, with the
/// UUID version/variant bits set — stable across processes and devices, no
/// crypto dependency in the model layer. (Not the standard FNV-1a 128-bit
/// construction — do not validate against its test vectors.)
public enum DeterministicID {
  public static func uuid(domain: String, key: String) -> UUID {
    let bytes = Array("\(domain):\(key)".utf8)
    var lo = fnv(bytes, seed: 0xcbf29ce484222325)
    var hi = fnv(bytes, seed: 0x84222325cbf29ce4)
    // UUID version 4 + RFC 4122 variant bits (cosmetic: marks the source
    // as derived, keeps the layout a valid UUID).
    hi = (hi & 0xffffffffffff0fff) | 0x0000000000004000
    lo = (lo & 0x3fffffffffffffff) | 0x8000000000000000
    let raw = withUnsafeBytes(of: hi.bigEndian) { Array($0) }
      + withUnsafeBytes(of: lo.bigEndian) { Array($0) }
    return UUID(uuid: (
      raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
      raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15]
    ))
  }

  private static func fnv(_ bytes: [UInt8], seed: UInt64) -> UInt64 {
    var h = seed
    for b in bytes {
      h ^= UInt64(b)
      h = h &* 0x100000001b3
    }
    return h
  }
}

/// Pure envelope math for the monthly plan. No I/O, no dependencies.
public enum EnvelopeMath {
  public static func totalPlanned(_ month: BudgetMonth) -> Int {
    month.groups.flatMap(\.categories).reduce(0) { $0 + $1.planned }
  }

  public static func totalSpent(_ month: BudgetMonth) -> Int {
    // Income groups excluded (plan 05): their activity is money IN
    // (received), never spending — counting it here would inflate Spent and
    // flag every paycheck as overspent.
    month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories).reduce(0) { $0 + $1.spent }
  }

  /// Total spent including unassigned (uncategorized) transactions.
  ///
  /// Categorized amounts are already folded into their categories' `spent`
  /// by `BudgetStore` (single-category rows bump their category; split
  /// parents fan out per child), so only unassigned money is added on top
  /// (no double-counting): ordinary rows with `categoryID == nil`, plus
  /// unassigned CHILDREN of split parents. Opening-balance markers
  /// (`isOpeningBalance`) are excluded — they are ledger baselines, not
  /// spend. Transfer legs (`transferID != nil`, plan 04+) are excluded too:
  /// they net to zero when both legs are present, but a partially applied
  /// or malformed single leg must never move the spending total. Split
  /// parents never top up themselves (their children fan out individually);
  /// a malformed split on a system row still cannot double-count.
  public static func totalSpentIncludingUnassigned(
    _ month: BudgetMonth, transactions: [BudgetTransaction]
  ) -> Int {
    totalSpent(month)
      + transactions.reduce(0) { acc, tx in
        if tx.isSplit {
          guard tx.transferID == nil, !tx.isOpeningBalance else { return acc }
          return acc
            + (tx.splits ?? []).filter { $0.categoryID == nil }
            .reduce(0) { $0 + $1.amountCents }
        }
        guard tx.categoryID == nil, !tx.isOpeningBalance, tx.transferID == nil
        else { return acc }
        return acc + tx.amountCents
      }
  }

  /// Every-dollar rule: income minus assigned must reach exactly zero.
  public static func leftToAssign(_ month: BudgetMonth) -> Int {
    month.plannedIncome - totalPlanned(month)
  }

  public static func overspentCategories(_ month: BudgetMonth) -> [BudgetCategory] {
    // Income groups excluded (plan 05): over-receiving is good news (shown
    // as negative remaining on the paycheck row), never a cover warning.
    month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories).filter(\.isOverspent)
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

/// Budget list lens (plan 11): one list, three readings. Planned edits
/// goals, Spent shows actuals, Remaining shows leftover math. View-local
/// state with per-device memory (UserDefaults per month); amounts always
/// derive from stores, never cached in view state.
public enum BudgetLens: String, Codable, CaseIterable {
  case planned, spent, remaining
}

/// One structure tombstone with its delete clock (plan 11 review P0-1):
/// per-id clocks replace the union-only id sets, so a delete→restore→sync
/// race converges (remove-wins when the restore page is newer) instead of
/// flapping forever. Array-encoded (JSON-safe); decodes legacy bare-`[UUID]`
/// payloads as infinitely-stale (`.distantPast`) marks.
public struct TombstoneMark: Codable, Equatable, Hashable {
  public var id: UUID
  public var at: Date

  public init(id: UUID, at: Date) {
    self.id = id
    self.at = at
  }
}

extension KeyedDecodingContainer {
  /// Decode new `[TombstoneMark]` or legacy `[UUID]` (stale by construction).
  func decodeTombstoneMarks(forKey key: Key) throws -> [TombstoneMark] {
    if let marks = try? decode([TombstoneMark].self, forKey: key) { return marks }
    return try decodeIfPresent([UUID].self, forKey: key)?.map {
      TombstoneMark(id: $0, at: .distantPast)
    } ?? []
  }
}

/// Whole-month structure payload (plan 11): group/category membership,
/// names, order, planned amounts, and hidden flags in one LWW envelope.
/// Rides the existing blind outbox/envelope pipeline as the `budget` entity
/// (month-scoped, default routing — no new sync machinery, no Worker work).
/// `spent` is NOT authoritative here: the adopter preserves local spent by
/// id (event-sourced via transaction bumps), so a structure page can never
/// refund or inflate actuals. Deletes converge via the per-id tombstone
/// clocks (see `TombstoneMark`): newer pages merge by max clock, and a
/// locally-held tombstone older than an adopted page that no longer carries
/// it is dropped (the peer restored or never saw the delete — LWW).
public struct MonthStructure: Codable, Equatable {
  public var groups: [CategoryGroup]
  public var deletedGroupIDs: [TombstoneMark]
  public var deletedCategoryIDs: [TombstoneMark]
  public var updatedAt: Date

  public init(
    groups: [CategoryGroup] = [], deletedGroupIDs: [TombstoneMark] = [],
    deletedCategoryIDs: [TombstoneMark] = [], updatedAt: Date = Date()
  ) {
    self.groups = groups
    self.deletedGroupIDs = deletedGroupIDs
    self.deletedCategoryIDs = deletedCategoryIDs
    self.updatedAt = updatedAt
  }

  private enum CodingKeys: String, CodingKey {
    case groups, deletedGroupIDs, deletedCategoryIDs, updatedAt
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    groups = try c.decode([CategoryGroup].self, forKey: .groups)
    deletedGroupIDs = try c.decodeTombstoneMarks(forKey: .deletedGroupIDs)
    deletedCategoryIDs = try c.decodeTombstoneMarks(forKey: .deletedCategoryIDs)
    updatedAt = try c.decode(Date.self, forKey: .updatedAt)
  }
}

public enum Money {
  /// Parse a dollars string ("4500.00") into integer cents.
  ///
  /// Locale-aware: the device decimal/grouping separators determine how input
  /// is read, so amount fields must be prefilled with locale-aware text (see
  /// `dollarsText`). Grouping separators must be correctly placed (`1,234`,
  /// never `1,,234` or `12,34`); anything else — letters, trailing garbage
  /// (`12abc`), exponents (`1e20`), extra separators — returns nil.
  /// Fractional cents round to the nearest cent (`.plain`/half-up: `1.999` →
  /// 200, `1.994` → 199). `Decimal`-based with a sane cap (`maxAmountCents`);
  /// infinities/NaN and anything unparseable return nil.
  ///
  /// `signed` additionally accepts one leading `-` (or `+`). The magnitude
  /// rules are unchanged; `-0` parses as `0`. Callers that must stay
  /// non-negative keep the default. Currency symbols are never accepted
  /// (`$12` is nil) — strip them before calling when searching.
  public static func parseCents(_ text: String, signed: Bool = false, locale: Locale = .current) -> Int? {
    guard let canonical = canonicalAmountString(text, signed: signed, locale: locale) else {
      return nil
    }
    return centsFromCanonical(canonical)
  }

  /// Canonical decimal spelling (`-1000.50`, `.`-decimal, no grouping) for an
  /// amount string, or nil when it is not a valid amount in `locale`. Shared
  /// by `parseCents` and the query engine's amount-word normalization (plan
  /// 09 §6 locked: amount-text match normalizes through this parser).
  static func canonicalAmountString(_ text: String, signed: Bool, locale: Locale) -> String? {
    var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return nil }
    var negative = false
    if signed {
      if s.hasPrefix("-") {
        negative = true
        s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
      } else if s.hasPrefix("+") {
        s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    var decimalSep = locale.decimalSeparator ?? "."
    if decimalSep.isEmpty { decimalSep = "." }
    let groupingSep = locale.groupingSeparator ?? ""
    let hasGrouping = !groupingSep.isEmpty && groupingSep != decimalSep

    // Space-like characters (regular space, NBSP, narrow NBSP, thin space) are
    // grouping separators in some locales (e.g. fr-FR) and visual noise in
    // others. Normalize them to the locale grouping separator when it is
    // space-like so placement gets validated strictly; otherwise drop them.
    let spaceVariants = [" ", "\u{00A0}", "\u{202F}", "\u{2009}"] // space, NBSP, narrow NBSP, thin space
    let groupingIsSpace = hasGrouping && spaceVariants.contains(groupingSep)
    for variant in spaceVariants
    where variant != decimalSep && (!hasGrouping || variant != groupingSep) {
      s = s.replacingOccurrences(of: variant, with: groupingIsSpace ? groupingSep : "")
    }
    guard !s.isEmpty else { return nil }

    // Full-string validation: only ASCII digits plus the two locale separators.
    // This rejects trailing garbage ("12abc"), exponents ("1e20"), signs
    // ("-5"), and words ("inf", "nan") with no second pass needed.
    var digitCount = 0
    for ch in s {
      if ch.isASCII && ch.isNumber {
        digitCount += 1
      } else {
        let token = String(ch)
        if token != decimalSep && (!hasGrouping || token != groupingSep) {
          return nil
        }
      }
    }
    guard digitCount > 0 else { return nil }

    // At most one decimal separator; the fraction is digits only (it may be
    // empty, so a trailing separator reads as whole dollars).
    let parts = s.components(separatedBy: decimalSep)
    guard parts.count <= 2 else { return nil }
    var intPart = parts[0]
    let fracPart = parts.count == 2 ? parts[1] : ""
    guard fracPart.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }

    // Grouping separators must sit in valid thousands positions: 1–3 leading
    // digits followed by groups of exactly 3.
    if hasGrouping, intPart.contains(groupingSep) {
      let groups = intPart.components(separatedBy: groupingSep)
      guard groups.count >= 2,
        let first = groups.first,
        (1...3).contains(first.count),
        first.allSatisfy({ $0.isASCII && $0.isNumber })
      else { return nil }
      for group in groups.dropFirst() {
        guard group.count == 3, group.allSatisfy({ $0.isASCII && $0.isNumber }) else {
          return nil
        }
      }
      intPart = groups.joined()
    }
    guard intPart.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }

    // Normalized form is now strictly digits with at most one "." — safe for
    // Decimal(string:) with no residual locale dependence.
    let normalized = "\(intPart.isEmpty ? "0" : intPart)\(parts.count == 2 ? ".\(fracPart)" : "")"
    return negative ? "-\(normalized)" : normalized
  }

  /// Integer cents for a canonical amount string (see
  /// `canonicalAmountString`). Rounding is half-up on fractional cents.
  static func centsFromCanonical(_ canonical: String) -> Int? {
    guard let decimal = Decimal(string: canonical), !decimal.isNaN else {
      return nil
    }
    // Round fractional cents to the nearest cent instead of truncating
    // (1.999 → 200, 1.994 → 199).
    let scaled = decimal * 100
    var rounded = Decimal()
    var mutable = scaled
    NSDecimalRound(&rounded, &mutable, 0, .plain)
    let centsNumber = NSDecimalNumber(decimal: rounded)
    if centsNumber == NSDecimalNumber.notANumber { return nil }
    guard centsNumber.doubleValue.isFinite else { return nil }
    let cents = centsNumber.int64Value
    guard cents >= -Int64(maxAmountCents), cents <= Int64(maxAmountCents) else {
      return nil
    }
    return Int(cents)
  }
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

/// Shared `Identifiable` conformance for sheet routing (`.sheet(item:)` over
/// an optional `UUID`, e.g. the transfer-counterpart jump). File-local before
/// — kept here so every view shares the one conformance.
extension UUID: Identifiable {
  public var id: UUID { self }
}
