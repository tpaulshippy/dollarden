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

  func testMoveCategorySameSpotSkipsWrite() async throws {
    // Same-spot moves (P1-4, mirrors `moveGroup`): no write, no LWW bump —
    // a drag that lands home must not steal a newer structure page's win.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: seedMonth())

    let givID = store.month.groups[0].id
    let foodID = store.month.groups[1].id
    let titheID = store.month.groups[0].categories[0].id
    let groceriesID = store.month.groups[1].categories[0].id
    let v0 = store.structureVersion
    let base = outbox.pending.count
    // Same group, same index.
    store.moveCategory(id: titheID, toGroup: givID, at: 0)
    // Same group, out-of-range index on a single-category group clamps home
    // (no trap, no write — previously this indexed past the end).
    store.moveCategory(id: groceriesID, toGroup: foodID, at: 99)
    store.moveCategory(id: titheID, toGroup: givID, at: -99)
    XCTAssertEqual(store.structureVersion, v0)
    XCTAssertEqual(outbox.pending.count, base)
    XCTAssertEqual(store.month.groups[0].categories.map(\.name), ["Tithe", "Gifts"])
    XCTAssertEqual(store.month.groups[1].categories.map(\.name), ["Groceries"])
    // A real move still writes + bumps.
    store.moveCategory(id: titheID, toGroup: givID, at: 1)
    XCTAssertEqual(store.month.groups[0].categories.map(\.name), ["Gifts", "Tithe"])
    XCTAssertGreaterThan(store.structureVersion, v0)
    XCTAssertGreaterThan(outbox.pending.count, base)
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

    // A remote payload that still carries the deleted row is filtered when
    // it also carries the delete clock (per-id tombstones, P0-1).
    // Payload reuses the pre-delete ids (merge-by-id).
    let marks = store.deletedCategoryIDs.map { TombstoneMark(id: $0.key, at: $0.value) }
    let v1 = store.structureVersion
    let payload = MonthStructure(
      groups: preDelete,
      deletedGroupIDs: [],
      deletedCategoryIDs: marks,
      updatedAt: v1.addingTimeInterval(60))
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
    XCTAssertTrue(deleted.keys.contains(where: { foodCatIDs.contains($0) }))
  }

  func testStructureDeleteRestoreConvergesAcrossTwoStores() async throws {
    // Delete → sync → restore → sync (P0-1): B adopts A's delete page
    // (row filtered), then A's newer restore page (row back, tombstone
    // dropped) — and B's rebroadcast carries no stale tombstone (no flap).
    let dirA = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dirA) }
    let dirB = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dirB) }
    let (storeA, _) = try await seedStore(dir: dirA, month: seedMonth())
    let (storeB, _) = try await seedStore(dir: dirB, month: seedMonth())
    let giftsID = try XCTUnwrap(
      storeA.month.groups.first?.categories.first(where: { $0.name == "Gifts" })?.id)

    // A deletes; B adopts the delete page.
    let removed = try XCTUnwrap(storeA.deleteCategory(id: giftsID))
    let deletePage = MonthStructure(
      groups: storeA.month.groups,
      deletedGroupIDs: storeA.deletedGroupIDs.map { TombstoneMark(id: $0.key, at: $0.value) },
      deletedCategoryIDs: storeA.deletedCategoryIDs.map { TombstoneMark(id: $0.key, at: $0.value) },
      updatedAt: storeA.structureVersion)
    let adoptedDelete = storeB.applyStructurePayload(deletePage)
    XCTAssertTrue(adoptedDelete)
    let aliveB = storeB.month.groups.flatMap(\.categories).map(\.id)
    XCTAssertFalse(aliveB.contains(giftsID))

    // A restores locally (view undo); B adopts the newer restore page.
    storeA.restoreCategory(groupID: removed.groupID, index: removed.index, category: removed.category)
    XCTAssertNil(storeA.deletedCategoryIDs[giftsID])
    let restorePage = MonthStructure(
      groups: storeA.month.groups,
      deletedGroupIDs: storeA.deletedGroupIDs.map { TombstoneMark(id: $0.key, at: $0.value) },
      deletedCategoryIDs: storeA.deletedCategoryIDs.map { TombstoneMark(id: $0.key, at: $0.value) },
      updatedAt: storeA.structureVersion)
    XCTAssertGreaterThan(restorePage.updatedAt, deletePage.updatedAt)
    let adoptedRestore = storeB.applyStructurePayload(restorePage)
    XCTAssertTrue(adoptedRestore)
    XCTAssertNil(storeB.deletedCategoryIDs[giftsID])
    let revivedB = storeB.month.groups.flatMap(\.categories).map(\.id)
    XCTAssertTrue(revivedB.contains(giftsID))

    // The stale delete page no longer re-kills the row (version guard).
    let adoptedStale = storeB.applyStructurePayload(deletePage)
    XCTAssertFalse(adoptedStale)
    let stillAlive = storeB.month.groups.flatMap(\.categories).map(\.id)
    XCTAssertTrue(stillAlive.contains(giftsID))
  }

  func testDivergentStructureWritersLastWins() async throws {
    // Whole-month LWW data-loss window (P1-1, documented): two devices edit
    // different parts of the same base; the newer page wins WHOLESALE and
    // the loser's change is dropped (no field merge). Callers accept this:
    // structure edits are same-user / serialized in practice.
    let dirA = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dirA) }
    let dirB = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dirB) }
    let (storeA, _) = try await seedStore(dir: dirA, month: seedMonth())
    let (storeB, _) = try await seedStore(dir: dirB, month: seedMonth())

    // A renames Giving → Charity (older page).
    let givingA = try XCTUnwrap(storeA.month.groups.first(where: { $0.name == "Giving" }))
    storeA.renameGroup(id: givingA.id, name: "Charity")
    let pageA = MonthStructure(
      groups: storeA.month.groups,
      deletedGroupIDs: storeA.deletedGroupIDs.map { TombstoneMark(id: $0.key, at: $0.value) },
      deletedCategoryIDs: storeA.deletedCategoryIDs.map { TombstoneMark(id: $0.key, at: $0.value) },
      updatedAt: storeA.structureVersion)

    // B adds a category (newer page, forced 60s ahead for determinism).
    let givingB = try XCTUnwrap(storeB.month.groups.first(where: { $0.name == "Giving" }))
    let addedB = storeB.addCategory(groupID: givingB.id, name: "Extra", planned: 1_000)
    XCTAssertNotNil(addedB)
    let pageB = MonthStructure(
      groups: storeB.month.groups,
      deletedGroupIDs: storeB.deletedGroupIDs.map { TombstoneMark(id: $0.key, at: $0.value) },
      deletedCategoryIDs: storeB.deletedCategoryIDs.map { TombstoneMark(id: $0.key, at: $0.value) },
      updatedAt: pageA.updatedAt.addingTimeInterval(60))

    // Newer wins wholesale on both sides: A's rename is gone, B's category
    // survives; the older page is then rejected everywhere.
    let adoptedB = storeA.applyStructurePayload(pageB)
    XCTAssertTrue(adoptedB)
    let namesA = storeA.month.groups.map(\.name)
    XCTAssertTrue(namesA.contains("Giving"))
    XCTAssertFalse(namesA.contains("Charity"))
    let catsA = storeA.month.groups.first(where: { $0.name == "Giving" })?.categories
      .map(\.name) ?? []
    XCTAssertTrue(catsA.contains("Extra"))
    let rejectedA = storeB.applyStructurePayload(pageA)
    XCTAssertFalse(rejectedA)
    let catsB = storeB.month.groups.first(where: { $0.name == "Giving" })?.categories
      .map(\.name) ?? []
    XCTAssertTrue(catsB.contains("Extra"))
  }

  func testIncomeOnlyWriteLeavesStructureClock() async throws {
    // `.income`-only writes (local or remote) must not advance
    // `structureVersion` (P1-1/P2-2): a paycheck edit cannot steal a newer
    // structure page's win.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: seedMonth())
    let v0 = store.structureVersion
    store.applyRemoteChange(monthKey: "2026-12", change: .income(210_000))
    XCTAssertEqual(store.month.plannedIncome, 210_000)
    XCTAssertEqual(store.structureVersion, v0)
    // And a newer structure page still adopts cleanly afterwards.
    let page = MonthStructure(
      groups: store.month.groups, updatedAt: v0.addingTimeInterval(60))
    XCTAssertTrue(store.applyStructurePayload(page))
    XCTAssertEqual(store.month.plannedIncome, 210_000)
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

  func testRestoreCategoryWithoutHomeKeepsTombstone() async throws {
    // Restore with nowhere to land (all groups gone) is a no-op that keeps
    // delete-wins (P1-2): the row is not inserted AND the tombstone is not
    // cleared, so a later sync still filters the id.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let solo = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(name: "Solo", categories: [BudgetCategory(name: "Only", planned: 1_000)])])
    let (store, _) = try await seedStore(dir: dir, month: solo)
    let groupID = try XCTUnwrap(store.month.groups.first?.id)
    let cat = try XCTUnwrap(store.month.groups.first?.categories.first)
    _ = store.deleteCategory(id: cat.id)
    XCTAssertNotNil(store.deletedCategoryIDs[cat.id])
    _ = store.deleteGroup(id: groupID)
    XCTAssertTrue(store.month.groups.isEmpty)

    store.restoreCategory(groupID: groupID, index: 0, category: cat)
    XCTAssertTrue(store.month.groups.isEmpty)
    XCTAssertNotNil(store.deletedCategoryIDs[cat.id])
  }

  func testAdoptedStructureRefoldsBothOrders() async throws {
    // Unknown ids adopted by a structure page re-fold spent from the local
    // register (P1-5) — whichever page lands first.
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: seedMonth())
    let freshID = UUID()
    let fresh = BudgetCategory(id: freshID, name: "New", planned: 5_000)
    var withFresh = seedMonth().groups
    withFresh[0].categories.append(fresh)

    // Transaction-page-first: the row lands before its category exists
    // (spent cannot bump yet), then the structure page refolds it.
    let txFirst = BudgetTransaction(
      date: Date(), payee: "Coffee", categoryID: freshID, amountCents: 450)
    store.applyRemoteChange(monthKey: "2026-12", change: .transaction(txFirst))
    let page1 = MonthStructure(
      groups: withFresh, updatedAt: store.structureVersion.addingTimeInterval(60))
    XCTAssertTrue(store.applyStructurePayload(page1))
    let adoptedFirst = store.month.groups.flatMap(\.categories).first(where: { $0.id == freshID })
    XCTAssertEqual(adoptedFirst?.spent, 450)

    // Structure-page-first: the category lands with nothing to fold, then
    // the transaction bumps it live.
    let dirB = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dirB) }
    let (storeB, _) = try await seedStore(dir: dirB, month: seedMonth())
    let page2 = MonthStructure(
      groups: withFresh, updatedAt: storeB.structureVersion.addingTimeInterval(60))
    XCTAssertTrue(storeB.applyStructurePayload(page2))
    let adoptedEmpty = storeB.month.groups.flatMap(\.categories)
      .first(where: { $0.id == freshID })
    XCTAssertEqual(adoptedEmpty?.spent, 0)
    storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(txFirst))
    let adoptedBumped = storeB.month.groups.flatMap(\.categories)
      .first(where: { $0.id == freshID })
    XCTAssertEqual(adoptedBumped?.spent, 450)
  }

  func testClosedMonthRefusesAllStructureMutations() async throws {
    // Closed months are immutable: every structure/budget mutation is
    // a no-op, remote month-scoped writes are gated, and household rows
    // still converge. Exhaustive: every public budget/structure/income/fund
    // mutator is exercised below and the outbox must not grow.
    // (Transaction-register and household-ledger mutators are out of scope:
    // the coordinator gateway already rejects ALL edits on closed months
    // with `monthClosed`, and household rows must converge through closed
    // stores — see the payee assertion at the end.)
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: seedMonth())
    _ = store.ensureIncomeCategory(named: "Paycheck")
    store.setPlannedIncome(200_000)
    let heldID = try XCTUnwrap(store.expectations.first?.id)
    let payCatID = try XCTUnwrap(store.expectations.first?.incomeCategoryID)
    let originalAmount = try XCTUnwrap(store.expectations.first?.expectedAmount)
    // P0-2 setup while open: flag + assign a fund so the closed battery has
    // a mapping to (not) touch.
    let groupID = try XCTUnwrap(store.month.groups.first(where: { $0.name == "Giving" })?.id)
    let catID = try XCTUnwrap(
      store.month.groups.first(where: { $0.name == "Giving" })?.categories.first?.id)
    let giftsID = try XCTUnwrap(
      store.month.groups.first(where: { $0.name == "Giving" })?.categories.last?.id)
    let saveID = try XCTUnwrap(
      store.addAccount(kind: .banking, nickname: "Save", startingBalance: 100_000))
    store.setFundState(categoryID: catID, isFund: true)
    XCTAssertTrue(store.setAssignedFunds(accountID: saveID, fundIDs: [catID]))
    store.setClosedFlag(true)
    let base = outbox.pending.count

    XCTAssertNil(store.addGroup(name: "Late"))
    store.renameGroup(id: groupID, name: "Renamed")
    store.moveGroup(id: groupID, to: 1)
    XCTAssertNil(store.deleteGroup(id: groupID))
    store.restoreGroup(CategoryGroup(name: "Ghost"), at: 0)
    XCTAssertNil(store.addCategory(groupID: groupID, name: "Late", planned: 1))
    store.renameCategory(id: catID, name: "Renamed")
    store.setCategoryHidden(id: catID, hidden: true)
    store.moveCategory(id: catID, toGroup: groupID, at: 0)
    XCTAssertNil(store.deleteCategory(id: catID))
    store.restoreCategory(
      groupID: groupID, index: 0,
      category: BudgetCategory(name: "Ghost", planned: 1))
    store.setPlanned(categoryID: catID, cents: 1)
    store.coverOverspending(from: catID, to: giftsID, cents: 100)
    store.setFundState(categoryID: catID, isFund: true)
    store.setHeldForNextMonth(id: heldID, held: true)
    // P1-1 scalar + P0-1 paycheck battery: all no-ops.
    store.setPlannedIncome(999_999)
    XCTAssertNil(
      store.addIncomeExpectation(
        name: "Late", incomeCategoryID: payCatID, expectedAmount: 10_000))
    var edited = try XCTUnwrap(store.expectations.first(where: { $0.id == heldID }))
    edited.expectedAmount += 1
    store.updateIncomeExpectation(edited)
    store.deleteIncomeExpectation(id: heldID)
    XCTAssertNil(store.ensureIncomeCategory(named: "Second job"))
    // P0-2 assign/unassign refuse (false, mapping untouched).
    XCTAssertFalse(store.setAssignedFunds(accountID: saveID, fundIDs: [catID]))
    XCTAssertFalse(store.setAssignedFunds(accountID: saveID, fundIDs: []))
    XCTAssertFalse(store.unassignFund(catID))

    let names = store.month.groups.map(\.name)
    XCTAssertEqual(names, ["Income", "Giving", "Food"])
    XCTAssertEqual(
      store.month.groups.first(where: { $0.name == "Giving" })?.categories.first?.planned,
      50_000)
    let giving = store.month.groups.first(where: { $0.name == "Giving" })
    XCTAssertFalse(giving?.categories.first?.isHidden ?? true)
    // P0-2 setup survived (flagged before close); the closed
    // `setFundState` re-flag above changed nothing.
    XCTAssertEqual(store.liveFunds.count, 1)
    XCTAssertEqual(store.liveFunds.first?.state.id, catID)
    XCTAssertFalse(store.expectations.first?.heldForNextMonth ?? true)
    XCTAssertTrue(store.deletedGroupIDs.isEmpty)
    XCTAssertTrue(store.deletedCategoryIDs.isEmpty)
    // P0-1/P1-1 income battery left no trace: same row, same amount, no
    // add, no delete, scalar untouched.
    XCTAssertEqual(store.expectations.count, 1)
    XCTAssertEqual(store.expectations.first?.expectedAmount, originalAmount)
    XCTAssertEqual(store.month.plannedIncome, 200_000)
    // P0-2 mapping untouched (still assigned here).
    XCTAssertEqual(store.assignedAccountID(for: catID), saveID)
    // Nothing enqueued while closed.
    XCTAssertEqual(outbox.pending.count, base)

    // Remote month-scoped writes no-op (structure + plan + transaction).
    let v0 = store.structureVersion
    let remote = MonthStructure(
      groups: [], updatedAt: v0.addingTimeInterval(60))
    XCTAssertFalse(store.applyStructurePayload(remote))
    XCTAssertEqual(store.structureVersion, v0)
    try store.applyRemoteBatch([
      ("2026-12", .plan(categoryID: catID, cents: 999)),
      ("2026-12", .structure(remote)),
      ("2026-12", .income(1)),
    ], monthKey: "2026-12")
    XCTAssertEqual(
      store.month.groups.first(where: { $0.name == "Giving" })?.categories.first?.planned,
      50_000)
    XCTAssertEqual(store.month.plannedIncome, 200_000)
    XCTAssertEqual(store.structureVersion, v0)

    // Household rows still converge through a closed store.
    let before = outbox.pending.count
    store.applyRemoteChange(
      monthKey: "2026-12", change: .payee(Payee(name: "Closed-friend")))
    XCTAssertTrue(store.payees.contains(where: { $0.name == "Closed-friend" }))
    XCTAssertEqual(outbox.pending.count, before)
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
