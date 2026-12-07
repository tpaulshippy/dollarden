import Foundation
import XCTest

@testable import DollarDen

/// Plan 11 phases 1–2 + 4: group/category CRUD, hide, reorder persistence,
/// undo restores, structure LWW sync (spent-preserving adopt, tombstone
/// convergence, planned-edit coherence), and hero/lens math.
///
/// Actor rule (matches the existing suites): every store touch hoists to an
/// `await` local first — `XCT*` autoclosures never touch the actor.
@MainActor
final class BudgetStructureTests: XCTestCase {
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
    return (BudgetStore(monthKey: monthKey, directory: dir, outbox: outbox), outbox)
  }

  private func seedMonth() -> BudgetMonth {
    let giv = CategoryGroup(
      name: "Giving",
      categories: [
        BudgetCategory(name: "Tithe", planned: 50_000, spent: 10_000),
        BudgetCategory(name: "Gifts", planned: 20_000, spent: 25_000),
      ])
    let food = CategoryGroup(
      name: "Food",
      categories: [BudgetCategory(name: "Groceries", planned: 60_000, spent: 60_000)])
    return BudgetMonth(monthKey: "2026-12", plannedIncome: 200_000, groups: [giv, food])
  }

  private func groupNames(_ store: BudgetStore) -> [String] {
    store.month.groups.map(\.name)
  }

  // MARK: - Groups

  func testAddRenameDeleteRestoreGroup() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: seedMonth())

    let added = store.addGroup(name: "  Fun  ")
    let gid = try XCTUnwrap(added)
    XCTAssertEqual(groupNames(store), ["Giving", "Food", "Fun"])

    // Blank names are a no-op.
    let blank = store.addGroup(name: "   ")
    XCTAssertNil(blank)
    XCTAssertEqual(store.month.groups.count, 3)

    store.renameGroup(id: gid, name: "Play")
    XCTAssertEqual(groupNames(store).last, "Play")

    // Blank / unknown renames are a no-op.
    store.renameGroup(id: gid, name: "  ")
    store.renameGroup(id: UUID(), name: "Ghost")
    XCTAssertEqual(groupNames(store).last, "Play")

    // Single Income-group rule: a second income group is refused.
    let incomeID = store.addGroup(name: "Income")
    XCTAssertNotNil(incomeID)
    let dupIncome = store.addGroup(name: "income")
    XCTAssertNil(dupIncome)
    store.renameGroup(id: gid, name: "INCOME")
    let playName = store.month.groups.first(where: { $0.id == gid })?.name
    XCTAssertEqual(playName, "Play")

    // Delete returns the payload; restore puts it back at its index.
    let removed = store.deleteGroup(id: gid)
    XCTAssertEqual(removed?.name, "Play")
    XCTAssertEqual(store.month.groups.count, 3)  // +Income
    store.restoreGroup(removed!, at: 1)
    XCTAssertEqual(groupNames(store)[1], "Play")

    // Structure envelopes ride the budget entity, month-scoped.
    let entries = outbox.entries
    XCTAssertFalse(entries.isEmpty)
    XCTAssertTrue(entries.allSatisfy { $0.entity == SyncEntity.budget })
    XCTAssertTrue(entries.allSatisfy { $0.monthKey == "2026-12" })
  }

  func testMoveGroup() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: seedMonth())

    let groups = store.month.groups
    let foodID = groups[1].id
    store.moveGroup(id: foodID, to: 0)
    XCTAssertEqual(groupNames(store), ["Food", "Giving"])
    // Unknown ids and clamped indices never crash.
    store.moveGroup(id: UUID(), to: 0)
    store.moveGroup(id: foodID, to: 99)
    XCTAssertEqual(groupNames(store), ["Giving", "Food"])
  }

  // MARK: - Categories

  func testAddRenameHideDeleteRestoreCategory() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: seedMonth())

    let groups = store.month.groups
    let foodID = groups[1].id
    let added = store.addCategory(groupID: foodID, name: "Dining", planned: 15_000)
    let cid = try XCTUnwrap(added)
    let foodCats = store.month.groups[1].categories.map(\.name)
    XCTAssertEqual(foodCats, ["Groceries", "Dining"])

    // Unknown groups and blank names are a no-op.
    let ghost = store.addCategory(groupID: UUID(), name: "Ghost")
    XCTAssertNil(ghost)
    let blank = store.addCategory(groupID: foodID, name: "   ")
    XCTAssertNil(blank)
    let neg = store.addCategory(groupID: foodID, name: "Neg", planned: -5)
    XCTAssertNil(neg)

    store.renameCategory(id: cid, name: "Restaurants")
    let renamed = store.month.groups[1].categories.last?.name
    XCTAssertEqual(renamed, "Restaurants")
    store.renameCategory(id: cid, name: " ")
    let stillRenamed = store.month.groups[1].categories.last?.name
    XCTAssertEqual(stillRenamed, "Restaurants")

    // Hide keeps totals (plan 11 §6: warn but allow).
    store.setCategoryHidden(id: cid, hidden: true)
    let snapHidden = store.month
    XCTAssertEqual(snapHidden.groups[1].categories.last?.isHidden, true)
    XCTAssertEqual(EnvelopeMath.totalPlanned(snapHidden), 50_000 + 20_000 + 60_000 + 15_000)

    // Delete + restore round-trips the full row (spent included).
    store.addTransaction(
      BudgetTransaction(payee: "Sushi", categoryID: cid, amountCents: 3_000))
    let backup = store.deleteCategory(id: cid)
    XCTAssertNotNil(backup)
    let afterDelete = store.month.groups[1].categories.map(\.name)
    XCTAssertEqual(afterDelete, ["Groceries"])
    store.restoreCategory(
      groupID: backup!.groupID, index: backup!.index, category: backup!.category)
    let restoredSnap = store.month
    let restored = restoredSnap.groups[1].categories.last
    XCTAssertEqual(restored?.name, "Restaurants")
    XCTAssertEqual(restored?.spent, 3_000)
    XCTAssertEqual(restored?.isHidden, true)
  }

  func testMoveCategoryWithinAndAcrossGroups() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: seedMonth())

    let groups = store.month.groups
    let givID = groups[0].id
    let foodID2 = groups[1].id
    let giftsID = groups[0].categories[1].id
    // Within-group reorder.
    store.moveCategory(id: giftsID, toGroup: givID, at: 0)
    let givOrder = store.month.groups[0].categories.map(\.name)
    XCTAssertEqual(givOrder, ["Gifts", "Tithe"])
    // Cross-group move keeps fields (spent rides the id).
    store.moveCategory(id: giftsID, toGroup: foodID2, at: 0)
    let foodSnap = store.month.groups[1].categories
    XCTAssertEqual(foodSnap.map(\.name), ["Gifts", "Groceries"])
    XCTAssertEqual(foodSnap.first?.spent, 25_000)
    // Unknown ids/groups are a no-op.
    store.moveCategory(id: UUID(), toGroup: foodID2, at: 0)
    store.moveCategory(id: giftsID, toGroup: UUID(), at: 0)
    let foodFinal = store.month.groups[1].categories.map(\.name)
    XCTAssertEqual(foodFinal, ["Gifts", "Groceries"])
  }

  func testReorderPersistsAcrossReload() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    var (store, _) = try await seedStore(dir: dir, month: seedMonth())
    var groups = store.month.groups
    let foodID = groups[1].id
    let givID = groups[0].id
    store.moveGroup(id: foodID, to: 0)
    groups = store.month.groups
    let giftsID = groups[1].categories[1].id
    store.moveCategory(id: giftsID, toGroup: givID, at: 0)
    let dining = store.addCategory(groupID: foodID, name: "Dining")
    XCTAssertNotNil(dining)

    // Reload from disk: order + hidden + tombstones survive.
    let reloaded = BudgetStore(
      monthKey: "2026-12", directory: dir, outbox: OutboxStore(directory: dir))
    store = reloaded
    XCTAssertEqual(groupNames(store), ["Food", "Giving"])
    let givCats = store.month.groups[1].categories.map(\.name)
    XCTAssertEqual(givCats, ["Gifts", "Tithe"])
    let foodCats = store.month.groups[0].categories.map(\.name)
    XCTAssertEqual(foodCats, ["Groceries", "Dining"])
  }

  // MARK: - Structure sync (LWW, spent-preserving, tombstones)

  func testStructureAdoptPreservesSpentAndRejectsStale() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: seedMonth())

    let localSpent = store.month.groups[0].categories[0].spent
    XCTAssertEqual(localSpent, 10_000)

    // Remote payload renames + re-plans but carries zero spent: adopt keeps
    // local spent (event-sourced), takes names/planned/order. Payload reuses
    // the store's ids (structure rows are merge-by-id).
    var remote = store.month.groups
    remote[0].categories[0].spent = 0
    remote[0].categories[0].planned = 99_000
    remote[0].categories[0].name = "Tithe (new)"
    let fresh = MonthStructure(groups: remote, updatedAt: Date())
    let adoptedFresh = store.applyStructurePayload(fresh)
    XCTAssertTrue(adoptedFresh)
    let adopted = store.month.groups[0].categories[0]
    XCTAssertEqual(adopted.name, "Tithe (new)")
    XCTAssertEqual(adopted.planned, 99_000)
    XCTAssertEqual(adopted.spent, 10_000)

    // Stale payloads are a no-op.
    let stale = MonthStructure(groups: seedMonth().groups, updatedAt: .distantPast)
    let adoptedStale = store.applyStructurePayload(stale)
    XCTAssertFalse(adoptedStale)
    let kept = store.month.groups[0].categories[0].name
    XCTAssertEqual(kept, "Tithe (new)")
  }

  func testStructureDeleteConvergesViaTombstones() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: seedMonth())

    let preDelete = store.month.groups
    let giftsID = preDelete[0].categories[1].id
    _ = store.deleteCategory(id: giftsID)

    // A remote payload that still carries the deleted row is filtered.
    // Payload reuses the pre-delete ids (merge-by-id).
    let payload = MonthStructure(
      groups: preDelete,
      deletedGroupIDs: [],
      deletedCategoryIDs: [],
      updatedAt: Date().addingTimeInterval(60))
    let adopted = store.applyStructurePayload(payload)
    XCTAssertTrue(adopted)
    let alive = store.month.groups.flatMap(\.categories).map(\.id)
    XCTAssertFalse(alive.contains(giftsID))

    // A whole-group delete tombstones its categories too.
    let afterAdopt = store.month.groups
    let foodID = try XCTUnwrap(afterAdopt.first(where: { $0.name == "Food" })?.id)
    let foodCatIDs = afterAdopt.first(where: { $0.name == "Food" })?.categories.map(\.id) ?? []
    _ = store.deleteGroup(id: foodID)
    let deleted = store.deletedCategoryIDs
    XCTAssertTrue(deleted.contains(where: { foodCatIDs.contains($0) }))
  }

  func testPlannedEditBeatsStaleStructurePage() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: seedMonth())

    // Local planned edit bumps the clock…
    let titheID = store.month.groups[0].categories[0].id
    store.setPlanned(categoryID: titheID, cents: 77_000)

    // …so a stale whole-structure page (older than the edit) is rejected.
    let stale = MonthStructure(groups: seedMonth().groups, updatedAt: .distantPast)
    let adoptedStale = store.applyStructurePayload(stale)
    XCTAssertFalse(adoptedStale)
    let kept = store.month.groups[0].categories[0].planned
    XCTAssertEqual(kept, 77_000)

    // And remote .plan applies move planned absolutely (existing path).
    store.applyRemoteChange(
      monthKey: "2026-12", change: .plan(categoryID: titheID, cents: 80_000))
    let moved = store.month.groups[0].categories[0].planned
    XCTAssertEqual(moved, 80_000)
  }

  func testStructureEnvelopeRoundTripsThroughOutbox() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: seedMonth())
    let funID = store.addGroup(name: "Fun")
    XCTAssertNotNil(funID)

    // The last envelope carries the full structure with the new group.
    let pending = outbox.pending
    let structures = pending.compactMap { change -> MonthStructure? in
      if case .structure(let s) = change { return s }
      return nil
    }
    XCTAssertFalse(structures.isEmpty)
    XCTAssertTrue(structures.last!.groups.contains(where: { $0.name == "Fun" }))

    // Codable round-trip (blind pipeline is JSON-opaque).
    let data = try JSONEncoder().encode(structures.last!)
    let decoded = try JSONDecoder().decode(MonthStructure.self, from: data)
    XCTAssertEqual(decoded, structures.last!)

    // Two devices converge: B adopts A's newer payload wholesale.
    let dirB = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dirB) }
    let (storeB, _) = try await seedStore(dir: dirB, month: seedMonth())
    let adopted = await storeB.applyStructurePayload(structures.last!)
    XCTAssertTrue(adopted)
    let namesB = await storeB.month.groups.map(\.name)
    XCTAssertTrue(namesB.contains("Fun"))
  }

  // MARK: - Hidden decodes tolerant + hidden math

  func testHiddenDecodesTolerantAndCountsInTotals() async throws {
    // Pre-11 snapshots (no `isHidden` key) decode as visible.
    let raw = """
      {"id":"00000000-0000-0000-0000-000000000001","name":"Old","planned":100,"spent":40,"carryover":true}
      """.data(using: .utf8)!
    let decoded = try JSONDecoder().decode(BudgetCategory.self, from: raw)
    XCTAssertEqual(decoded.isHidden, false)
    XCTAssertEqual(decoded.carryover, true)

    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: seedMonth())
    let titheID = store.month.groups[0].categories[0].id
    store.setCategoryHidden(id: titheID, hidden: true)
    // Hidden rows stay in planned/spent/overspent math.
    let snap = store.month
    XCTAssertEqual(EnvelopeMath.totalPlanned(snap), 130_000)
    XCTAssertEqual(EnvelopeMath.totalSpent(snap), 95_000)
    XCTAssertEqual(EnvelopeMath.overspentCategories(snap).map(\.name), ["Gifts"])
  }

  // MARK: - Hero + lens math (snapshot matrix core)

  func testHeroStates() {
    // Empty: no groups, no income.
    let empty = BudgetMonth(monthKey: "2026-12")
    XCTAssertEqual(EnvelopeMath.leftToAssign(empty), 0)

    // Assigned: income == planned.
    var month = seedMonth()  // planned 130k, income 200k → 70k left
    XCTAssertEqual(EnvelopeMath.leftToAssign(month), 70_000)
    month.plannedIncome = 130_000
    XCTAssertEqual(EnvelopeMath.leftToAssign(month), 0)

    // Over: planned exceeds income.
    month.plannedIncome = 100_000
    XCTAssertEqual(EnvelopeMath.leftToAssign(month), -30_000)
  }

  func testLensReadingsPerCategory() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: seedMonth())
    // Tithe: planned 50k, spent 10k → remaining 40k.
    let snap = store.month
    let tithe = snap.groups[0].categories[0]
    XCTAssertEqual(tithe.planned, 50_000)
    XCTAssertEqual(tithe.spent, 10_000)
    XCTAssertEqual(tithe.remaining, 40_000)
    // Gifts overspent: planned 20k, spent 25k → remaining -5k.
    let gifts = snap.groups[0].categories[1]
    XCTAssertTrue(gifts.isOverspent)
    XCTAssertEqual(gifts.remaining, -5_000)
    // Lens memory defaults to Planned, persists per month.
    XCTAssertEqual(LensMemory.load(monthKey: "2026-12-testlens"), .planned)
    LensMemory.save(.remaining, monthKey: "2026-12-testlens")
    XCTAssertEqual(LensMemory.load(monthKey: "2026-12-testlens"), .remaining)
    LensMemory.save(.planned, monthKey: "2026-12-testlens")
  }
}
