import Foundation
import XCTest

@testable import DollarDen

/// Plan 09 phases 1–3: local query engine. Equivalence (indexed vs naive
/// linear scan) fuzz, perf harness, bulk chunking + undo, selection
/// stability across sync pages, tombstone + merge-forwarding, recents.
final class QueryEngineTests: XCTestCase {
  // MARK: - Harness

  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }

  private func seedStore(
    monthKey: String = "2026-12", dir: URL, month: BudgetMonth? = nil,
    transactions: [BudgetTransaction] = []
  ) async throws -> (BudgetStore, OutboxStore) {
    try JSONEncoder().encode(
      Snap(month: month ?? BudgetMonth(monthKey: monthKey), transactions: transactions)
    ).write(
      to: dir.appendingPathComponent("budget-\(monthKey).json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    return (await BudgetStore(monthKey: monthKey, directory: dir, outbox: outbox), outbox)
  }

  private func spendMonth() -> (BudgetMonth, UUID, UUID) {
    let foodID = UUID()
    let funID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "G",
        categories: [
          BudgetCategory(id: foodID, name: "Food", planned: 50_000),
          BudgetCategory(id: funID, name: "Fun", planned: 50_000),
        ])])
    return (month, foodID, funID)
  }

  private struct LCG {
    var state: UInt64
    mutating func next(_ upper: Int) -> Int {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_041_449_549_311
      return Int((state >> 33) % UInt64(max(upper, 1)))
    }
  }

  private func day(_ offset: Int, base: Date, calendar: Calendar) -> Date {
    calendar.date(byAdding: .day, value: offset, to: base) ?? base
  }

  // MARK: - Equivalence fuzz (indexed vs naive)

  /// Every indexed result must equal the naive linear-scan result: same
  /// sections (ids + order), same totals, same exclusion reasons.
  func testEquivalenceFuzz() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, funID) = spendMonth()
    let calendar = Calendar(identifier: .gregorian)
    let base = calendar.date(from: DateComponents(
      timeZone: TimeZone(secondsFromGMT: 0), year: 2026, month: 12, day: 15,
      hour: 12))!
    let (store, _) = try await seedStore(dir: dir, month: month)
    _ = await store.addAccount(kind: .banking, nickname: "AAAA")
    _ = await store.addAccount(kind: .cash, nickname: "BBBB")
    let accounts = await store.openAccounts
    XCTAssertEqual(accounts.count, 2)
    let payeePool = [
      "Café Mocha", "STARBUCKS", "Starbucks Coffee", "Shell", "Shell Gas",
      "Whole Foods", "Rent", "Paycheck", "Check 123",
    ]
    let notePool = ["", "", "groceries run", "rent dec", "note 1000", "café visit", "note 10.00", "ref -5"]
    let checkPool: [String?] = [nil, nil, "00123", "42", "7", "10.00"]
    var rng = LCG(state: 0x9E3779B97F4A7C15)
    // 300 rows: deterministic spread of payees/notes/checks/amounts/dates/
    // cleared/trash/splits/transfers/unassigned.
    for i in 0..<300 {
      let payee = payeePool[rng.next(payeePool.count)]
      let note = notePool[rng.next(notePool.count)]
      let check = checkPool[rng.next(checkPool.count)]
      let centsChoices = [250, 1000, 1050, 9999, 42, 12345]
      let tx = BudgetTransaction(
        date: day(rng.next(61) - 45, base: base, calendar: calendar),
        payee: payee,
        categoryID: [foodID, funID, nil][rng.next(3)],
        amountCents: centsChoices[rng.next(centsChoices.count)],
        note: note, checkNumber: check,
        cleared: rng.next(2) == 0,
        accountID: [nil, accounts[0].id, accounts[1].id][rng.next(3)])
      await store.addTransaction(tx)
      if i % 37 == 0 {
        await store.setCleared(id: tx.id, cleared: true)
      }
      if i % 41 == 0 {
        await store.trashTransaction(id: tx.id)
      }
    }
    // Splits on a few rows (two children, one unassigned).
    let aliveForSplit = await store.aliveTransactions
    for tx in aliveForSplit.filter({
      !$0.isSplit && !$0.isOpeningBalance && $0.transferID == nil
    }).prefix(4) {
      let half = tx.amountCents / 2
      _ = await store.setTransactionSplits(id: tx.id, splits: [
        TransactionSplit(categoryID: foodID, amountCents: half, note: "half"),
        TransactionSplit(categoryID: nil, amountCents: tx.amountCents - half),
      ])
    }
    // One transfer pair + one favorite payee for the favorites shortcut.
    _ = await store.createTransfer(
      from: accounts[0].id, to: accounts[1].id, cents: 5000, date: base,
      payee: "Shell")
    let starbucks = await store.payees.first(where: { $0.name == "STARBUCKS" })
    if let starbucks {
      await store.setPayeeFavorite(id: starbucks.id, favorite: true)
    }
    let payeeIDs = await store.payees.map(\.id)
    let textPool = [
      "", "cof", "CAFÉ", "cafe", "star", "shell", "10", "10.00", "$10", "42",
      "00123", "123", "rent", "note", "zzz-no-match", "1000", "whole", "9.99",
      "50.00", "7", "mocha", "-5",
    ]
    let now = base
    for iter in 0..<250 {
      var q = TransactionQuery()
      q.text = textPool[rng.next(textPool.count)]
      if rng.next(3) == 0 {
        let picked = Set([accounts[0].id, accounts[rng.next(2)].id].prefix(rng.next(3)))
        q.accountIDs = picked.isEmpty ? nil : picked
      }
      if rng.next(3) == 0 {
        var cats = Set([foodID, funID].prefix(rng.next(3)))
        if rng.next(4) == 0 { cats.insert(UUID()) }  // unknown category
        q.categoryIDs = cats.isEmpty ? nil : cats
        q.includeUnassigned = rng.next(2) == 0
      }
      if rng.next(4) == 0, !payeeIDs.isEmpty {
        q.payeeIDs = Set([payeeIDs[rng.next(payeeIDs.count)]])
      }
      if rng.next(6) == 0 { q.onlyFavoritePayees = true }
      q.cleared = [.all, .cleared, .pending][rng.next(3)]
      q.scope = [.alive, .trash, .pendingOnly][rng.next(3)]
      switch rng.next(5) {
      case 1: q.dateRange = .month("2026-12")
      case 2: q.dateRange = .last30Days
      case 3: q.dateRange = .last90Days
      case 4:
        q.dateRange = .custom(
          day(-10, base: base, calendar: calendar)...day(10, base: base, calendar: calendar))
      default: break
      }
      switch rng.next(4) {
      case 1: q.amountRange = 0...5_000
      case 2: q.amountRange = -6_000 ... -1
      case 3: q.amountRange = 999_999...1_000_000
      default: break
      }
      var flags = QueryFlags()
      if rng.next(5) == 0 { flags.insert(.hasNote) }
      if rng.next(5) == 0 { flags.insert(.hasCheck) }
      if rng.next(5) == 0 { flags.insert(.isSplit) }
      if rng.next(5) == 0 { flags.insert(.transferOnly) }
      q.flags = flags
      q.sort = [.dateDesc, .dateAsc, .amountDesc, .amountAsc, .payeeAZ][rng.next(5)]
      q.groupBy = [.day, .payee, .category, .account][rng.next(4)]
      let indexed = await store.runQuery(q, now: now, calendar: calendar)
      let context = TransactionQueryContext(
        transactions: await store.transactions, payees: await store.payees,
        month: await store.month, accounts: await store.accounts,
        tombstones: await store.tombstones, now: now, calendar: calendar)
      let naive = TransactionQueryEngine.run(query: q, context: context)
      XCTAssertEqual(
        indexed.sections.map { $0.items.map(\.id) },
        naive.sections.map { $0.items.map(\.id) },
        "iter \(iter) query \(q)")
      XCTAssertEqual(indexed.sections.map(\.title), naive.sections.map(\.title))
      XCTAssertEqual(indexed.sections.map(\.totalCents), naive.sections.map(\.totalCents))
      XCTAssertEqual(indexed.totalCount, naive.totalCount, "iter \(iter)")
      XCTAssertEqual(indexed.totalCents, naive.totalCents, "iter \(iter)")
      XCTAssertEqual(indexed.exclusionReasons, naive.exclusionReasons, "iter \(iter)")
      // Per-day totals equal the day's item sum (plan 09 §2).
      for section in indexed.sections {
        XCTAssertEqual(section.totalCents, section.items.reduce(0) { $0 + $1.amountCents })
      }
    }
    // Read-only queries never rebuild the index: the freshness version is
    // stable across queries and advances only on snapshot/ledger applies
    // (page-apply advancement is pinned in the selection-stability test).
    let version = await store.searchIndexVersion
    _ = await store.runQuery(TransactionQuery(), now: now, calendar: calendar)
    let versionAfterReads = await store.searchIndexVersion
    XCTAssertEqual(versionAfterReads, version)
  }

  // MARK: - Tombstone + merge-forwarding

  func testTombstoneAndMergeForwarding() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    await store.addTransaction(BudgetTransaction(
      payee: "Starbucks", categoryID: foodID, amountCents: 500))
    await store.addTransaction(BudgetTransaction(
      payee: "Starbucks Coffee", categoryID: foodID, amountCents: 700))
    let ids = await store.payees.map { ($0.id, $0.name) }
    XCTAssertEqual(ids.count, 2)
    let winner = ids.first(where: { $0.1 == "Starbucks" })!.0
    let loser = ids.first(where: { $0.1 == "Starbucks Coffee" })!.0
    await store.mergePayees(winnerID: winner, loserID: loser)
    // Winner-id filter finds BOTH rows (merge-forwarding before filtering).
    let found = await store.runQuery(TransactionQuery(payeeIDs: [winner]))
    XCTAssertEqual(found.totalCount, 2)
    let loserOnly = await store.runQuery(TransactionQuery(payeeIDs: [loser]))
    XCTAssertEqual(loserOnly.totalCount, 0)
    // Tombstone suppression: a stale live version at-or-below the tombstone
    // never leaks into alive results (delete holds).
    let alive = await store.aliveTransactions
    let victim = alive.first!.id
    await store.trashTransaction(id: victim)
    await store.emptyTrash()
    let buried = await store.tombstones[victim]!
    let stale = BudgetTransaction(
      id: victim, payee: "Starbucks", categoryID: foodID, amountCents: 500,
      updatedAt: buried)
    try await store.applyRemoteBatch(
      [(month.monthKey, .transaction(stale))], monthKey: month.monthKey)
    let afterDelete = await store.runQuery(TransactionQuery())
    XCTAssertFalse(afterDelete.allItems.contains(where: { $0.id == victim }))
    // A strictly NEWER live version resurrects (restore wins).
    let revived = BudgetTransaction(
      id: victim, payee: "Starbucks", categoryID: foodID, amountCents: 900,
      updatedAt: buried.addingTimeInterval(60))
    try await store.applyRemoteBatch(
      [(month.monthKey, .transaction(revived))], monthKey: month.monthKey)
    let revivedResult = await store.runQuery(TransactionQuery())
    XCTAssertTrue(revivedResult.allItems.contains(where: {
      $0.id == victim && $0.amountCents == 900
    }))
  }

  // MARK: - Bulk ops: chunking, routing, undo

  func testBulkChunkedOpsAndUndo() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, funID) = spendMonth()
    let (store, outbox) = try await seedStore(dir: dir, month: month)
    var ids: [UUID] = []
    for i in 0..<250 {
      let tx = BudgetTransaction(
        payee: "Bulk \(i)", categoryID: foodID, amountCents: 100 + i, note: "n\(i)")
      await store.addTransaction(tx)
      ids.append(tx.id)
    }
    // Recategorize 250 (> 200-cap → chunked): spent moves exactly.
    let foodBefore = await store.month.groups.flatMap(\.categories)
      .first(where: { $0.id == foodID })!.spent
    let undoCat = await store.bulkRecategorize(ids: ids, categoryID: funID)
    XCTAssertEqual(undoCat.appliedCount, 250)
    let catsAfter = await store.month.groups.flatMap(\.categories)
    let foodSpent = catsAfter.first(where: { $0.id == foodID })!.spent
    let funSpent = catsAfter.first(where: { $0.id == funID })!.spent
    XCTAssertEqual(foodSpent, foodBefore - (0..<250).reduce(0) { $0 + 100 + $1 })
    XCTAssertEqual(funSpent, (0..<250).reduce(0) { $0 + 100 + $1 })
    // Clear all, then undo restores pending.
    let undoClear = await store.bulkSetCleared(ids: ids, cleared: true)
    XCTAssertEqual(undoClear.appliedCount, 250)
    let pendingAfterClear = await store.pendingTransactions.count
    XCTAssertEqual(pendingAfterClear, 0)
    _ = await store.applyBulkUndo(undoClear)
    let pendingAfterUndo = await store.pendingTransactions.count
    XCTAssertEqual(pendingAfterUndo, 250)
    _ = await store.applyBulkUndo(undoCat)
    let foodRestored = await store.month.groups.flatMap(\.categories)
      .first(where: { $0.id == foodID })!.spent
    XCTAssertEqual(foodRestored, foodBefore)
    // Chunked writes: 250 row-writes went out (2 chunks of ≤200).
    let pendingCount = outbox.pending.count
    XCTAssertGreaterThanOrEqual(pendingCount, 250)
    // Delete + restore round-trip with undo.
    let undoDelete = await store.bulkDelete(ids: ids)
    XCTAssertEqual(undoDelete.appliedCount, 250)
    let trashedCount = await store.trashedTransactions.count
    XCTAssertEqual(trashedCount, 250)
    let restored = await store.applyBulkUndo(undoDelete)
    XCTAssertEqual(restored, 250)
    let aliveCount = await store.aliveTransactions.count
    XCTAssertEqual(aliveCount, 250)
  }

  func testBulkSkipsSystemRows() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    let acct = await store.addAccount(kind: .cash, nickname: "Pocket", startingBalance: 10_000)!
    let acct2 = await store.addAccount(kind: .cash, nickname: "Jar", startingBalance: 0)!
    let ordinary = BudgetTransaction(
      payee: "Ord", categoryID: foodID, amountCents: 100, accountID: acct)
    await store.addTransaction(ordinary)
    _ = await store.createTransfer(
      from: acct, to: acct2, cents: 50, date: Date(), payee: "Move")
    let txs = await store.transactions
    let openingID = txs.first(where: \.isOpeningBalance)!.id
    let legID = txs.first(where: { $0.transferID != nil })!.id
    XCTAssertNotEqual(openingID, legID)
    // Recategorize skips opening + transfer legs; reassign skips them too.
    let allIDs = txs.map(\.id)
    let undoCat = await store.bulkRecategorize(ids: allIDs, categoryID: nil)
    XCTAssertEqual(undoCat.appliedCount, 1)  // only the ordinary row
    let undoAcct = await store.bulkReassignAccount(ids: allIDs, accountID: nil)
    XCTAssertEqual(undoAcct.appliedCount, 1)
    // Split parents are skipped by recategorize.
    _ = await store.setTransactionSplits(id: ordinary.id, splits: [
      TransactionSplit(categoryID: foodID, amountCents: 60),
      TransactionSplit(categoryID: foodID, amountCents: 40),
    ])
    _ = await store.bulkRecategorize(ids: [ordinary.id], categoryID: foodID)
    let rows = await store.transactions
    let stillSplit = rows.first(where: { $0.id == ordinary.id })!
    XCTAssertNil(stillSplit.categoryID)
    XCTAssertTrue(stillSplit.isSplit)
  }

  // MARK: - Selection stability across requeries + sync pages

  func testSelectionStabilityAcrossRequeryAndSyncPage() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    for i in 0..<20 {
      await store.addTransaction(BudgetTransaction(
        payee: "Shop \(i % 4)", categoryID: foodID, amountCents: 100 * (i + 1)))
    }
    let now = Date()
    // Select everything matching a broad query.
    var selection = BulkSelection()
    let broad = await store.runQuery(TransactionQuery(), now: now)
    selection.selectAll(in: broad)
    XCTAssertEqual(selection.count, 20)
    // A narrower requery leaves the selection untouched (stable by id).
    let narrow = await store.runQuery(TransactionQuery(text: "Shop 1"), now: now)
    XCTAssertLessThan(narrow.totalCount, broad.totalCount)
    XCTAssertEqual(selection.count, 20)
    // Sync page: one selected row edited newer, one deleted, three added.
    let alive = await store.aliveTransactions
    let victim = alive[0].id
    var editedNewer = alive[1]
    editedNewer.amountCents += 5
    editedNewer.updatedAt = Date().addingTimeInterval(60)
    let fresh = (0..<3).map { i in
      BudgetTransaction(payee: "Fresh \(i)", categoryID: foodID, amountCents: 10)
    }
    let versionBefore = await store.searchIndexVersion
    var batch: [(String, OutboxChange)] = [
      (month.monthKey, .transaction(editedNewer)),
      (month.monthKey, .deleteTransaction(id: victim, at: Date())),
    ]
    for tx in fresh { batch.append((month.monthKey, .transaction(tx))) }
    try await store.applyRemoteBatch(batch, monthKey: month.monthKey)
    // Index version advanced across the page (freshness rule).
    let versionAfter = await store.searchIndexVersion
    XCTAssertGreaterThan(versionAfter, versionBefore)
    // Selection still holds the 19 survivors; prune drops the deleted row.
    XCTAssertTrue(selection.ids.contains(victim))
    let liveIDs = Set(await store.transactions.map(\.id))
    selection.prune(keeping: liveIDs)
    XCTAssertEqual(selection.count, 19)
    XCTAssertFalse(selection.ids.contains(victim))
    // Bulk clear applies to exactly the intended set.
    let undo = await store.bulkSetCleared(ids: Array(selection.ids), cleared: true)
    XCTAssertEqual(undo.appliedCount, 19)
    let pendingCount = await store.pendingTransactions.count
    XCTAssertEqual(pendingCount, 3)
  }

  // MARK: - Grouping + exclusion reasons smoke

  func testGroupingAndExclusionReasons() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, funID) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    let base = Date(timeIntervalSince1970: 1_796_200_000)
    await store.addTransaction(BudgetTransaction(
      date: base, payee: "Alpha", categoryID: foodID, amountCents: 100))
    await store.addTransaction(BudgetTransaction(
      date: base, payee: "Beta", categoryID: funID, amountCents: 200))
    let byPayee = await store.runQuery(TransactionQuery(groupBy: .payee))
    XCTAssertEqual(byPayee.sections.map(\.title), ["Alpha", "Beta"])
    let byCat = await store.runQuery(TransactionQuery(groupBy: .category))
    XCTAssertEqual(byCat.sections.map(\.title), ["Food", "Fun"])
    // Impossible text on a non-empty scope → text reason.
    let noMatch = await store.runQuery(TransactionQuery(text: "zzz-no-such-payee"))
    XCTAssertEqual(noMatch.totalCount, 0)
    XCTAssertEqual(noMatch.exclusionReasons, [.text])
    // Unknown category alone → category reason.
    let noCat = await store.runQuery(TransactionQuery(
      categoryIDs: [UUID()], includeUnassigned: false))
    XCTAssertEqual(noCat.exclusionReasons, [.categories])
    // Empty trash scope reports no reasons (the scope itself is empty).
    let emptyTrash = await store.runQuery(TransactionQuery(
      text: "zzz", scope: .trash))
    XCTAssertEqual(emptyTrash.exclusionReasons, [])
    // Amount strings match: "1" finds the $1.00 row.
    let amountHit = await store.runQuery(TransactionQuery(text: "1"))
    XCTAssertGreaterThanOrEqual(amountHit.totalCount, 1)
    await store.addTransaction(BudgetTransaction(
      payee: "Landlord", categoryID: foodID, amountCents: 50_000,
      checkNumber: "00123"))
    let checkHit = await store.runQuery(TransactionQuery(text: "00123"))
    XCTAssertEqual(checkHit.totalCount, 1)
  }

  // MARK: - Recent searches

  func testRecentSearchesCapDedupeAndClear() {
    let defaults = UserDefaults(suiteName: "QueryEngineTests-\(UUID().uuidString)")!
    let key = "recents-\(UUID().uuidString)"
    defer { defaults.removePersistentDomain(forName: "QueryEngineTests") }
    var recents = RecentSearches(userDefaults: defaults, key: key)
    for i in 0..<12 { recents.record("query \(i)") }
    XCTAssertEqual(recents.items.count, 10)
    XCTAssertEqual(recents.items.first, "query 11")
    XCTAssertEqual(recents.items.last, "query 2")
    recents.record("query 5")
    XCTAssertEqual(recents.items.first, "query 5")
    XCTAssertEqual(recents.items.count, 10)
    recents.record("   ")
    XCTAssertEqual(recents.items.count, 10)
    // Persists across instances (same device store).
    let again = RecentSearches(userDefaults: defaults, key: key)
    XCTAssertEqual(again.items.first, "query 5")
    recents.clear()
    XCTAssertTrue(recents.items.isEmpty)
  }

  // MARK: - Payee-cache regression (silent synthesis + favorites)

  /// Two silent syntheses for the same new payee in one batch must link
  /// one row, not duplicate it (the alias cache used to go stale
  /// mid-batch and append a second row with the same deterministic id).
  func testSilentSynthesisNeverDuplicatesInBatch() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    let batch = [
      (month.monthKey, OutboxChange.transaction(BudgetTransaction(
        payee: "Brand New Shop", categoryID: foodID, amountCents: 100))),
      (month.monthKey, OutboxChange.transaction(BudgetTransaction(
        payee: "Brand New Shop", categoryID: foodID, amountCents: 200))),
    ]
    try await store.applyRemoteBatch(batch, monthKey: month.monthKey)
    let matches = await store.payees.filter { $0.name == "Brand New Shop" }
    XCTAssertEqual(matches.count, 1)
    let linked = await store.transactions.filter { $0.payeeID == matches.first?.id }
    XCTAssertEqual(linked.count, 2)
    // The second batch for the same name still links (cache refreshes).
    try await store.applyRemoteBatch(
      [(month.monthKey, .transaction(BudgetTransaction(
        payee: "Brand New Shop", categoryID: foodID, amountCents: 300)))],
      monthKey: month.monthKey)
    let still = await store.payees.filter { $0.name == "Brand New Shop" }
    XCTAssertEqual(still.count, 1)
    let txCount = await store.transactions.count
    XCTAssertEqual(txCount, 3)
  }

  /// Favorite toggles refresh query results without rebuilding the index:
  /// the favorites shortcut reflects the toggle on the next query.
  func testFavoriteToggleRefreshesFavoritesShortcut() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    await store.addTransaction(BudgetTransaction(
      payee: "Fav Shop", categoryID: foodID, amountCents: 100))
    let versionBefore = await store.searchIndexVersion
    let none = await store.runQuery(TransactionQuery(onlyFavoritePayees: true))
    XCTAssertEqual(none.totalCount, 0)
    // Steady state after the query above (it rebuilds once for the new
    // payee generation): a value-only favorite toggle must not rebuild.
    let steadyVersion = await store.searchIndexVersion
    let payeeID = await store.payees.first(where: { $0.name == "Fav Shop" })!.id
    await store.setPayeeFavorite(id: payeeID, favorite: true)
    // No index rebuild for a value-only edit (tokens carry no favorites).
    let versionAfterFav = await store.searchIndexVersion
    XCTAssertEqual(versionAfterFav, steadyVersion)
    let found = await store.runQuery(TransactionQuery(onlyFavoritePayees: true))
    XCTAssertEqual(found.totalCount, 1)
    await store.setPayeeFavorite(id: payeeID, favorite: false)
    let gone = await store.runQuery(TransactionQuery(onlyFavoritePayees: true))
    XCTAssertEqual(gone.totalCount, 0)
  }

  // MARK: - Perf harness (measure + CI-stable budget)

  func testPerfKeystrokesAndPageApply() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, funID) = spendMonth()
    let calendar = Calendar(identifier: .gregorian)
    let base = calendar.date(from: DateComponents(
      timeZone: TimeZone(secondsFromGMT: 0), year: 2026, month: 12, day: 15,
      hour: 12))!
    let words = ["cafe", "starbucks", "shell", "whole", "rent", "check", "note"]
    var txs: [BudgetTransaction] = []
    txs.reserveCapacity(10_000)
    for i in 0..<10_000 {
      txs.append(BudgetTransaction(
        date: calendar.date(byAdding: .hour, value: -i, to: base) ?? base,
        payee: "\(words[i % words.count]) \(i % 500)",
        categoryID: [foodID, funID, nil][i % 3],
        amountCents: (i * 37) % 20_000,
        note: i % 7 == 0 ? "note \(i % 100)" : "",
        checkNumber: i % 97 == 0 ? "\(1000 + i)" : nil,
        cleared: i % 2 == 0))
    }
    try JSONEncoder().encode(Snap(month: month, transactions: txs)).write(
      to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    let t0 = Date()
    let store = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    let loadSecs = Date().timeIntervalSince(t0)
    print("query-perf: load+index 10k rows: \(String(format: "%.3f", loadSecs))s")
    // 100 sampled keystrokes (prefixes, type-as-you-find).
    let keystrokes = (0..<100).map { i -> String in
      let w = words[i % words.count]
      return String(w.prefix(1 + (i % w.count)))
    }
    var samples: [Double] = []
    for key in keystrokes {
      let start = Date()
      let result = await store.runQuery(TransactionQuery(text: key, sort: .dateDesc))
      XCTAssertGreaterThanOrEqual(result.totalCount, 0)
      samples.append(Date().timeIntervalSince(start))
    }
    let avg = samples.reduce(0, +) / Double(samples.count)
    let p95 = samples.sorted()[Int(Double(samples.count) * 0.95)]
    print(
      "query-perf: 10k rows × 100 keystrokes avg \(String(format: "%.4f", avg))s p95 \(String(format: "%.4f", p95))s max \(String(format: "%.4f", samples.max()!))s"
    )
    // DEBUG builds run ~10× slower than release (no optimization, retain
    // traffic per row): budgets are scaled for CI stability and still catch
    // algorithmic regressions (quadratic behavior would land in the tens of
    // seconds). Release on device is an order of magnitude under the
    // plan's <16ms keystroke budget.
    XCTAssertLessThan(avg, 0.120, "avg keystroke budget (CI-stable)")
    XCTAssertLessThan(p95, 0.200, "p95 keystroke budget (CI-stable)")
    // 500-envelope page apply (incremental index): measure + budget.
    let page = (0..<500).map { i in
      (month.monthKey, OutboxChange.transaction(BudgetTransaction(
        payee: "\(words[i % words.count]) page", categoryID: foodID,
        amountCents: 100 + i)))
    }
    let p0 = Date()
    try await store.applyRemoteBatch(page, monthKey: month.monthKey)
    let pageSecs = Date().timeIntervalSince(p0)
    print("query-perf: 500-envelope page apply: \(String(format: "%.3f", pageSecs))s")
    // Same DEBUG scaling as above: release applies the same page in a few
    // hundred ms. The budget guards the incremental design (a full-index
    // rebuild or per-envelope full rescan per row would exceed it 10× over).
    XCTAssertLessThan(pageSecs, 2.0, "page-apply budget (CI-stable)")
    let found = await store.runQuery(TransactionQuery(text: "page"))
    XCTAssertEqual(found.totalCount, 500)
  }

  // MARK: - P0-1: dotted/signed amount words (indexed == naive, hand-checked)

  func testDottedAndSignedWordsHitNotesAndChecks() async throws {
    // A note containing "10.00" tokenizes to ("10", "00") — never the whole
    // word — while the predicate sees the full substring. The index must
    // still surface the row (superset), and both paths must agree exactly.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    let dotted = BudgetTransaction(
      payee: "Shop", categoryID: foodID, amountCents: 250, note: "paid 10.00 cash")
    await store.addTransaction(dotted)
    let signed = BudgetTransaction(
      payee: "Shop", categoryID: foodID, amountCents: 300, note: "ref -5 retry")
    await store.addTransaction(signed)
    let checked = BudgetTransaction(
      payee: "Landlord", categoryID: foodID, amountCents: 400, checkNumber: "10.00")
    await store.addTransaction(checked)
    // Hand-computed: the amounts (250/300/400) never spell "10.00", so only
    // the note lane hits for the dotted row and the check lane for "10.00".
    let dottedHit = await store.runQuery(TransactionQuery(text: "10.00"))
    XCTAssertEqual(Set(dottedHit.allItems.map(\.id)), [dotted.id, checked.id])
    let signedHit = await store.runQuery(TransactionQuery(text: "-5"))
    XCTAssertEqual(signedHit.allItems.map(\.id), [signed.id])
    // And the naive linear scan agrees on every dotted/signed query.
    let context = TransactionQueryContext(
      transactions: await store.transactions, payees: await store.payees,
      month: await store.month, accounts: await store.accounts,
      tombstones: await store.tombstones)
    for text in ["10.00", "-5", "10", "00"] {
      let q = TransactionQuery(text: text)
      let indexed = await store.runQuery(q)
      let naive = TransactionQueryEngine.run(query: q, context: context)
      XCTAssertEqual(
        indexed.sections.map { $0.items.map(\.id) },
        naive.sections.map { $0.items.map(\.id) }, "query '\(text)'")
    }
  }

  // MARK: - P1-1: bulk undo restores dragged transfer partners

  func testBulkDeleteUndoRestoresDraggedTransferPartner() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    let acct = await store.addAccount(kind: .cash, nickname: "Pocket", startingBalance: 10_000)!
    let acct2 = await store.addAccount(kind: .cash, nickname: "Jar", startingBalance: 0)!
    await store.addTransaction(BudgetTransaction(
      payee: "Ord", categoryID: foodID, amountCents: 100, accountID: acct))
    _ = await store.createTransfer(
      from: acct, to: acct2, cents: 500, date: Date(), payee: "Move")
    let legs = await store.transactions.filter { $0.transferID != nil }
    XCTAssertEqual(legs.count, 2)
    // Deleting ONE leg drags the partner: 2 rows move, and undo restores
    // both (from the ACTUALLY moved rows, not the named ids).
    let undo = await store.bulkDelete(ids: [legs[0].id])
    XCTAssertEqual(undo.appliedCount, 2)
    XCTAssertEqual(Set(undo.restoreIDs), Set(legs.map(\.id)))
    let trashedAfterDelete = await store.trashedTransactions.count
    XCTAssertEqual(trashedAfterDelete, 2)
    let restored = await store.applyBulkUndo(undo)
    XCTAssertEqual(restored, 2)
    let live = await store.transactions.filter {
      $0.transferID != nil && $0.deletedAt == nil
    }
    XCTAssertEqual(Set(live.map(\.id)), Set(legs.map(\.id)))
    // Pair linkage intact: each live leg points at the other live leg.
    for leg in live {
      XCTAssertTrue(live.contains(where: { $0.id == leg.transferID }))
    }
    // Mirror path: restoring one leg of a trashed pair drags the partner,
    // and undo re-trashes both.
    _ = await store.trashTransactions(ids: legs.map(\.id))
    let trashedPair = await store.trashedTransactions.count
    XCTAssertEqual(trashedPair, 2)
    let restoreUndo = await store.bulkRestore(ids: [legs[0].id])
    XCTAssertEqual(restoreUndo.appliedCount, 2)
    XCTAssertEqual(Set(restoreUndo.trashIDs), Set(legs.map(\.id)))
    let reTrashed = await store.applyBulkUndo(restoreUndo)
    XCTAssertEqual(reTrashed, 2)
    let trashedAfterUndo = await store.trashedTransactions.count
    XCTAssertEqual(trashedAfterUndo, 2)
  }

  // MARK: - P1-2: check numbers match exactly in the engine

  func testCheckNumberExactInEngine() async throws {
    // Plan 01 §6 locked ("000123" and "123" are distinct), ported from
    // `matchesSearch` (CheckNumberTests) to engine-level queries.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    let checked = BudgetTransaction(
      payee: "Landlord", categoryID: foodID, amountCents: 100, checkNumber: "000123")
    await store.addTransaction(checked)
    await store.addTransaction(BudgetTransaction(
      payee: "Other", categoryID: foodID, amountCents: 100))
    // Substring must NOT hit: the amounts (100) never spell these words, so
    // only the exact check lane can match.
    let subHit = await store.runQuery(TransactionQuery(text: "123"))
    XCTAssertEqual(subHit.totalCount, 0)
    let exactHit = await store.runQuery(TransactionQuery(text: "000123"))
    XCTAssertEqual(exactHit.allItems.map(\.id), [checked.id])
    let paddedHit = await store.runQuery(TransactionQuery(text: "  000123  "))
    XCTAssertEqual(paddedHit.allItems.map(\.id), [checked.id])
  }

  // MARK: - P1-3: locale-aware amount words

  func testLocaleAwareAmountWords() {
    let de = Locale(identifier: "de_DE")
    let us = Locale(identifier: "en_US")
    XCTAssertEqual(
      TransactionQueryEngine.normalizeAmountWord("10,00", locale: de), "10.00")
    XCTAssertEqual(
      TransactionQueryEngine.normalizeAmountWord("1.000", locale: de), "1000")
    XCTAssertEqual(
      TransactionQueryEngine.normalizeAmountWord("€10,00", locale: de), "10.00")
    XCTAssertEqual(
      TransactionQueryEngine.normalizeAmountWord("$1,000.50", locale: us), "1000.50")
    XCTAssertTrue(TransactionQueryEngine.isAmountLike("10,00", locale: de))
    XCTAssertFalse(TransactionQueryEngine.isAmountLike("12,34", locale: us))
    // The engine matches on canonical words (normalized once in
    // `queryWords`): exact parsed cents or prefix on amount spellings.
    XCTAssertTrue(TransactionQueryEngine.matchesAmount(cents: 1000, word: "10.00"))
    XCTAssertTrue(TransactionQueryEngine.matchesAmount(cents: 1000, word: "1000"))
    XCTAssertTrue(TransactionQueryEngine.matchesAmount(cents: 200, word: "1.999"))
    XCTAssertFalse(TransactionQueryEngine.matchesAmount(cents: 1000, word: "10.00x"))
    // Parser parity: grouping validates like the amount fields do.
    XCTAssertEqual(Money.parseCents("1.234,56", locale: de), 123_456)
    XCTAssertEqual(Money.parseCents("1,234.56", locale: us), 123_456)
    XCTAssertNil(Money.parseCents("12,34", locale: us))
  }

  func testGermanLocaleQueryEndToEnd() {
    // Engine-level EU run (indexed AND naive): "10,00" and "1.000" find the
    // €10.00 row under de-DE; "1.000" is $1.00 (no hit) under en-US.
    let de = Locale(identifier: "de_DE")
    let us = Locale(identifier: "en_US")
    let tx = BudgetTransaction(payee: "Café", amountCents: 1000)
    let context = TransactionQueryContext(transactions: [tx])
    var index = TransactionSearchIndex()
    index.rebuild(transactions: [tx], payees: [])
    for text in ["10,00", "1.000"] {
      let q = TransactionQuery(text: text)
      let naive = TransactionQueryEngine.run(query: q, context: context, locale: de)
      XCTAssertEqual(naive.allItems.map(\.id), [tx.id], "de '\(text)' naive")
      let indexed = TransactionQueryEngine.run(
        query: q, context: context, index: index, locale: de)
      XCTAssertEqual(indexed.allItems.map(\.id), [tx.id], "de '\(text)' indexed")
    }
    let usMiss = TransactionQueryEngine.run(
      query: TransactionQuery(text: "1.000"), context: context, locale: us)
    XCTAssertEqual(usMiss.totalCount, 0)
  }

  // MARK: - P1-4: recent-searches app key stability

  func testRecentSearchesAppKeyStable() {
    // The production key is pinned: renaming it orphans stored recents on
    // every device, so either change needs a migration.
    XCTAssertEqual(RecentSearches.appKey, "den.dollar.recentSearches")
    XCTAssertEqual(RecentSearches().key, RecentSearches.appKey)
  }

  // MARK: - P2-1: malformed month keys fail closed

  func testMalformedMonthKeyFailsClosed() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    await store.addTransaction(BudgetTransaction(
      payee: "Shop", categoryID: foodID, amountCents: 100))
    for key in ["not-a-month", "2026-13", "2026-1-1", "", "2026-00"] {
      let result = await store.runQuery(TransactionQuery(dateRange: .month(key)))
      XCTAssertEqual(result.totalCount, 0, "key '\(key)'")
      XCTAssertEqual(result.exclusionReasons, [.dates], "key '\(key)'")
    }
    // Empty scope reports no reasons (the scope itself is empty).
    let emptyTrash = await store.runQuery(TransactionQuery(
      scope: .trash, dateRange: .month("bogus")))
    XCTAssertEqual(emptyTrash.totalCount, 0)
    XCTAssertEqual(emptyTrash.exclusionReasons, [])
  }

  // MARK: - P2-3: undo never puts a category on a split parent

  func testUndoNeverPutsCategoryOnSplitParent() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, funID) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    let tx = BudgetTransaction(payee: "Split", categoryID: foodID, amountCents: 100)
    await store.addTransaction(tx)
    let undo = await store.bulkRecategorize(ids: [tx.id], categoryID: funID)
    XCTAssertEqual(undo.appliedCount, 1)
    // The row becomes a split AFTER the bulk edit; undo must not reattach
    // the category to the split parent.
    _ = await store.setTransactionSplits(id: tx.id, splits: [
      TransactionSplit(categoryID: foodID, amountCents: 60),
      TransactionSplit(categoryID: nil, amountCents: 40),
    ])
    _ = await store.applyBulkUndo(undo)
    let row = await store.transactions.first(where: { $0.id == tx.id })!
    XCTAssertTrue(row.isSplit)
    XCTAssertNil(row.categoryID)
  }

  // MARK: - P2-5: oracle filters with hand-computed expectations

  func testOracleMonthFilter() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    let calendar = Calendar(identifier: .gregorian)
    let base = calendar.date(from: DateComponents(
      timeZone: TimeZone(secondsFromGMT: 0), year: 2026, month: 12, day: 15,
      hour: 12))!
    let nov = BudgetTransaction(
      date: calendar.date(byAdding: .month, value: -1, to: base)!,
      payee: "Nov", categoryID: foodID, amountCents: 100)
    let dec = BudgetTransaction(
      date: base, payee: "Dec", categoryID: foodID, amountCents: 200)
    let jan = BudgetTransaction(
      date: calendar.date(byAdding: .month, value: 1, to: base)!,
      payee: "Jan", categoryID: foodID, amountCents: 300)
    for tx in [nov, dec, jan] { await store.addTransaction(tx) }
    let result = await store.runQuery(TransactionQuery(dateRange: .month("2026-12")))
    XCTAssertEqual(result.allItems.map(\.id), [dec.id])
  }

  func testOracleAmountRangeAdmitsNegativeTransferInLeg() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    let acct = await store.addAccount(kind: .cash, nickname: "Pocket", startingBalance: 10_000)!
    let acct2 = await store.addAccount(kind: .cash, nickname: "Jar", startingBalance: 0)!
    await store.addTransaction(BudgetTransaction(
      payee: "Ord", categoryID: foodID, amountCents: 100, accountID: acct))
    _ = await store.createTransfer(
      from: acct, to: acct2, cents: 5000, date: Date(), payee: "Move")
    let result = await store.runQuery(
      TransactionQuery(amountRange: -6_000 ... -1))
    XCTAssertEqual(result.totalCount, 1)
    XCTAssertEqual(result.allItems.first?.amountCents, -5000)
  }

  func testOracleSplitChildCategoryWithUnassignedExcluded() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, funID) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    let mixed = BudgetTransaction(
      payee: "Mixed", amountCents: 100, splits: [
        TransactionSplit(categoryID: foodID, amountCents: 60),
        TransactionSplit(categoryID: nil, amountCents: 40),
      ])
    await store.addTransaction(mixed)
    let allNil = BudgetTransaction(
      payee: "AllNil", amountCents: 100, splits: [
        TransactionSplit(categoryID: nil, amountCents: 50),
        TransactionSplit(categoryID: nil, amountCents: 50),
      ])
    await store.addTransaction(allNil)
    await store.addTransaction(BudgetTransaction(
      payee: "Unassigned", amountCents: 100))
    // Child-category hit counts even with unassigned excluded; all-nil
    // children and bare unassigned rows do not.
    let result = await store.runQuery(TransactionQuery(
      categoryIDs: [foodID], includeUnassigned: false))
    XCTAssertEqual(result.allItems.map(\.id), [mixed.id])
  }

  func testOracleUnknownPayeeAndClearedPendingOnly() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    await store.addTransaction(BudgetTransaction(
      payee: "Shop", categoryID: foodID, amountCents: 100))
    // Unknown payee id matches nothing (nil and linked rows alike).
    let unknown = await store.runQuery(TransactionQuery(payeeIDs: [UUID()]))
    XCTAssertEqual(unknown.totalCount, 0)
    // cleared × pendingOnly is empty by construction (pending means
    // uncleared); the cleared dimension emptied the non-empty scope.
    let clash = await store.runQuery(TransactionQuery(
      cleared: .cleared, scope: .pendingOnly))
    XCTAssertEqual(clash.totalCount, 0)
    XCTAssertEqual(clash.exclusionReasons, [.cleared])
  }

  // MARK: - P2-6: chunk boundaries + spent round-trip with splits/transfers

  func testBulkChunkBoundaries() async throws {
    for n in [200, 201, 400] {
      let dir = try makeTempDir()
      defer { try? FileManager.default.removeItem(at: dir) }
      let (month, foodID, _) = spendMonth()
      let (store, _) = try await seedStore(dir: dir, month: month)
      var ids: [UUID] = []
      for i in 0..<n {
        let tx = BudgetTransaction(
          payee: "Bulk \(i)", categoryID: foodID, amountCents: 100 + i)
        await store.addTransaction(tx)
        ids.append(tx.id)
      }
      // Every row moves exactly once across the 200-cap chunks, and undo
      // restores every row.
      let undo = await store.bulkDelete(ids: ids)
      XCTAssertEqual(undo.appliedCount, n, "n=\(n)")
      let trashedCount = await store.trashedTransactions.count
      XCTAssertEqual(trashedCount, n, "n=\(n)")
      let restored = await store.applyBulkUndo(undo)
      XCTAssertEqual(restored, n, "n=\(n)")
      let aliveCount = await store.aliveTransactions.count
      XCTAssertEqual(aliveCount, n, "n=\(n)")
    }
  }

  func testBulkRecategorizeSpentRoundTripWithSplitsAndTransfers() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, funID) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    let acct = await store.addAccount(kind: .cash, nickname: "Pocket", startingBalance: 10_000)!
    let acct2 = await store.addAccount(kind: .cash, nickname: "Jar", startingBalance: 0)!
    let ord = BudgetTransaction(
      payee: "Ord", categoryID: foodID, amountCents: 100, accountID: acct)
    await store.addTransaction(ord)
    let split = BudgetTransaction(payee: "Split", amountCents: 100, accountID: acct)
    await store.addTransaction(split)
    _ = await store.setTransactionSplits(id: split.id, splits: [
      TransactionSplit(categoryID: foodID, amountCents: 60),
      TransactionSplit(categoryID: funID, amountCents: 40),
    ])
    _ = await store.createTransfer(
      from: acct, to: acct2, cents: 500, date: Date(), payee: "Move")
    func spent(_ store: BudgetStore) async -> [Int] {
      let cats = await store.month.groups.flatMap(\.categories)
      return [cats.first(where: { $0.id == foodID })!.spent,
        cats.first(where: { $0.id == funID })!.spent]
    }
    let before = await spent(store)
    let ids = await store.transactions.map(\.id)
    let undo = await store.bulkRecategorize(ids: ids, categoryID: funID)
    // Only the ordinary row moves (splits fan out, transfers never spend).
    XCTAssertEqual(undo.appliedCount, 1)
    _ = await store.applyBulkUndo(undo)
    let spentAfter = await spent(store)
    XCTAssertEqual(spentAfter, before)
    let splitRow = await store.transactions.first(where: { $0.id == split.id })!
    XCTAssertTrue(splitRow.isSplit)
    XCTAssertNil(splitRow.categoryID)
  }

  // MARK: - P2-7: merge-forwarding text search, sort, and reasons

  func testMergeForwardingTextSortAndReasons() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    await store.addTransaction(BudgetTransaction(
      payee: "Apple", categoryID: foodID, amountCents: 100))
    await store.addTransaction(BudgetTransaction(
      payee: "Mango", categoryID: foodID, amountCents: 200))
    let appleID = await store.payees.first(where: { $0.name == "Apple" })!.id
    let mangoID = await store.payees.first(where: { $0.name == "Mango" })!.id
    await store.mergePayees(winnerID: mangoID, loserID: appleID)
    // Text search finds both rows under the winner's spelling.
    let textHit = await store.runQuery(TransactionQuery(text: "mango"))
    XCTAssertEqual(textHit.totalCount, 2)
    // Payee A–Z groups both rows under the single forwarded spelling.
    let byPayee = await store.runQuery(TransactionQuery(
      sort: .payeeAZ, groupBy: .payee))
    XCTAssertEqual(byPayee.sections.map(\.title), ["Mango"])
    XCTAssertEqual(byPayee.sections.first?.items.count, 2)
    // The loser id matches nothing and reports the payee reason.
    let loserOnly = await store.runQuery(TransactionQuery(payeeIDs: [appleID]))
    XCTAssertEqual(loserOnly.totalCount, 0)
    XCTAssertEqual(loserOnly.exclusionReasons, [.payees])
  }

  // MARK: - P2-8: empty id sets match nothing

  func testEmptyIdSetsMatchNothing() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (month, foodID, _) = spendMonth()
    let (store, _) = try await seedStore(dir: dir, month: month)
    let acct = await store.addAccount(kind: .cash, nickname: "Pocket", startingBalance: 10_000)!
    await store.addTransaction(BudgetTransaction(
      payee: "Shop", categoryID: foodID, amountCents: 100, accountID: acct))
    // Controls: nil (unbounded) still matches everything alive — the
    // ordinary row plus the account's opening-balance marker.
    let control = await store.runQuery(TransactionQuery())
    XCTAssertEqual(control.totalCount, 2)
    let emptyAccounts = await store.runQuery(TransactionQuery(accountIDs: []))
    XCTAssertEqual(emptyAccounts.totalCount, 0)
    let emptyCatsUnassigned = await store.runQuery(TransactionQuery(
      categoryIDs: [], includeUnassigned: true))
    XCTAssertEqual(emptyCatsUnassigned.totalCount, 0)
    let emptyCatsAssigned = await store.runQuery(TransactionQuery(
      categoryIDs: [], includeUnassigned: false))
    XCTAssertEqual(emptyCatsAssigned.totalCount, 0)
    let emptyPayees = await store.runQuery(TransactionQuery(payeeIDs: []))
    XCTAssertEqual(emptyPayees.totalCount, 0)
  }
}
