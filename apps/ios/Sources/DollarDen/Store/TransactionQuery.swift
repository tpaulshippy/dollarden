import Foundation

// MARK: - Local query engine (plan 09, phases 1–3)
//
// One in-memory query path for every list screen: instant full-text search,
// composable filters, stable sorts, and sectioned results — all offline, no
// server index (the server stays blind). Pure value layer over the snapshot:
// filtering is a pure `(query, context) -> result` function so UI lanes and
// insights reuse it; bulk edits route through the plan-08 store methods.
//
// Phase 4 (saved views) is an explicit follow-up: recent searches persist per
// device local-only (see `RecentSearches`), nothing syncs.

/// Which rows a query sees.
public enum QueryScope: Equatable, Hashable {
  /// Alive rows only (`deletedAt == nil`). The default register working set.
  case alive
  /// Trashed (restorable) rows only.
  case trash
  /// Alive but not yet confirmed against the statement.
  case pendingOnly
}

/// Cleared-state filter. Independent of `QueryScope`: a `pendingOnly` scope
/// plus `.cleared` composes to the empty set (reported via exclusion reasons).
public enum ClearedFilter: Equatable, Hashable {
  case all
  case cleared
  case pending
}

/// Date bounds for a query. `nil` on the query means unbounded.
public enum DateRangeFilter: Equatable, Hashable {
  /// The store's own month (`monthKey` "2026-12" → that calendar month).
  case month(String)
  case last30Days
  case last90Days
  case custom(ClosedRange<Date>)
}

/// Amount bounds in minor units (cents). Negative bounds admit transfer
/// in-legs, which carry signed amounts.
public typealias AmountRangeFilter = ClosedRange<Int>

/// Row-attribute flags. Every SET flag must hold (AND).
public struct QueryFlags: OptionSet, Equatable, Hashable {
  public let rawValue: Int
  public init(rawValue: Int) { self.rawValue = rawValue }

  public static let hasNote = QueryFlags(rawValue: 1 << 0)
  public static let hasCheck = QueryFlags(rawValue: 1 << 1)
  public static let isSplit = QueryFlags(rawValue: 1 << 2)
  /// Transfer legs only (`transferID != nil`).
  public static let transferOnly = QueryFlags(rawValue: 1 << 3)
}

public enum TransactionSort: Equatable, Hashable {
  case dateDesc
  case dateAsc
  case amountDesc
  case amountAsc
  case payeeAZ
}

public enum TransactionGrouping: Equatable, Hashable {
  case day
  case payee
  case category
  case account
}

/// One query value: text + filters + sort + scope (plan 09 §3).
public struct TransactionQuery: Equatable, Hashable {
  public var text: String
  public var accountIDs: Set<UUID>?
  /// Category filter. `nil` = all categories. A non-nil set matches rows
  /// whose (possibly split-child) category is in the set; rows with no
  /// category match only when `includeUnassigned` is set. There is no
  /// `nil` member because `Set<UUID>` cannot hold one — the flag is the
  /// unassigned lane.
  public var categoryIDs: Set<UUID>?
  public var includeUnassigned: Bool
  /// Payee filter. `nil` = all payees. Matching is id-based AFTER merge
  /// forwarding (plan 03): rows merged away resolve to the winner, so a
  /// winner-id filter finds history trashed under the loser too.
  public var payeeIDs: Set<UUID>?
  /// Favorites shortcut: when true, only rows linked to a favorite payee
  /// match (composes with `payeeIDs`).
  public var onlyFavoritePayees: Bool
  public var cleared: ClearedFilter
  public var scope: QueryScope
  public var dateRange: DateRangeFilter?
  public var amountRange: AmountRangeFilter?
  public var flags: QueryFlags
  public var sort: TransactionSort
  public var groupBy: TransactionGrouping

  public init(
    text: String = "",
    accountIDs: Set<UUID>? = nil,
    categoryIDs: Set<UUID>? = nil,
    includeUnassigned: Bool = true,
    payeeIDs: Set<UUID>? = nil,
    onlyFavoritePayees: Bool = false,
    cleared: ClearedFilter = .all,
    scope: QueryScope = .alive,
    dateRange: DateRangeFilter? = nil,
    amountRange: AmountRangeFilter? = nil,
    flags: QueryFlags = [],
    sort: TransactionSort = .dateDesc,
    groupBy: TransactionGrouping = .day
  ) {
    self.text = text
    self.accountIDs = accountIDs
    self.categoryIDs = categoryIDs
    self.includeUnassigned = includeUnassigned
    self.payeeIDs = payeeIDs
    self.onlyFavoritePayees = onlyFavoritePayees
    self.cleared = cleared
    self.scope = scope
    self.dateRange = dateRange
    self.amountRange = amountRange
    self.flags = flags
    self.sort = sort
    self.groupBy = groupBy
  }
}

/// Why a query returned nothing: every dimension that, applied ALONE on top
/// of the scope, empties the scope set. Feeds UI empty-state copy.
public enum QueryExclusionReason: String, Equatable, Hashable, CaseIterable {
  case text
  case accounts
  case categories
  case payees
  case cleared
  case dates
  case amounts
  case flags

  /// User-facing copy (the view appends this to the "No matches" screen).
  public var copy: String {
    switch self {
    case .text: return "No payee, imported name, note, check, or amount matches the search text."
    case .accounts: return "No rows are in the selected accounts."
    case .categories: return "No rows are in the selected categories."
    case .payees: return "No rows are linked to the selected payees."
    case .cleared: return "No rows have the selected cleared state."
    case .dates: return "No rows fall in the selected dates."
    case .amounts: return "No rows fall in the selected amount range."
    case .flags: return "No rows carry the selected flags."
    }
  }
}

/// One result section (day / payee / category / account) with its total.
public struct TransactionSection: Equatable {
  public var id: String
  public var title: String
  public var items: [BudgetTransaction]
  public var totalCents: Int

  public init(id: String, title: String, items: [BudgetTransaction]) {
    self.id = id
    self.title = title
    self.items = items
    self.totalCents = items.reduce(0) { $0 + $1.amountCents }
  }
}

public struct TransactionQueryResult: Equatable {
  public var sections: [TransactionSection]
  public var totalCount: Int
  public var totalCents: Int
  public var exclusionReasons: [QueryExclusionReason]

  /// All matched rows in section order.
  public var allItems: [BudgetTransaction] {
    sections.flatMap(\.items)
  }

  public init(
    sections: [TransactionSection], exclusionReasons: [QueryExclusionReason] = []
  ) {
    self.sections = sections
    self.totalCount = sections.reduce(0) { $0 + $1.items.count }
    self.totalCents = sections.reduce(0) { $0 + $1.totalCents }
    self.exclusionReasons = exclusionReasons
  }
}

/// Snapshot context a query runs against. Tombstones suppress stale rows
/// and payee rows provide merge-forwarding — both applied BEFORE filtering
/// so deleted/merged rows never leak into `alive` results.
public struct TransactionQueryContext {
  public var transactions: [BudgetTransaction]
  public var payees: [Payee]
  public var month: BudgetMonth
  public var accounts: [Account]
  public var tombstones: [UUID: Date]
  public var now: Date
  public var calendar: Calendar

  public init(
    transactions: [BudgetTransaction], payees: [Payee] = [],
    month: BudgetMonth = BudgetMonth(monthKey: "2026-12"),
    accounts: [Account] = [], tombstones: [UUID: Date] = [:],
    now: Date = Date(), calendar: Calendar = .current
  ) {
    self.transactions = transactions
    self.payees = payees
    self.month = month
    self.accounts = accounts
    self.tombstones = tombstones
    self.now = now
    self.calendar = calendar
  }
}

// MARK: - Tokenized search index

/// Inverted word-token index rebuilt on snapshot apply and updated
/// incrementally per batch — never a full rescan per keystroke. The index
/// only narrows CANDIDATES (superset by construction); the exact predicate
/// always verifies, so indexed and naive runs agree exactly.
public struct TransactionSearchIndex {
  /// Normalized token → row ids containing it.
  private var tokenToIDs: [String: Set<UUID>] = [:]
  /// Row id → tokens (for incremental removal).
  private var rowTokens: [UUID: Set<String>] = [:]
  /// Row id → precomputed amount variants (prefix scan for amount words).
  private var rowAmounts: [UUID: [String]] = [:]

  public init() {}

  public var rowCount: Int { rowTokens.count }

  public mutating func rebuild(transactions: [BudgetTransaction], payees: [Payee]) {
    tokenToIDs = [:]
    rowTokens = [:]
    rowAmounts = [:]
    // Resolve display names once (memoized forwarding): per-row linear
    // resolution here would be quadratic on large snapshots.
    let byID = Dictionary(payees.map { ($0.id, $0) },
        uniquingKeysWith: { _, new in new })
    var winnerCache: [UUID: String] = [:]
    func displayName(for id: UUID, fallback: String) -> String {
      if let cached = winnerCache[id] { return cached }
      var seen: Set<UUID> = []
      var current: UUID? = id
      var resolved: String? = nil
      while let pid = current, seen.insert(pid).inserted {
        guard let row = byID[pid] else { break }
        if !row.tombstone {
          resolved = row.name
          break
        }
        current = row.mergedInto
      }
      let name = resolved ?? byID[id]?.name ?? fallback
      winnerCache[id] = name
      return name
    }
    for tx in transactions {
      let name: String
      if let pid = tx.payeeID {
        name = displayName(for: pid, fallback: tx.payee)
      } else {
        name = tx.payee
      }
      insert(tx, payeeName: name)
    }
  }

  public mutating func upsert(_ tx: BudgetTransaction, payeeName: String?) {
    remove(id: tx.id)
    insert(tx, payeeName: payeeName)
  }

  public mutating func remove(id: UUID) {
    guard let tokens = rowTokens.removeValue(forKey: id) else { return }
    for token in tokens {
      tokenToIDs[token]?.remove(id)
      if tokenToIDs[token]?.isEmpty == true { tokenToIDs.removeValue(forKey: token) }
    }
    rowAmounts.removeValue(forKey: id)
  }

  private mutating func insert(_ tx: BudgetTransaction, payeeName: String?) {
    let tokens = TransactionQueryEngine.indexTokens(for: tx, payeeName: payeeName)
    rowTokens[tx.id] = tokens
    for token in tokens {
      tokenToIDs[token, default: []].insert(tx.id)
    }
    rowAmounts[tx.id] = TransactionQueryEngine.amountVariants(cents: tx.amountCents)
  }

  /// Candidate row ids matching EVERY query word (superset of exact matches).
  /// `nil` when the text is blank (no index use — scan everything).
  ///
  /// Amount-like words (P0-1): `indexTokens` splits on non-alphanumerics, so
  /// a dotted/signed word ("10.00", "-5") never appears as one token while
  /// the predicate's substring match sees it whole. The amount-prefix scan
  /// runs on the full normalized word, and the text union runs over its
  /// alphanumeric sub-tokens AND-combined with the other words —
  /// tokenization only splits, never deletes alnum chars, so every naive
  /// text hit still contributes its sub-tokens here (superset restored; the
  /// exact predicate verifies).
  func candidates(matching text: String, locale: Locale = .current) -> Set<UUID>? {
    let words = TransactionQueryEngine.queryWords(text, locale: locale)
    guard !words.isEmpty else { return nil }
    var result: Set<UUID>? = nil
    for word in words {
      var ids = Set<UUID>()
      // Words arrive canonicalized by `queryWords` (locale applied once
      // there) — test the canonical shape, never re-normalize.
      if TransactionQueryEngine.isCanonicalAmount(word) {
        for (id, variants) in rowAmounts where variants.contains(where: { $0.hasPrefix(word) }) {
          ids.insert(id)
        }
        // Amount words ALSO match text tokens ("1000" can appear in a note):
        // union the sub-token hits below with the amount scan instead of
        // replacing it. A word with no alphanumeric sub-tokens (punctuation
        // residue like "-.") constrains nothing — skipping it keeps the
        // superset property (the predicate still verifies).
        let subTokens = TransactionQueryEngine.tokenize(word)
        guard !subTokens.isEmpty else { continue }
        var textIDs: Set<UUID>? = nil
        for sub in subTokens {
          var subIDs = Set<UUID>()
          for (token, tokenIDs) in tokenToIDs where token.contains(sub) {
            subIDs.formUnion(tokenIDs)
          }
          if let acc = textIDs {
            textIDs = acc.intersection(subIDs)
          } else {
            textIDs = subIDs
          }
          if textIDs?.isEmpty == true { break }
        }
        ids.formUnion(textIDs ?? [])
      } else {
        for (token, tokenIDs) in tokenToIDs where token.contains(word) {
          ids.formUnion(tokenIDs)
        }
      }
      if let acc = result {
        result = acc.intersection(ids)
      } else {
        result = ids
      }
      if result?.isEmpty == true { return result }
    }
    return result
  }
}

// MARK: - Pure engine

/// Pure `(query, context) -> result` implementation shared by the store, the
/// UI, and insights. `useIndex` selects indexed vs naive linear scan — both
/// paths verify with the same predicate, so fuzz tests assert identical
/// output.
public enum TransactionQueryEngine {
  // MARK: Normalization

  /// Case- + diacritic-folded, trimmed. Both index and predicate fold
  /// identically so "café" matches "CAFE".
  static func fold(_ s: String) -> String {
    s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
  }

  /// Split folded text into word tokens (letters/digits runs).
  static func tokenize(_ folded: String) -> [String] {
    folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
  }

  static func queryWords(_ text: String, locale: Locale = .current) -> [String] {
    let folded = fold(text.trimmingCharacters(in: .whitespacesAndNewlines))
    guard !folded.isEmpty else { return [] }
    // Amount-ish queries keep their punctuation ("10.00", "$10") — the
    // amount matcher strips it. Split mixed queries into words.
    return folded.split(whereSeparator: { $0.isWhitespace }).flatMap { part -> [String] in
      let p = String(part)
      if isAmountLike(p, locale: locale) { return [normalizeAmountWord(p, locale: locale)] }
      return tokenize(p)
    }.filter { !$0.isEmpty }
  }

  /// Currency affixes stripped before amount parsing (the cents parser
  /// rejects them — `$12` is nil there). Leading/trailing whitespace and
  /// currency symbols go; interior symbols invalidate (text path).
  static func stripCurrencyAffixes(_ word: String) -> String {
    var s = word[...]
    while let first = s.first, first.isCurrencySymbol || first.isWhitespace {
      s = s.dropFirst()
    }
    while let last = s.last, last.isCurrencySymbol || last.isWhitespace {
      s = s.dropLast()
    }
    return String(s)
  }

  /// Canonical check on an ALREADY-normalized word (locale-independent):
  /// optional leading "-", digits with at most one ".", at least one digit.
  /// `queryWords` normalizes once with the locale; everything downstream
  /// (candidates, predicate) tests the canonical shape only, so a word like
  /// "10.00" never gets re-read as de-DE grouping on the second pass.
  static func isCanonicalAmount(_ word: String) -> Bool {
    var w = word
    if w.hasPrefix("-") { w.removeFirst() }
    guard !w.isEmpty, w.contains(where: { $0.isNumber }) else { return false }
    var dots = 0
    for c in w {
      if c == "." {
        dots += 1
        if dots > 1 { return false }
      } else if !c.isNumber {
        return false
      }
    }
    return true
  }

  /// Canonical amount spelling for one query word ("€10,00" → "10.00" in
  /// de-DE). Falls back to the currency-stripped word when it is not a
  /// valid amount — `isAmountLike` then rejects it onto the text path.
  /// Normalizes through the shared cents parser (plan 09 §6 locked), so
  /// grouping must validate (`12,34` is text, never an amount).
  static func normalizeAmountWord(_ word: String, locale: Locale = .current) -> String {
    var w = stripCurrencyAffixes(word)
    var negative = false
    if w.hasPrefix("-") {
      negative = true
      w = String(w.dropFirst())
    }
    guard let canonical = Money.canonicalAmountString(w, signed: false, locale: locale) else {
      return stripCurrencyAffixes(word)
    }
    return negative ? "-\(canonical)" : canonical
  }

  static func isAmountLike(_ word: String, locale: Locale = .current) -> Bool {
    var w = stripCurrencyAffixes(word)
    if w.hasPrefix("-") { w.removeFirst() }
    guard !w.isEmpty else { return false }
    guard let canonical = Money.canonicalAmountString(w, signed: false, locale: locale) else {
      return false
    }
    // Canonical form is digits with at most one "." — require at least one
    // digit so punctuation residue (".", "-.") falls to the text path.
    return canonical.contains(where: { $0.isNumber })
  }

  /// Searchable amount spellings for one row: dollars with cents ("10.00"),
  /// whole dollars when exact ("10"), and raw minor units ("1000").
  static func amountVariants(cents: Int) -> [String] {
    let sign = cents < 0 ? "-" : ""
    let a = abs(cents)
    var out = ["\(sign)\(a / 100).\(String(format: "%02d", a % 100))", "\(cents)"]
    if a % 100 == 0 { out.append("\(sign)\(a / 100)") }
    return out
  }

  /// POSIX locale for re-parsing canonical amount spellings (always
  /// "."-decimal, grouping-free after normalization — no locale dependence).
  private static let posixLocale = Locale(identifier: "en_US_POSIX")

  /// Amount-word match on an ALREADY-normalized word (locale-independent —
  /// see `isCanonicalAmount`): the word parsed to cents hits exactly, OR it
  /// is a PREFIX of one spelling (type-as-you-find: "1" finds $10.00, "10."
  /// finds $10.00 but not $100). Parsing goes through the shared cents
  /// parser, so "1000" (grouping) and "1.999" (rounds to 200) match like the
  /// amount fields do.
  static func matchesAmount(cents: Int, word: String) -> Bool {
    guard isCanonicalAmount(word), !word.isEmpty else { return false }
    if let parsed = Money.parseCents(word, signed: true, locale: posixLocale),
      parsed == cents
    {
      return true
    }
    return amountVariants(cents: cents).contains(where: { $0.hasPrefix(word) })
  }

  // MARK: Payee resolution (merge-forwarding, mirrors `BudgetStore.payee(id:)`)

  /// Live payee for a link, following `mergedInto` chains transitively.
  /// Cycles fall back to the named row — same rule as the store.
  public static func resolvedPayee(for id: UUID, in payees: [Payee]) -> Payee? {
    var seen: Set<UUID> = []
    var current: UUID? = id
    while let pid = current, seen.insert(pid).inserted {
      guard let row = payees.first(where: { $0.id == pid }) else { return nil }
      if !row.tombstone { return row }
      current = row.mergedInto
    }
    return payees.first(where: { $0.id == id })
  }

  /// Display name after merge-forwarding: the live winner's spelling, so
  /// rows in months that never rewrote the link still search under it.
  public static func resolvedPayeeName(for tx: BudgetTransaction, in payees: [Payee]) -> String {
    if let pid = tx.payeeID, let live = resolvedPayee(for: pid, in: payees) {
      return live.name
    }
    return tx.payee
  }

  /// Whether the row links (through forwarding) to a favorite payee.
  public static func isFavoritePayee(_ tx: BudgetTransaction, in payees: [Payee]) -> Bool {
    if let pid = tx.payeeID, let live = resolvedPayee(for: pid, in: payees) {
      return !live.tombstone && live.favorite
    }
    return false
  }

  /// Resolved live payee id for id-based filtering (`nil` = unresolved).
  static func resolvedPayeeID(for tx: BudgetTransaction, in payees: [Payee]) -> UUID? {
    guard let pid = tx.payeeID, let live = resolvedPayee(for: pid, in: payees),
      !live.tombstone
    else { return nil }
    return live.id
  }

  // MARK: Index support

  static func indexTokens(for tx: BudgetTransaction, payeeName: String?) -> Set<String> {
    var hay = [payeeName ?? tx.payee, tx.importedName ?? "", tx.note]
    if let check = tx.checkNumber { hay.append(check) }
    var tokens = Set(hay.flatMap { tokenize(fold($0)) })
    for variant in amountVariants(cents: tx.amountCents) {
      tokens.insert(variant)
      // Whole-unit part doubles as a text token ("10" finds "$10.00").
      for part in variant.split(separator: ".").map(String.init) where !part.isEmpty {
        tokens.insert(part)
      }
    }
    return tokens
  }

  // MARK: Predicate

  struct ResolvedRow {
    var tx: BudgetTransaction
    var payeeName: String
    var payeeID: UUID?
    var isFavorite: Bool
    // Folded once per run (never per predicate evaluation).
    var foldedDisplay: String
    var foldedImported: String
    var foldedNote: String
    var foldedCheck: String?
  }

  /// Per-run lookup: id-keyed payees with memoized merge-forwarding, so
  /// resolution is O(1) per row instead of a linear scan per row.
  /// The store caches the base tables per payee-ledger generation (see
  /// `BudgetStore.cachedQueryLookup`); the per-run resolved cache still
  /// memoizes within a run. Struct-copy shares the base tables via CoW.
  public struct Lookup {
    var byID: [UUID: Payee]
    var favorites: Set<UUID>
    var resolvedCache: [UUID: UUID?] = [:]

    init(payees: [Payee]) {
      byID = Dictionary(payees.map { ($0.id, $0) },
        uniquingKeysWith: { _, new in new })
      favorites = Set(payees.filter { !$0.tombstone && $0.favorite }.map(\.id))
    }

    /// Live id after following `mergedInto` chains (transitive,
    /// cycle-safe). `nil` = unknown or deleted-without-forward.
    mutating func resolvedID(for id: UUID) -> UUID? {
      if let cached = resolvedCache[id] { return cached }
      var seen: Set<UUID> = []
      var current: UUID? = id
      var winner: UUID? = nil
      while let pid = current, seen.insert(pid).inserted {
        guard let row = byID[pid] else { break }
        if !row.tombstone {
          winner = pid
          break
        }
        current = row.mergedInto
      }
      // Cycle fallback mirrors `BudgetStore.payee(id:)`: the named row.
      if winner == nil, byID[id] != nil { winner = id }
      resolvedCache[id] = winner
      return winner
    }

    mutating func resolvedRow(for tx: BudgetTransaction) -> ResolvedRow {
      // Display follows the store's `payee(id:)` rule exactly: the resolved
      // row's spelling (even a tombstoned fallback — history keeps its
      // bytes); id-based filtering only admits live winners.
      var liveID: UUID? = nil
      var display = tx.payee
      if let pid = tx.payeeID, let winner = resolvedID(for: pid),
        let row = byID[winner]
      {
        display = row.name
        if !row.tombstone { liveID = winner }
      }
      let favorite = liveID.map { favorites.contains($0) } ?? false
      return ResolvedRow(
        tx: tx, payeeName: display, payeeID: liveID, isFavorite: favorite,
        foldedDisplay: fold(display),
        foldedImported: fold(tx.importedName ?? ""),
        foldedNote: fold(tx.note),
        foldedCheck: tx.checkNumber.map { fold($0) })
    }
  }

  static func resolve(_ tx: BudgetTransaction, in context: TransactionQueryContext) -> ResolvedRow {
    var lookup = Lookup(payees: context.payees)
    return lookup.resolvedRow(for: tx)
  }

  /// Single shared predicate — indexed and naive paths both verify with it.
  /// `words` is the query's token list, computed once per run (never per row)
  /// and already locale-normalized by `queryWords` — the predicate itself is
  /// locale-independent.
  static func matches(
    _ row: ResolvedRow, query: TransactionQuery, words: [String],
    context: TransactionQueryContext, monthRange: ClosedRange<Date>?
  ) -> Bool {
    let tx = row.tx
    // Tombstone suppression: a tombstone at-or-newer than the live version
    // wins (delete holds); a strictly newer live row resurrected (restore
    // wins) and its tombstone is cleared on apply.
    if let buried = context.tombstones[tx.id], buried >= tx.updatedAt { return false }
    switch query.scope {
    case .alive:
      guard tx.deletedAt == nil else { return false }
    case .trash:
      guard tx.deletedAt != nil else { return false }
    case .pendingOnly:
      guard tx.deletedAt == nil, !tx.cleared else { return false }
    }
    switch query.cleared {
    case .all: break
    case .cleared: guard tx.cleared else { return false }
    case .pending: guard !tx.cleared else { return false }
    }
    if let accounts = query.accountIDs {
      // An empty set matches nothing (standardized across all id filters).
      guard !accounts.isEmpty, let id = tx.accountID, accounts.contains(id) else {
        return false
      }
    }
    if let categories = query.categoryIDs {
      // An empty set matches nothing — even with `includeUnassigned`.
      guard !categories.isEmpty else { return false }
      if tx.isSplit {
        let childCats = Set((tx.splits ?? []).compactMap(\.categoryID))
        let hit = !childCats.intersection(categories).isEmpty
        let unassignedHit = query.includeUnassigned
          && (tx.splits ?? []).contains(where: { $0.categoryID == nil })
        guard hit || unassignedHit else { return false }
      } else {
        if let id = tx.categoryID {
          guard categories.contains(id) else { return false }
        } else {
          guard query.includeUnassigned else { return false }
        }
      }
    }
    if let payees = query.payeeIDs {
      // An empty set matches nothing (standardized across all id filters).
      guard !payees.isEmpty, let id = row.payeeID, payees.contains(id) else {
        return false
      }
    }
    if query.onlyFavoritePayees {
      guard row.isFavorite else { return false }
    }
    if let range = monthRange {
      guard range.contains(tx.date) else { return false }
    }
    if let amounts = query.amountRange {
      guard amounts.contains(tx.amountCents) else { return false }
    }
    if query.flags.contains(.hasNote) {
      guard !tx.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return false
      }
    }
    if query.flags.contains(.hasCheck) {
      guard let check = tx.checkNumber, !check.isEmpty else { return false }
    }
    if query.flags.contains(.isSplit) {
      guard tx.isSplit else { return false }
    }
    if query.flags.contains(.transferOnly) {
      guard tx.transferID != nil else { return false }
    }
    if !words.isEmpty {
      for word in words {
        if row.foldedDisplay.contains(word) { continue }
        if !row.foldedImported.isEmpty, row.foldedImported.contains(word) { continue }
        if !row.foldedNote.isEmpty, row.foldedNote.contains(word) { continue }
        // Check numbers match EXACTLY (plan 01 §6 locked: "000123" and
        // "123" are distinct) — never substring. Amount-like words still
        // reach check tokens through the amount lane below when the amount
        // itself matches; the check lane stays exact.
        if let check = row.foldedCheck, check == word { continue }
        if isCanonicalAmount(word),
          matchesAmount(cents: tx.amountCents, word: word)
        {
          continue
        }
        return false
      }
    }
    return true
  }

  // MARK: Run

  static func monthRange(
    for filter: DateRangeFilter?, context: TransactionQueryContext
  ) -> ClosedRange<Date>? {
    guard let filter else { return nil }
    switch filter {
    case .month(let key):
      return monthRange(monthKey: key, calendar: context.calendar)
    case .last30Days:
      let end = context.now
      let start = context.calendar.date(byAdding: .day, value: -30, to: end) ?? end
      return start...end
    case .last90Days:
      let end = context.now
      let start = context.calendar.date(byAdding: .day, value: -90, to: end) ?? end
      return start...end
    case .custom(let range):
      return range
    }
  }

  /// ClosedRange of days in "2026-12" (`nil` for malformed keys).
  public static func monthRange(monthKey: String, calendar: Calendar) -> ClosedRange<Date>? {
    let parts = monthKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return nil }
    // Fail closed downstream: reject impossible months deterministically
    // instead of depending on per-calendar leniency.
    guard parts[0] >= 1, (1...12).contains(parts[1]) else { return nil }
    var comps = DateComponents()
    comps.year = parts[0]
    comps.month = parts[1]
    comps.day = 1
    guard let start = calendar.date(from: comps),
      let next = calendar.date(byAdding: .month, value: 1, to: start)
    else { return nil }
    return start...(next.addingTimeInterval(-1))
  }

  static func comparator(for sort: TransactionSort) -> (ResolvedRow, ResolvedRow) -> Bool {
    switch sort {
    case .dateDesc:
      return {
        if $0.tx.date != $1.tx.date { return $0.tx.date > $1.tx.date }
        return $0.tx.id.uuidString < $1.tx.id.uuidString
      }
    case .dateAsc:
      return {
        if $0.tx.date != $1.tx.date { return $0.tx.date < $1.tx.date }
        return $0.tx.id.uuidString < $1.tx.id.uuidString
      }
    case .amountDesc:
      return {
        if $0.tx.amountCents != $1.tx.amountCents { return $0.tx.amountCents > $1.tx.amountCents }
        if $0.tx.date != $1.tx.date { return $0.tx.date > $1.tx.date }
        return $0.tx.id.uuidString < $1.tx.id.uuidString
      }
    case .amountAsc:
      return {
        if $0.tx.amountCents != $1.tx.amountCents { return $0.tx.amountCents < $1.tx.amountCents }
        if $0.tx.date != $1.tx.date { return $0.tx.date > $1.tx.date }
        return $0.tx.id.uuidString < $1.tx.id.uuidString
      }
    case .payeeAZ:
      // Folded names are cached per row (never re-folded per comparison).
      return {
        if $0.foldedDisplay != $1.foldedDisplay { return $0.foldedDisplay < $1.foldedDisplay }
        if $0.tx.date != $1.tx.date { return $0.tx.date > $1.tx.date }
        return $0.tx.id.uuidString < $1.tx.id.uuidString
      }
    }
  }

  public static func run(
    query: TransactionQuery, context: TransactionQueryContext,
    index: TransactionSearchIndex? = nil,
    baseLookup: Lookup? = nil,
    locale: Locale = .current,
    includeExclusionReasons: Bool = true,
    txByID: [UUID: BudgetTransaction]? = nil
  ) -> TransactionQueryResult {
    let range = monthRange(for: query.dateRange, context: context)
    // Malformed month keys fail CLOSED (empty result), never open: a
    // `.month` filter that does not parse must not silently unbind the date
    // dimension. Other ranges cannot be malformed (concrete values).
    if case .month(let key) = query.dateRange,
      monthRange(monthKey: key, calendar: context.calendar) == nil
    {
      var scopeLookup = baseLookup ?? Lookup(payees: context.payees)
      let scopeOnly = TransactionQuery(
        scope: query.scope, sort: .dateDesc, groupBy: .day)
      let scopeNonEmpty = context.transactions.contains {
        let row = scopeLookup.resolvedRow(for: $0)
        return matches(
          row, query: scopeOnly, words: [], context: context, monthRange: nil)
      }
      return TransactionQueryResult(
        sections: [], exclusionReasons: scopeNonEmpty ? [.dates] : [])
    }
    let words = queryWords(query.text, locale: locale)
    var lookup = baseLookup ?? Lookup(payees: context.payees)
    func test(_ tx: BudgetTransaction) -> ResolvedRow? {
      let row = lookup.resolvedRow(for: tx)
      return matches(
        row, query: query, words: words, context: context, monthRange: range)
        ? row : nil
    }
    let rows: [ResolvedRow]
    if let index, let ids = index.candidates(matching: query.text, locale: locale) {
      // Indexed path: resolve + verify candidates only. `txByID` keeps the
      // per-row cost off the full snapshot (the store caches it across
      // keystrokes; the naive path builds nothing).
      // Last-wins on duplicate ids (derived cache only; stores keep the invariant).
      let byID = txByID ?? Dictionary(
        context.transactions.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
      var out: [ResolvedRow] = []
      out.reserveCapacity(ids.count)
      for id in ids {
        if let tx = byID[id], let row = test(tx) { out.append(row) }
      }
      rows = out
    } else {
      rows = context.transactions.compactMap { test($0) }
    }
    let sorted = rows.sorted(by: comparator(for: query.sort))
    let sections = group(sorted, query: query, context: context)
    let reasons =
      includeExclusionReasons
      ? exclusionReasons(
        query: query, context: context, words: words, matched: sorted.count,
        lookup: &lookup, locale: locale)
      : []
    return TransactionQueryResult(
      sections: sections, exclusionReasons: reasons)
  }

  // MARK: Grouping

  static func categoryName(for id: UUID?, in month: BudgetMonth) -> String {
    guard let id else { return "No category" }
    for group in month.groups {
      if let match = group.categories.first(where: { $0.id == id }) { return match.name }
    }
    return "No category"
  }

  static func accountName(for id: UUID?, in accounts: [Account]) -> String {
    guard let id, let match = accounts.first(where: { $0.id == id && !$0.tombstone }) else {
      return "No account"
    }
    return match.nickname
  }

  /// Day-section title shared by the view and snapshot harnesses:
  /// Today / Yesterday / "EEEE, MMM d" — the same wording the register
  /// used before the query lane.
  public static func dayTitle(for date: Date, calendar: Calendar) -> String {
    if calendar.isDateInToday(date) { return "Today" }
    if calendar.isDateInYesterday(date) { return "Yesterday" }
    let comps = calendar.dateComponents([.weekday, .month, .day], from: date)
    // `DateFormatter` is not thread-safe and `calendar` is caller-set per
    // call: serialize all access (queries may run off the main thread).
    dayFormatterLock.lock()
    defer { dayFormatterLock.unlock() }
    let fmt = Self.dayFormatter
    fmt.calendar = calendar
    var parts: [String] = []
    if let w = comps.weekday {
      parts.append(fmt.weekdaySymbols[(w - 1 + 7) % 7])
    }
    if let m = comps.month, let d = comps.day {
      parts.append("\(fmt.monthSymbols[m - 1]) \(d)")
    }
    return parts.joined(separator: ", ")
  }

  private static let dayFormatterLock = NSLock()

  /// Shared section-title formatter (perf): one instance, autoupdating
  /// locale, caller-set calendar — never an allocation per section.
  private static let dayFormatter: DateFormatter = {
    let fmt = DateFormatter()
    fmt.locale = Locale.autoupdatingCurrent
    return fmt
  }()

  static func group(
    _ sorted: [ResolvedRow], query: TransactionQuery, context: TransactionQueryContext
  ) -> [TransactionSection] {
    switch query.groupBy {
    case .day:
      let grouped = Dictionary(grouping: sorted) { row in
        context.calendar.startOfDay(for: row.tx.date)
      }
      var days = grouped.map { (date: $0.key, rows: $0.value) }
      switch query.sort {
      case .dateAsc:
        days.sort { $0.date < $1.date }
      default:
        days.sort { $0.date > $1.date }
      }
      return days.map { day in
        TransactionSection(
          id: "day-\(day.date.timeIntervalSince1970)",
          title: dayTitle(for: day.date, calendar: context.calendar),
          items: day.rows.map(\.tx))
      }
    case .payee:
      let grouped = Dictionary(grouping: sorted) {
        $0.payeeID?.uuidString ?? "name-\(fold($0.payeeName))"
      }
      return grouped.map { _, rows in
        TransactionSection(
          id: "payee-\(rows[0].payeeID?.uuidString ?? "name-\(fold(rows[0].payeeName))")",
          title: rows[0].payeeName,
          items: rows.map(\.tx))
      }.sorted { fold($0.title) < fold($1.title) }
    case .category:
      // Category sections follow the month's group order (unassigned last).
      var order: [UUID: Int] = [:]
      var i = 0
      for group in context.month.groups {
        for cat in group.categories {
          order[cat.id] = i
          i += 1
        }
      }
      let grouped = Dictionary(grouping: sorted) { $0.tx.categoryID?.uuidString ?? "none" }
      return grouped.map { _, rows in
        TransactionSection(
          id: "cat-\(rows[0].tx.categoryID?.uuidString ?? "none")",
          title: categoryName(for: rows[0].tx.categoryID, in: context.month),
          items: rows.map(\.tx))
      }.sorted {
        let ao = $0.id == "cat-none" ? Int.max : order[UUID(uuidString: String($0.id.dropFirst(4))) ?? UUID()] ?? Int.max
        let bo = $1.id == "cat-none" ? Int.max : order[UUID(uuidString: String($1.id.dropFirst(4))) ?? UUID()] ?? Int.max
        if ao != bo { return ao < bo }
        return fold($0.title) < fold($1.title)
      }
    case .account:
      var order: [UUID: Int] = [:]
      for (idx, acct) in context.accounts.enumerated() { order[acct.id] = idx }
      let grouped = Dictionary(grouping: sorted) { $0.tx.accountID?.uuidString ?? "none" }
      return grouped.map { _, rows in
        TransactionSection(
          id: "acct-\(rows[0].tx.accountID?.uuidString ?? "none")",
          title: accountName(for: rows[0].tx.accountID, in: context.accounts),
          items: rows.map(\.tx))
      }.sorted {
        let aid = $0.id == "acct-none" ? nil : UUID(uuidString: String($0.id.dropFirst(5)))
        let bid = $1.id == "acct-none" ? nil : UUID(uuidString: String($1.id.dropFirst(5)))
        let ao = aid.flatMap { order[$0] } ?? Int.max
        let bo = bid.flatMap { order[$0] } ?? Int.max
        if ao != bo { return ao < bo }
        return fold($0.title) < fold($1.title)
      }
    }
  }

  // MARK: Exclusion reasons

  /// Dimensions that, applied ALONE on top of the scope, empty a non-empty
  /// scope set. Empty when the result (or the scope itself) is non-empty.
  static func exclusionReasons(
    query: TransactionQuery, context: TransactionQueryContext, words: [String],
    matched: Int, lookup: inout Lookup, locale: Locale = .current
  ) -> [QueryExclusionReason] {
    guard matched == 0 else { return [] }
    let scopeOnly = TransactionQuery(
      scope: query.scope, sort: .dateDesc, groupBy: .day)
    let range: ClosedRange<Date>? = nil
    var scopeRows: [ResolvedRow] = []
    scopeRows.reserveCapacity(context.transactions.count)
    for tx in context.transactions {
      let row = lookup.resolvedRow(for: tx)
      if matches(
        row, query: scopeOnly, words: [], context: context, monthRange: range)
      {
        scopeRows.append(row)
      }
    }
    guard !scopeRows.isEmpty else { return [] }
    var reasons: [QueryExclusionReason] = []
    func empties(_ make: (inout TransactionQuery) -> Void) -> Bool {
      var q = scopeOnly
      make(&q)
      let w = q.text.isEmpty ? [] : queryWords(q.text, locale: locale)
      let r = monthRange(for: q.dateRange, context: context)
      return !scopeRows.contains(where: {
        matches($0, query: q, words: w, context: context, monthRange: r)
      })
    }
    let hasText = !words.isEmpty
    if hasText, empties({ $0.text = query.text }) { reasons.append(.text) }
    if query.accountIDs != nil, empties({ $0.accountIDs = query.accountIDs }) {
      reasons.append(.accounts)
    }
    if query.categoryIDs != nil,
      empties({
        $0.categoryIDs = query.categoryIDs
        $0.includeUnassigned = query.includeUnassigned
      })
    {
      reasons.append(.categories)
    }
    if query.payeeIDs != nil || query.onlyFavoritePayees,
      empties({
        $0.payeeIDs = query.payeeIDs
        $0.onlyFavoritePayees = query.onlyFavoritePayees
      })
    {
      reasons.append(.payees)
    }
    if query.cleared != .all, empties({ $0.cleared = query.cleared }) {
      reasons.append(.cleared)
    }
    if query.dateRange != nil, empties({ $0.dateRange = query.dateRange }) {
      reasons.append(.dates)
    }
    if query.amountRange != nil, empties({ $0.amountRange = query.amountRange }) {
      reasons.append(.amounts)
    }
    if !query.flags.isEmpty, empties({ $0.flags = query.flags }) {
      reasons.append(.flags)
    }
    return reasons
  }
}

// MARK: - Bulk selection (stable across requeries)

/// Id-based multi-select. The set survives filter changes and sync pages
/// (ids are stable); call `prune(keeping:)` after a page apply to drop ids
/// whose rows are gone.
public struct BulkSelection: Equatable {
  /// Bulk selection cap (plan 12 §6): never more than 200 rows, matching
  /// the store's chunked writes — a select-all can never build a giant
  /// batch. `toggle`/`select` refuse past the cap; `selectAll` truncates.
  public static let cap = 200
  public private(set) var ids: Set<UUID>

  public init(ids: Set<UUID> = []) {
    // Sorted before truncating: `Set` iteration order is nondeterministic,
    // so a bare `prefix(cap)` would keep a different subset every launch.
    self.ids = Set(ids.sorted(by: { $0.uuidString < $1.uuidString }).prefix(Self.cap))
  }

  public var count: Int { ids.count }
  public var isEmpty: Bool { ids.isEmpty }
  public var isFull: Bool { ids.count >= Self.cap }

  @discardableResult
  public mutating func select(_ id: UUID) -> Bool {
    if ids.contains(id) { return true }
    guard !isFull else { return false }
    ids.insert(id)
    return true
  }

  public mutating func unselect(_ id: UUID) { ids.remove(id) }

  @discardableResult
  public mutating func toggle(_ id: UUID) -> Bool {
    if ids.contains(id) {
      ids.remove(id)
      return true
    }
    return select(id)
  }

  /// Union every unselected id in result order (skipping the ones already
  /// held): a second tap with an overlapping page keeps growing instead of
  /// re-prefixing from 0 and no-op-ing when the head is already selected.
  public mutating func selectAll(in result: TransactionQueryResult) {
    for id in result.allItems.map(\.id) {
      if isFull { break }
      select(id)
    }
  }

  public mutating func removeAll() { ids.removeAll() }

  /// Back-compat alias (plan 09 call sites).
  public mutating func clear() { ids.removeAll() }

  public mutating func remove(_ id: UUID) { ids.remove(id) }

  /// Drop ids with no live row left (post-sync hygiene). Selection NEVER
  /// shrinks on requery — only this explicit call prunes.
  public mutating func prune(keeping aliveIDs: Set<UUID>) {
    ids.formIntersection(aliveIDs)
  }
}

/// Inverse of one bulk edit: a single batch that restores prior values.
public struct BulkUndo {
  public var cleared: [UUID: Bool] = [:]
  public var categories: [UUID: UUID?] = [:]
  public var accounts: [UUID: UUID?] = [:]
  public var restoreIDs: [UUID] = []
  public var trashIDs: [UUID] = []
  public var appliedCount: Int = 0

  public init() {}
}

// MARK: - Recent searches (per-device, local-only)

/// Last 10 search strings, most-recent first. Backed by UserDefaults —
/// never synced, never leaves the device. Cap 10 (plan 09 §6 locked).
public struct RecentSearches {
  public static let cap = 10
  /// The app's production key. Pinned by test — renaming orphans stored
  /// recents on every device, so change it only with a migration.
  public static let appKey = "den.dollar.recentSearches"

  private let defaults: UserDefaults
  let key: String

  public init(
    userDefaults: UserDefaults = .standard, key: String = Self.appKey
  ) {
    self.defaults = userDefaults
    self.key = key
  }

  public var items: [String] {
    defaults.stringArray(forKey: key) ?? []
  }

  public mutating func record(_ query: String) {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    var next = items.filter { $0 != trimmed }
    next.insert(trimmed, at: 0)
    defaults.set(Array(next.prefix(Self.cap)), forKey: key)
  }

  public mutating func clear() {
    defaults.removeObject(forKey: key)
  }
}
