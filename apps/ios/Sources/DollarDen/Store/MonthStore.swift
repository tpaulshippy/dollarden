import Foundation

// MARK: - Multi-month history, rollover, and month navigation (plan 10)
//
// `BudgetStore` owns one month file (`budget-<monthKey>.json`); `MonthStore`
// coordinates the household ledger: every month addressable, rollover an
// explicit reviewable event, closed months immutable, offline-first.
// Descriptors sync as the blind `month` envelope (LWW; closed-wins-on-tie).
// The outbox stays account-wide (plan 00); month files stay per-month.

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
  /// materialize as open months created at decode time.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    monthKey = try c.decode(String.self, forKey: .monthKey)
    state = try c.decodeIfPresent(MonthState.self, forKey: .state) ?? .open
    createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    closedAt = try c.decodeIfPresent(Date.self, forKey: .closedAt)
    rolloverFrom = try c.decodeIfPresent(String.self, forKey: .rolloverFrom)
    updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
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
public enum MonthKeys {
  public static func next(_ monthKey: String, calendar: Calendar = .current) -> String? {
    shift(monthKey, by: 1, calendar: calendar)
  }

  public static func previous(_ monthKey: String, calendar: Calendar = .current) -> String? {
    shift(monthKey, by: -1, calendar: calendar)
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
/// - Snapshot cache is LRU (cap 6 months in memory); stores persist on every
///   mutation, so eviction just drops the reference.
/// - `open` replays that month's deferred queue on first open (idempotent).
/// - Mutations go through `edit`, which rejects closed months with a typed
///   error. `BudgetStore` itself stays single-month (its `isClosed` flag is
///   the UI badge + reload state; enforcement lives here).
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
  public func open(_ monthKey: String) async throws -> BudgetStore {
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
    // so a crash between apply and queue-delete retries safely.
    store.registerSyncEntities(on: engine)
    let applied = (try? await engine.replayDeferred(monthKey: monthKey, store: store)) ?? 0
    if applied > 0 {
      noteActivity(monthKey: monthKey, applied: applied)
    }
    if descriptor(for: monthKey) == nil {
      var d = MonthDescriptor(monthKey: monthKey)
      d.updatedAt = Date()
      descriptors.append(d)
      persistLedger()
      outbox.append(.month(d), monthKey: "")
    }
    return store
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
    // unheld, so the new income is the full expected sum.
    let newPlannedIncome = source.liveExpectations.reduce(0) { $0 + $1.expectedAmount }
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
            carryover: cat.carryover)
        })
    }
    let draft = BudgetStore(monthKey: nextKey, directory: directoryURL, outbox: outbox)
    draft.coordinatorReplaceStructure(groups: groups, plannedIncome: preview.newPlannedIncome)
    // Clone expectations with deterministic ids (offline devices converge
    // byte-identical without traffic) and released holds.
    var expectationWrites: [(change: OutboxChange, monthKey: String)] = []
    var clonedExpectations: [IncomeExpectation] = []
    for row in source.liveExpectations {
      let clone = IncomeExpectation(
        id: DeterministicID.uuid(
          domain: "income-expectation-roll", key: "\(nextKey):\(row.id.uuidString)"),
        incomeCategoryID: row.incomeCategoryID, monthKey: nextKey,
        name: row.name, expectedAmount: row.expectedAmount,
        expectedDate: row.expectedDate, scheduleID: row.scheduleID,
        heldForNextMonth: false, tombstone: false, updatedAt: Date())
      clonedExpectations.append(clone)
      expectationWrites.append((.incomeExpectation(clone), nextKey))
    }
    draft.coordinatorAppendExpectations(clonedExpectations)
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
    let d = MonthDescriptor(
      monthKey: nextKey, state: .draft, createdAt: Date(),
      rolloverFrom: sourceKey, updatedAt: Date())
    descriptors.append(d)
    monthVersions[nextKey] = SyncEngine.v2ISO.string(from: d.updatedAt)
    persistLedger()
    outbox.append(contentsOf: [(.month(d), "")] + expectationWrites + fundWrites)
    draft.saveSnapshotForCoordinator()
    cache[nextKey] = draft
    touch(nextKey)
    evictIfNeeded()
    // Remote rows for the new month may have arrived early (parked while
    // the month didn't exist): replay on top of the draft (LWW idempotent).
    draft.registerSyncEntities(on: engine)
    let replayed = (try? await engine.replayDeferred(monthKey: nextKey, store: draft)) ?? 0
    noteActivity(monthKey: nextKey, applied: replayed)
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
  public func registerSyncEntities(on engine: SyncEngine) {
    engine.registerEntityApplier(SyncEntity.month) { [weak self] items in
      guard let self else { return }
      try self.applyMonthBatch(items)
    }
  }

  /// LWW descriptor merge: newer `updatedAt` wins; ties keep the stored row
  /// EXCEPT `closed` wins over `open`/`draft` (closes are never lost).
  /// Unknown months append. Persists once per batch (idempotent replay).
  public func applyMonthBatch(_ items: [(monthKey: String?, change: OutboxChange)]) throws {
    var mutated = false
    for (_, change) in items {
      guard case .month(let row) = change else { continue }
      if let i = descriptors.firstIndex(where: { $0.monthKey == row.monthKey }) {
        let stored = descriptors[i]
        if row.updatedAt > stored.updatedAt {
          descriptors[i] = row
          mutated = true
        } else if row.updatedAt == stored.updatedAt, row.state == .closed,
          stored.state != .closed
        {
          descriptors[i] = row
          mutated = true
        }
      } else {
        descriptors.append(row)
        mutated = true
      }
      if let known = monthVersions[row.monthKey],
        known >= SyncEngine.v2ISO.string(from: row.updatedAt)
      {
      } else {
        monthVersions[row.monthKey] = SyncEngine.v2ISO.string(from: row.updatedAt)
      }
    }
    // Closed-wins applies to live caches too: a remotely closed month locks
    // its cached snapshot.
    for d in descriptors where d.state == .closed {
      if let store = cache[d.monthKey], !store.isClosed {
        store.setClosedFlag(true)
        mutated = true
      }
    }
    guard mutated else { return }
    persistLedger()
  }

  /// Apply one pulled page to every cached month store (plan 10 §3: pages
  /// for month A never block month B — each cached store takes its month's
  /// envelopes and defers the rest; the engine's version-map dedupes across
  /// the per-store applies). Records per-month activity independently.
  /// Household-only pages still route through the registered appliers.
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
    for key in lruOrder {
      guard let store = cache[key] else { continue }
      store.registerSyncEntities(on: engine)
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
      store.registerSyncEntities(on: engine)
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
