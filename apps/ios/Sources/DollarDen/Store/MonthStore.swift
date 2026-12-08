import Foundation

// MARK: - Multi-month history, rollover, and month navigation (plan 10)
//
// `BudgetStore` owns one month file (`budget-<monthKey>.json`); `MonthStore`
// coordinates the household ledger: every month addressable, rollover an
// explicit reviewable event, closed months locally immutable (remote
// pre-close writes still converge data-wise — offline-first LWW; the
// descriptor stays closed and the gateway rejects local edits), offline-first.
// Descriptors sync as the blind `month` envelope (LWW; closed-wins-on-tie).
// The outbox stays account-wide (plan 00); month files stay per-month.
// NOTE: the closed guard is iOS-only today — the web client has no month
// freeze yet, so cross-client close/reopen is a release-time parity check
// (see the release note follow-ups).
// Descriptor list grows one entry per month (no cap — a decade is ~120
// small rows, negligible next to snapshots).

/// Lifecycle of one month file.
public enum MonthState: String, Codable, Equatable {
  /// Rollover-created, not yet confirmed. Editable (adjust before confirm),
  /// visible with a draft badge; the full switcher UX is plan 11's lane.
  case draft
  /// Live month. Editable.
  case open
  /// Frozen: the coordinator rejects edits with a typed error (reopen to
  /// adjust; the reopen is audited).
  case closed
}

/// One addressable month: state transitions ride the blind `month` envelope.
public struct MonthDescriptor: Codable, Equatable, Identifiable {
  public var id: String { monthKey }
  public var monthKey: String  // "2026-12"
  public var state: MonthState
  public var createdAt: Date
  public var closedAt: Date?
  /// Source month when created by rollover (creation-race convergence key).
  public var rolloverFrom: String?
  /// LWW clock for descriptor sync. Bumped on every local transition.
  public var updatedAt: Date
  /// Reopen audit (who/when): set on reopen, cleared on close.
  public var reopenedAt: Date?
  public var reopenedBy: String?

  public init(
    monthKey: String, state: MonthState = .open, createdAt: Date = Date(),
    closedAt: Date? = nil, rolloverFrom: String? = nil,
    updatedAt: Date = Date(), reopenedAt: Date? = nil, reopenedBy: String? = nil
  ) {
    self.monthKey = monthKey
    self.state = state
    self.createdAt = createdAt
    self.closedAt = closedAt
    self.rolloverFrom = rolloverFrom
    self.updatedAt = updatedAt
    self.reopenedAt = reopenedAt
    self.reopenedBy = reopenedBy
  }

  private enum CodingKeys: String, CodingKey {
    case monthKey, state, createdAt, closedAt, rolloverFrom, updatedAt,
      reopenedAt, reopenedBy
  }

  /// Tolerant decode: pre-10 descriptors (only the month files existed)
  /// materialize as open months created at decode time. Missing `updatedAt`
  /// defaults to `.distantPast` (not wall-clock) so any real transition
  /// wins LWW instead of a decode-time stamp beating it.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    monthKey = try c.decode(String.self, forKey: .monthKey)
    state = try c.decodeIfPresent(MonthState.self, forKey: .state) ?? .open
    createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    closedAt = try c.decodeIfPresent(Date.self, forKey: .closedAt)
    rolloverFrom = try c.decodeIfPresent(String.self, forKey: .rolloverFrom)
    updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
    reopenedAt = try c.decodeIfPresent(Date.self, forKey: .reopenedAt)
    reopenedBy = try c.decodeIfPresent(String.self, forKey: .reopenedBy)
  }
}

/// Typed edit rejection (plan 10 §4.3): closed months are immutable through
/// the coordinator.
public enum MonthEditError: Error, Equatable {
  case monthClosed(monthKey: String)
  case unknownMonth(monthKey: String)
}

/// One category's carried leftover in a rollover preview.
public struct CarriedAmount: Equatable {
  public var categoryID: UUID
  public var name: String
  /// `max(0, remaining)` for carryover categories, else 0.
  public var amount: Int

  public init(categoryID: UUID, name: String, amount: Int) {
    self.categoryID = categoryID
    self.name = name
    self.amount = amount
  }
}

/// Rollover preview (plan 10 §2): reviewable before the month goes live.
public struct RolloverPreview: Equatable {
  public var sourceMonthKey: String
  public var newMonthKey: String
  public var carried: [CarriedAmount]
  public var carriedTotal: Int { carried.reduce(0) { $0 + $1.amount } }
  /// Source month's held-for-next-month total (plan 05 `buffered`): moves
  /// into the new month's available.
  public var heldIncomeTotal: Int
  /// New month's derived planned income (cloned expectations, holds released).
  public var newPlannedIncome: Int

  public init(
    sourceMonthKey: String, newMonthKey: String,
    carried: [CarriedAmount] = [], heldIncomeTotal: Int = 0,
    newPlannedIncome: Int = 0
  ) {
    self.sourceMonthKey = sourceMonthKey
    self.newMonthKey = newMonthKey
    self.carried = carried
    self.heldIncomeTotal = heldIncomeTotal
    self.newPlannedIncome = newPlannedIncome
  }
}

/// Month arithmetic on "2026-12" keys (`nil` for malformed keys).
/// Only strict `YYYY-MM` (`SyncEngine.isValidMonthKey`) shifts — anything
/// else (including month 00/13 or path separators) is nil before it can
/// name files, cursors, or version-map keys.
public enum MonthKeys {
  public static func next(_ monthKey: String, calendar: Calendar = .current) -> String? {
    guard SyncEngine.isValidMonthKey(monthKey) else { return nil }
    return shift(monthKey, by: 1, calendar: calendar)
  }

  public static func previous(_ monthKey: String, calendar: Calendar = .current) -> String? {
    guard SyncEngine.isValidMonthKey(monthKey) else { return nil }
    return shift(monthKey, by: -1, calendar: calendar)
  }

  private static func shift(
    _ monthKey: String, by months: Int, calendar: Calendar
  ) -> String? {
    let parts = monthKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return nil }
    var comps = DateComponents()
    comps.year = parts[0]
    comps.month = parts[1]
    comps.day = 1
    guard let start = calendar.date(from: comps),
      let shifted = calendar.date(byAdding: .month, value: months, to: start)
    else { return nil }
    let out = calendar.dateComponents([.year, .month], from: shifted)
    guard let y = out.year, let m = out.month else { return nil }
    return String(format: "%04d-%02d", y, m)
  }
}

/// Coordinator over per-month `BudgetStore` snapshots (plan 10 §3).
///
/// - Descriptor list + per-month activity/version maps persist in the
///   household file `months.json` (tolerant load: corrupt files move aside).
///   The list grows one entry per month (no cap — negligible next to
///   snapshots).
/// - Snapshot cache is LRU (cap 6 months in memory); stores persist on every
///   mutation, so eviction just drops the reference.
/// - `open` replays that month's deferred queue on first open (idempotent,
///   returns newly-applied for per-month activity).
/// - Mutations go through `edit`, which rejects closed months with a typed
///   error. Closed means LOCALLY immutable: remote pre-close writes still
///   converge data-wise via LWW (offline-first), while the descriptor stays
///   closed and the gateway keeps rejecting local edits. `BudgetStore`
///   itself stays single-month (its `isClosed` flag is the UI badge + reload
///   state; enforcement lives here).
/// - `monthVersions` is a real decision input, not telemetry: `applyMonthBatch`
///   skips rows whose version is already known-newer-or-equal (envelope-level
///   dedupe alongside the LWW merge), and every local transition bumps it.
@MainActor
public final class MonthStore: ObservableObject {
  /// Max live snapshots in memory (plan 10 §3: ~6).
  public static let cacheCap = 6

  @Published public private(set) var descriptors: [MonthDescriptor] = []
  /// Per-month activity: last successful apply/replay wall time + total
  /// applied envelopes. Independent per month — a page for month A never
  /// touches month B's entry ("never block" observability).
  public private(set) var monthActivity: [String: Date] = [:]
  public private(set) var monthAppliedCounts: [String: Int] = [:]
  /// Per-month last-seen descriptor version (updatedAt ISO): creation-race
  /// + replay decisions read this, never a global cursor.
  public private(set) var monthVersions: [String: String] = [:]

  public let directoryURL: URL
  private let outbox: OutboxStore
  private let engine: SyncEngine
  private var cache: [String: BudgetStore] = [:]
  private var lruOrder: [String] = []

  private var ledgerURL: URL {
    directoryURL.appendingPathComponent("months.json")
  }

  private struct MonthLedger: Codable {
    var descriptors: [MonthDescriptor]
    var activity: [String: Date]
    var appliedCounts: [String: Int]
    var versions: [String: String]

    init(
      descriptors: [MonthDescriptor] = [], activity: [String: Date] = [:],
      appliedCounts: [String: Int] = [:], versions: [String: String] = [:]
    ) {
      self.descriptors = descriptors
      self.activity = activity
      self.appliedCounts = appliedCounts
      self.versions = versions
    }

    private enum CodingKeys: String, CodingKey {
      case descriptors, activity, appliedCounts, versions
    }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      descriptors = try c.decodeIfPresent([MonthDescriptor].self, forKey: .descriptors) ?? []
      activity = try c.decodeIfPresent([String: Date].self, forKey: .activity) ?? [:]
      appliedCounts =
        try c.decodeIfPresent([String: Int].self, forKey: .appliedCounts) ?? [:]
      versions = try c.decodeIfPresent([String: String].self, forKey: .versions) ?? [:]
    }
  }

  public init(directory: URL, outbox: OutboxStore, engine: SyncEngine) {
    self.directoryURL = directory
    self.outbox = outbox
    self.engine = engine
    loadLedger()
  }

  // MARK: - Descriptors

  public func descriptor(for monthKey: String) -> MonthDescriptor? {
    descriptors.first(where: { $0.monthKey == monthKey })
  }

  public var sortedMonthKeys: [String] {
    descriptors.map(\.monthKey).sorted()
  }

  // MARK: - Open + LRU cache

  /// Snapshot for `monthKey`, replaying its deferred queue on first open.
  /// Missing months materialize empty (never fabricated with zeros — the
  /// empty-plan state); unknown months gain an `open` descriptor.
  /// Closed months open read-only (`store.isClosed == true`).
  /// Malformed keys throw `unknownMonth` before touching the filesystem
  /// (path-traversal guard — hostile keys never name files).
  public func open(_ monthKey: String) async throws -> BudgetStore {
    guard SyncEngine.isValidMonthKey(monthKey) else {
      throw MonthEditError.unknownMonth(monthKey: monthKey)
    }
    if let hit = cache[monthKey] {
      touch(monthKey)
      return hit
    }
    let store = BudgetStore(monthKey: monthKey, directory: directoryURL, outbox: outbox)
    let isClosed = descriptor(for: monthKey)?.state == .closed
    if store.isClosed != isClosed {
      store.setClosedFlag(isClosed)
    }
    cache[monthKey] = store
    touch(monthKey)
    evictIfNeeded()
    // Deferred replay is idempotent (LWW appliers tolerate re-application),
    // so a crash between apply and queue-delete retries safely. Returns
    // newly-applied only, attributed to THIS month (never the router).
    store.registerSyncEntities(on: engine)
    registerHouseholdSyncEntities(on: engine)
    let applied = (try? await engine.replayDeferred(monthKey: monthKey, store: store)) ?? 0
    if applied > 0 {
      noteActivity(monthKey: monthKey, applied: applied)
    }
    if descriptor(for: monthKey) == nil {
      var d = MonthDescriptor(monthKey: monthKey)
      d.updatedAt = Date()
      descriptors.append(d)
      monthVersions[monthKey] = SyncEngine.v2ISO.string(from: d.updatedAt)
      persistLedger()
      outbox.append(.month(d), monthKey: "")
    }
    return store
  }

  /// Navigation entry point for the month switcher (P1-4): future unknowns
  /// route through rollover instead of materializing empty. Past unknowns
  /// (or months with no predecessor) still materialize empty via `open`.
  /// Returns the snapshot for `monthKey` — a `.draft` when rollover created
  /// it, so the `RolloverPreviewCard` is reachable from a real path.
  public func openForNavigation(_ monthKey: String) async throws -> BudgetStore {
    guard SyncEngine.isValidMonthKey(monthKey) else {
      throw MonthEditError.unknownMonth(monthKey: monthKey)
    }
    if descriptor(for: monthKey) != nil {
      return try await open(monthKey)
    }
    let maxKey = sortedMonthKeys.max()
    let isFuture = maxKey.map { monthKey > $0 } ?? false
    if isFuture, let prevKey = MonthKeys.previous(monthKey),
      descriptor(for: prevKey) != nil
    {
      return try await createNextMonth(from: prevKey)
    }
    return try await open(monthKey)
  }

  private func touch(_ monthKey: String) {
    lruOrder.removeAll(where: { $0 == monthKey })
    lruOrder.append(monthKey)
  }

  private func evictIfNeeded() {
    while lruOrder.count > Self.cacheCap, let oldest = lruOrder.first {
      lruOrder.removeFirst()
      cache.removeValue(forKey: oldest)
    }
  }

  /// Test seam: which months are live in memory, oldest first.
  var cachedMonthKeys: [String] { lruOrder }

  // MARK: - Editing gateway

  /// The only mutation path for managed months. Closed months throw
  /// `MonthEditError.monthClosed`; unknown months open first (empty plan).
  /// The work closure is MainActor-isolated, so store calls inside read
  /// synchronously (the gateway already hopped).
  public func edit<T>(
    _ monthKey: String, work: @MainActor (BudgetStore) throws -> T
  ) async throws -> T {
    if descriptor(for: monthKey)?.state == .closed {
      throw MonthEditError.monthClosed(monthKey: monthKey)
    }
    let store = try await open(monthKey)
    return try work(store)
  }

  // MARK: - Rollover

  /// Reviewable rollover computation (no writes): structure preview for the
  /// month after `sourceKey`.
  public func previewRollover(from sourceKey: String) async throws -> RolloverPreview? {
    guard let nextKey = MonthKeys.next(sourceKey) else { return nil }
    let source = try await open(sourceKey)
    return Self.previewRollover(source: source, newMonthKey: nextKey)
  }

  static func previewRollover(source: BudgetStore, newMonthKey: String) -> RolloverPreview {
    var carried: [CarriedAmount] = []
    for group in source.month.groups {
      for cat in group.categories where cat.carryover {
        let amount = max(0, cat.planned - cat.spent)
        if amount > 0 {
          carried.append(CarriedAmount(categoryID: cat.id, name: cat.name, amount: amount))
        }
      }
    }
    // Holds release into the new month: every live expectation clones
    // unheld, so the new income is the full expected sum. Scalar-only
    // sources (no rows) carry the scalar itself (P0-2) — otherwise rollover
    // would zero legacy income.
    let newPlannedIncome =
      source.liveExpectations.isEmpty
      ? source.month.plannedIncome
      : source.liveExpectations.reduce(0) { $0 + $1.expectedAmount }
    return RolloverPreview(
      sourceMonthKey: source.month.monthKey, newMonthKey: newMonthKey,
      carried: carried, heldIncomeTotal: source.heldForNextMonthTotal,
      newPlannedIncome: newPlannedIncome)
  }

  /// Create the next month as a `draft` (idempotent: an existing descriptor
  /// for the next key converges — creation-race safe). Structure clones
  /// with preserved ids (groups/planned/fund flags/expectations), zero
  /// actuals: spent reset, carryover added to draft planned, holds released.
  /// Fund→account assignments do NOT carry (locations are month-local).
  /// Enqueues the descriptor + cloned expectation/fund rows for sync.
  @discardableResult
  public func createNextMonth(from sourceKey: String) async throws -> BudgetStore {
    guard let nextKey = MonthKeys.next(sourceKey) else {
      throw MonthEditError.unknownMonth(monthKey: sourceKey)
    }
    if descriptor(for: nextKey) != nil {
      // Idempotent draft creation: the second creator converges onto the
      // existing descriptor instead of duplicating structure.
      return try await open(nextKey)
    }
    let source = try await open(sourceKey)
    let preview = Self.previewRollover(source: source, newMonthKey: nextKey)
    let carriedByID = Dictionary(
      preview.carried.map { ($0.categoryID, $0.amount) },
      uniquingKeysWith: { _, new in new })
    let groups = source.month.groups.map { group in
      CategoryGroup(
        id: group.id, name: group.name,
        categories: group.categories.map { cat in
          BudgetCategory(
            id: cat.id, name: cat.name,
            planned: cat.planned + (carriedByID[cat.id] ?? 0), spent: 0,
            carryover: cat.carryover, isHidden: cat.isHidden)
        })
    }
    let draft = BudgetStore(monthKey: nextKey, directory: directoryURL, outbox: outbox)
    draft.coordinatorReplaceStructure(groups: groups, plannedIncome: preview.newPlannedIncome)
    // Clone expectations with CONTENT-keyed deterministic ids (P1-2): the key
    // is stable content (category + normalized name + amount + date), NOT the
    // source row id — so two devices that independently created same-content
    // rows converge to one draft row after exchange instead of duplicating.
    // Holds release on clone.
    var expectationWrites: [(change: OutboxChange, monthKey: String)] = []
    var clonesByID: [UUID: IncomeExpectation] = [:]
    for row in source.liveExpectations {
      let normName = row.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let dateKey = row.expectedDate.map { String(Int($0.timeIntervalSince1970)) } ?? "any"
      let contentKey =
        "\(nextKey):\(row.incomeCategoryID.uuidString):\(normName):\(row.expectedAmount):\(dateKey)"
      let cloneID = DeterministicID.uuid(domain: "income-expectation-roll", key: contentKey)
      let clone = IncomeExpectation(
        id: cloneID,
        incomeCategoryID: row.incomeCategoryID, monthKey: nextKey,
        name: row.name, expectedAmount: row.expectedAmount,
        expectedDate: row.expectedDate, scheduleID: row.scheduleID,
        heldForNextMonth: false, tombstone: false, updatedAt: Date())
      if let existing = clonesByID[cloneID] {
        // Same-content dupes within one source (independent creation before
        // sync): newest wins, matching LWW.
        if row.updatedAt > existing.updatedAt { clonesByID[cloneID] = clone }
      } else {
        clonesByID[cloneID] = clone
      }
    }
    let clonedExpectations = Array(clonesByID.values)
    for clone in clonedExpectations {
      expectationWrites.append((.incomeExpectation(clone), nextKey))
    }
    draft.coordinatorAppendExpectations(clonedExpectations)
    // Scalar-only source (P0-2 row-consistency): materialize the scalar as
    // the draft's canonical expectation row when an income category exists
    // (otherwise the scalar path stays — same as the source).
    if clonedExpectations.isEmpty, preview.newPlannedIncome > 0,
      let scalarRow = draft.coordinatorMaterializeScalarIncome(amount: preview.newPlannedIncome)
    {
      expectationWrites.append((.incomeExpectation(scalarRow), nextKey))
    }
    // Clone fund flags (not assignments — locations are month-local).
    var fundWrites: [(change: OutboxChange, monthKey: String)] = []
    var clonedFunds: [FundState] = []
    for state in source.fundStates where state.isFund && !state.tombstone {
      var clone = state
      clone.updatedAt = Date()
      clonedFunds.append(clone)
      fundWrites.append((.fund(clone), nextKey))
    }
    draft.coordinatorAppendFundStates(clonedFunds)
    // Announce the draft's structure alongside the descriptor (P1-3): without
    // this, a peer opening the draft month has no `.structure` page and sees
    // an empty plan until a later edit enqueues one. Row envelopes (above)
    // carry amounts; this carries membership/order/planned.
    let draftStructure = draft.coordinatorCurrentStructurePayload()
    let d = MonthDescriptor(
      monthKey: nextKey, state: .draft, createdAt: Date(),
      rolloverFrom: sourceKey, updatedAt: Date())
    descriptors.append(d)
    monthVersions[nextKey] = SyncEngine.v2ISO.string(from: d.updatedAt)
    persistLedger()
    outbox.append(contentsOf: [(.month(d), "")] + [(.structure(draftStructure), nextKey)] + expectationWrites + fundWrites)
    // Single snapshot persist for the whole draft (structure + rows above
    // mutate in-memory only).
    draft.saveSnapshotForCoordinator()
    cache[nextKey] = draft
    touch(nextKey)
    evictIfNeeded()
    // Remote rows for the new month may have arrived early (parked while
    // the month didn't exist): replay on top of the draft (LWW idempotent,
    // returns newly-applied only).
    draft.registerSyncEntities(on: engine)
    registerHouseholdSyncEntities(on: engine)
    let replayed = (try? await engine.replayDeferred(monthKey: nextKey, store: draft)) ?? 0
    if replayed > 0 {
      noteActivity(monthKey: nextKey, applied: replayed)
    }
    return draft
  }

  /// Publish a draft (`draft` → `open`).
  public func confirmDraft(_ monthKey: String) throws {
    guard let i = descriptors.firstIndex(where: { $0.monthKey == monthKey }) else {
      throw MonthEditError.unknownMonth(monthKey: monthKey)
    }
    guard descriptors[i].state == .draft else { return }
    descriptors[i].state = .open
    descriptors[i].updatedAt = Date()
    monthVersions[monthKey] = SyncEngine.v2ISO.string(from: descriptors[i].updatedAt)
    persistLedger()
    outbox.append(.month(descriptors[i]), monthKey: "")
  }

  // MARK: - Close / reopen

  /// Freeze a month (`open`/`draft` → `closed`). Drafts close directly
  /// (abandoned before confirm).
  public func close(_ monthKey: String) throws {
    guard let i = descriptors.firstIndex(where: { $0.monthKey == monthKey }) else {
      throw MonthEditError.unknownMonth(monthKey: monthKey)
    }
    guard descriptors[i].state != .closed else { return }
    descriptors[i].state = .closed
    descriptors[i].closedAt = Date()
    descriptors[i].reopenedAt = nil
    descriptors[i].reopenedBy = nil
    descriptors[i].updatedAt = Date()
    monthVersions[monthKey] = SyncEngine.v2ISO.string(from: descriptors[i].updatedAt)
    persistLedger()
    outbox.append(.month(descriptors[i]), monthKey: "")
    if let store = cache[monthKey], !store.isClosed {
      store.setClosedFlag(true)
    }
  }

  /// Reopen a closed month (`closed` → `open`) with audit (who/when).
  public func reopen(_ monthKey: String, by deviceID: String) throws {
    guard let i = descriptors.firstIndex(where: { $0.monthKey == monthKey }) else {
      throw MonthEditError.unknownMonth(monthKey: monthKey)
    }
    guard descriptors[i].state == .closed else { return }
    descriptors[i].state = .open
    descriptors[i].reopenedAt = Date()
    descriptors[i].reopenedBy = deviceID
    descriptors[i].updatedAt = Date()
    monthVersions[monthKey] = SyncEngine.v2ISO.string(from: descriptors[i].updatedAt)
    persistLedger()
    outbox.append(.month(descriptors[i]), monthKey: "")
    if let store = cache[monthKey], store.isClosed {
      store.setClosedFlag(false)
    }
  }

  // MARK: - Month entity sync (blind `month` envelope)

  /// Register the `month` applier on the shared engine (household-scoped;
  /// month scope is empty — descriptors are household state). Weak capture:
  /// the engine also lives in the coordinator, so a strong capture would
  /// cycle (engine → appliers → coordinator → engine).
  /// Also registers the coordinator-owned household appliers (P1-3): payee /
  /// alias / account rows fan out to EVERY cached month store (each applies
  /// through its shared household files), so no cached snapshot diverges
  /// after a page — last-registration-wins is gone because every
  /// registration is the same fan-out closure.
  public func registerSyncEntities(on engine: SyncEngine) {
    engine.registerEntityApplier(SyncEntity.month) { [weak self] items in
      guard let self else { return 0 }
      return try self.applyMonthBatch(items)
    }
    registerHouseholdSyncEntities(on: engine)
  }

  /// Coordinator-owned household fan-out (P1-3): one registration that
  /// applies household batches to all cached stores. Weak capture with
  /// coordinator fallback — if the coordinator is gone the applier no-ops
  /// instead of retaining a stale snapshot.
  public func registerHouseholdSyncEntities(on engine: SyncEngine) {
    engine.registerEntityApplier(SyncEntity.payee) { [weak self] items in
      guard let self else { return 0 }
      // Fan out to every cached store for in-memory convergence, but count
      // each envelope ONCE (max, not sum — otherwise one payee would read
      // as N applies across N cached months).
      var applied = 0
      for key in self.lruOrder {
        guard let store = self.cache[key] else { continue }
        applied = max(applied, (try? store.applyPayeeBatch(items)) ?? 0)
      }
      // Empty cache (cold page before any open): apply to a transient store
      // so the household file still converges; the next open loads it.
      if self.lruOrder.isEmpty {
        let tmp = BudgetStore(
          monthKey: self.sortedMonthKeys.last ?? "1970-01",
          directory: self.directoryURL, outbox: self.outbox)
        applied = max(applied, (try? tmp.applyPayeeBatch(items)) ?? 0)
      }
      return applied
    }
    engine.registerEntityApplier(SyncEntity.payeeAlias) { [weak self] items in
      guard let self else { return 0 }
      var applied = 0
      for key in self.lruOrder {
        guard let store = self.cache[key] else { continue }
        applied = max(applied, (try? store.applyPayeeAliasBatch(items)) ?? 0)
      }
      if self.lruOrder.isEmpty {
        let tmp = BudgetStore(
          monthKey: self.sortedMonthKeys.last ?? "1970-01",
          directory: self.directoryURL, outbox: self.outbox)
        applied = max(applied, (try? tmp.applyPayeeAliasBatch(items)) ?? 0)
      }
      return applied
    }
    engine.registerEntityApplier(SyncEntity.account) { [weak self] items in
      guard let self else { return 0 }
      var applied = 0
      for key in self.lruOrder {
        guard let store = self.cache[key] else { continue }
        applied = max(applied, (try? store.applyAccountBatch(items)) ?? 0)
      }
      if self.lruOrder.isEmpty {
        let tmp = BudgetStore(
          monthKey: self.sortedMonthKeys.last ?? "1970-01",
          directory: self.directoryURL, outbox: self.outbox)
        applied = max(applied, (try? tmp.applyAccountBatch(items)) ?? 0)
      }
      return applied
    }
  }

  /// LWW descriptor merge: newer `updatedAt` wins; ties keep the stored row
  /// EXCEPT `closed` wins over `open`/`draft` (closes are never lost).
  /// Unknown months append. Persists once per batch (idempotent replay).
  /// Malformed keys are skipped before they can name files (P1-6).
  /// `monthVersions` is a real dedupe input (P2-2): rows whose version is
  /// already known-newer are skipped without a merge.
  /// Returns the number of newly-merged descriptor rows.
  @discardableResult
  public func applyMonthBatch(_ items: [(monthKey: String?, change: OutboxChange)]) throws -> Int {
    var applied = 0
    for (_, change) in items {
      guard case .month(let row) = change else { continue }
      guard SyncEngine.isValidMonthKey(row.monthKey) else { continue }
      let incomingISO = SyncEngine.v2ISO.string(from: row.updatedAt)
      if let known = monthVersions[row.monthKey], known > incomingISO {
        continue
      }
      if let i = descriptors.firstIndex(where: { $0.monthKey == row.monthKey }) {
        let stored = descriptors[i]
        if row.updatedAt > stored.updatedAt {
          descriptors[i] = row
          applied += 1
        } else if row.updatedAt == stored.updatedAt, row.state == .closed,
          stored.state != .closed
        {
          descriptors[i] = row
          applied += 1
        }
      } else {
        descriptors.append(row)
        applied += 1
      }
      if let known = monthVersions[row.monthKey], known >= incomingISO {
      } else {
        monthVersions[row.monthKey] = incomingISO
      }
    }
    // Sync EVERY cached snapshot's flag from its descriptor (P0-1): a
    // remotely reopened month must clear a warm snapshot's `isClosed`, not
    // just set it on close. `setClosedFlag` no-ops on equality.
    var flagsSynced = false
    for d in descriptors {
      if let store = cache[d.monthKey] {
        let wantClosed = d.state == .closed
        if store.isClosed != wantClosed {
          store.setClosedFlag(wantClosed)
          flagsSynced = true
        }
      }
    }
    guard applied > 0 || flagsSynced else { return 0 }
    persistLedger()
    return applied
  }

  /// Apply one pulled page to every cached month store (plan 10 §3: pages
  /// for month A never block month B — each cached store takes its month's
  /// envelopes and defers the rest; the engine's version-map dedupes across
  /// the per-store applies). Records per-month activity independently.
  /// Household-only pages still route through the registered appliers.
  /// Household appliers are coordinator-owned (P1-3 fan-out): registered
  /// ONCE before the loop, so every cached store converges — never
  /// last-registration-wins. Closed cached stores stay immutable
  /// (plan 11 P0-2): their month's envelopes park in the deferred queue
  /// (replayed after reopen) and replay retains the file while closed.
  /// With an empty cache, opens the newest descriptor's month so a page
  /// always has a routing target.
  @discardableResult
  public func applyPageToCachedMonths(
    _ envelopes: [SyncClient.E2EEnvelope], hash: String, householdId: String
  ) async throws -> Int {
    var total = 0
    if lruOrder.isEmpty, let latest = sortedMonthKeys.last {
      _ = try await open(latest)
    }
    registerSyncEntities(on: engine)
    for key in lruOrder {
      guard let store = cache[key] else { continue }
      let applied = try engine.applyRemoteEnvelopes(
        envelopes, hash: hash, householdId: householdId, store: store)
      if applied > 0 {
        noteActivity(monthKey: key, applied: applied)
        total += applied
      }
    }
    // Close the deferral loop for warm months: envelopes parked while
    // routing this same page are replayed now (cold opens replay on open;
    // without this, a warm month would wait for a restart). The engine's
    // version map already dedupes the replay targets, and the appliers are
    // idempotent, so replaying is always safe.
    for key in lruOrder {
      guard let store = cache[key] else { continue }
      let deferredURL = SyncEngine.deferredFileURL(monthKey: key, directory: directoryURL)
      guard FileManager.default.fileExists(atPath: deferredURL.path) else { continue }
      let replayed = try await engine.replayDeferred(monthKey: key, store: store)
      if replayed > 0 {
        noteActivity(monthKey: key, applied: replayed)
        total += replayed
      }
    }
    return total
  }

  // MARK: - Activity + persistence

  private func noteActivity(monthKey: String, applied: Int) {
    monthActivity[monthKey] = Date()
    monthAppliedCounts[monthKey, default: 0] += applied
    persistLedger()
  }

  private func persistLedger() {
    do {
      let data = try JSONEncoder().encode(
        MonthLedger(
          descriptors: descriptors, activity: monthActivity,
          appliedCounts: monthAppliedCounts, versions: monthVersions))
      try data.write(to: ledgerURL, options: .atomic)
    } catch {
      // Offline-first: keep in-memory state, matching the snapshot path.
    }
  }

  private func loadLedger() {
    guard let data = try? Data(contentsOf: ledgerURL) else { return }
    do {
      let ledger = try JSONDecoder().decode(MonthLedger.self, from: data)
      descriptors = ledger.descriptors
      monthActivity = ledger.activity
      monthAppliedCounts = ledger.appliedCounts
      monthVersions = ledger.versions
    } catch {
      lastLoadError = "Could not read \(ledgerURL.lastPathComponent): \(error.localizedDescription)"
      moveAside(ledgerURL)
    }
  }

  /// Set when the on-disk month ledger fails to decode (file moved aside,
  /// mirroring the snapshot path).
  public private(set) var lastLoadError: String?
}
