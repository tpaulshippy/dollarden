import Foundation
import XCTest

@testable import DollarDen

/// Plan 12: entry validation (type toggle, splits sum guard, income scoping),
/// split totals, income-category lookup, and the 200-cap selection.
final class TransactionEntryTests: XCTestCase {
  private func month() -> BudgetMonth {
    BudgetMonth(
      monthKey: "2026-12", plannedIncome: 200_000,
      groups: [
        CategoryGroup(
          name: "Income",
          categories: [BudgetCategory(name: "Salary")]),
        CategoryGroup(
          name: "Food",
          categories: [BudgetCategory(name: "Groceries")]),
      ])
  }

  private var salaryID: UUID { month().groups[0].categories[0].id }
  private var groceryID: UUID { month().groups[1].categories[0].id }

  func testSpendingValidation() {
    // Happy path.
    XCTAssertNil(
      entryValidation(
        type: .spending, payee: "Store", amountCents: 1_000,
        categoryID: groceryID, isIncomeCategory: false,
        transferFrom: nil, transferTo: nil, useSplits: false, splitRows: []))
    // Blank name, zero amount, missing item — in that order.
    XCTAssertEqual(
      entryValidation(
        type: .spending, payee: "  ", amountCents: 1_000,
        categoryID: groceryID, isIncomeCategory: false,
        transferFrom: nil, transferTo: nil, useSplits: false, splitRows: []),
      "Enter a name.")
    XCTAssertEqual(
      entryValidation(
        type: .spending, payee: "Store", amountCents: 0,
        categoryID: groceryID, isIncomeCategory: false,
        transferFrom: nil, transferTo: nil, useSplits: false, splitRows: []),
      "Enter an amount greater than zero.")
    XCTAssertEqual(
      entryValidation(
        type: .spending, payee: "Store", amountCents: 1_000,
        categoryID: nil, isIncomeCategory: false,
        transferFrom: nil, transferTo: nil, useSplits: false, splitRows: []),
      "Choose a budget item.")
  }

  func testIncomeRequiresIncomeCategory() {
    XCTAssertNil(
      entryValidation(
        type: .income, payee: "Acme", amountCents: 5_000,
        categoryID: salaryID, isIncomeCategory: true,
        transferFrom: nil, transferTo: nil, useSplits: false, splitRows: []))
    // Expense category refused for income.
    XCTAssertEqual(
      entryValidation(
        type: .income, payee: "Acme", amountCents: 5_000,
        categoryID: groceryID, isIncomeCategory: false,
        transferFrom: nil, transferTo: nil, useSplits: false, splitRows: []),
      "Income needs an income-group category.")
    // Missing item.
    XCTAssertEqual(
      entryValidation(
        type: .income, payee: "Acme", amountCents: 5_000,
        categoryID: nil, isIncomeCategory: false,
        transferFrom: nil, transferTo: nil, useSplits: false, splitRows: []),
      "Choose an income category.")
  }

  func testTransferValidation() {
    let a = UUID(), b = UUID()
    XCTAssertNil(
      entryValidation(
        type: .transfer, payee: "Move", amountCents: 5_000,
        categoryID: nil, isIncomeCategory: false,
        transferFrom: a, transferTo: b, useSplits: false, splitRows: []))
    XCTAssertEqual(
      entryValidation(
        type: .transfer, payee: "Move", amountCents: 5_000,
        categoryID: nil, isIncomeCategory: false,
        transferFrom: a, transferTo: a, useSplits: false, splitRows: []),
      "Pick two different accounts.")
    XCTAssertEqual(
      entryValidation(
        type: .transfer, payee: "Move", amountCents: 5_000,
        categoryID: nil, isIncomeCategory: false,
        transferFrom: a, transferTo: nil, useSplits: false, splitRows: []),
      "Choose both accounts.")
  }

  func testSplitSumGuard() {
    let rows = [
      SplitDraft(categoryID: groceryID, amountText: "6.00"),
      SplitDraft(categoryID: salaryID, amountText: "4.00"),
    ]
    XCTAssertEqual(splitRowsTotal(rows), 1_000)
    // Sums match → valid.
    XCTAssertNil(
      entryValidation(
        type: .spending, payee: "Store", amountCents: 1_000,
        categoryID: nil, isIncomeCategory: false,
        transferFrom: nil, transferTo: nil, useSplits: true, splitRows: rows))
    // Mismatch names the gap.
    XCTAssertEqual(
      entryValidation(
        type: .spending, payee: "Store", amountCents: 1_200,
        categoryID: nil, isIncomeCategory: false,
        transferFrom: nil, transferTo: nil, useSplits: true, splitRows: rows),
      "Splits total $10.00 — needs $12.00.")
    // Missing item / bad amount per row.
    XCTAssertEqual(
      entryValidation(
        type: .spending, payee: "Store", amountCents: 1_000,
        categoryID: nil, isIncomeCategory: false,
        transferFrom: nil, transferTo: nil, useSplits: true,
        splitRows: [SplitDraft(categoryID: nil, amountText: "10.00")]),
      "Each split needs a budget item.")
    XCTAssertEqual(
      entryValidation(
        type: .spending, payee: "Store", amountCents: 1_000,
        categoryID: nil, isIncomeCategory: false,
        transferFrom: nil, transferTo: nil, useSplits: true,
        splitRows: [SplitDraft(categoryID: groceryID, amountText: "abc")]),
      "Each split needs an amount greater than zero.")
    // Cap.
    XCTAssertEqual(
      entryValidation(
        type: .spending, payee: "Store", amountCents: 1_000,
        categoryID: nil, isIncomeCategory: false,
        transferFrom: nil, transferTo: nil, useSplits: true,
        splitRows: Array(repeating: SplitDraft(categoryID: groceryID, amountText: "0.01"), count: 21)),
      "Splits cap at 20 rows.")
  }

  func testIsIncomeCategoryID() {
    let m = month()
    let salary = m.groups[0].categories[0].id
    let grocery = m.groups[1].categories[0].id
    XCTAssertTrue(isIncomeCategoryID(salary, in: m))
    XCTAssertFalse(isIncomeCategoryID(grocery, in: m))
    XCTAssertFalse(isIncomeCategoryID(nil, in: m))
    XCTAssertFalse(isIncomeCategoryID(UUID(), in: m))
  }

  func testBulkSelectionCapsAt200() {
    var sel = BulkSelection()
    for _ in 0..<250 { _ = sel.select(UUID()) }
    XCTAssertEqual(sel.count, BulkSelection.cap)
    XCTAssertTrue(sel.isFull)
    // Toggling off frees a slot.
    let first = sel.ids.first!
    XCTAssertTrue(sel.toggle(first))
    XCTAssertEqual(sel.count, BulkSelection.cap - 1)
    XCTAssertFalse(sel.isFull)
    XCTAssertTrue(sel.toggle(first))
    XCTAssertTrue(sel.isFull)
    // selectAll truncates to the cap.
    var fresh = BulkSelection()
    let items = (0..<300).map { _ in
      BudgetTransaction(payee: "x", amountCents: 100)
    }
    let section = TransactionSection(id: "s", title: "t", items: items)
    fresh.selectAll(in: TransactionQueryResult(sections: [section]))
    XCTAssertEqual(fresh.count, BulkSelection.cap)
  }

  func testSelectAllSkipsAlreadySelected() {
    // Overlapping second tap keeps growing: the page head is already held,
    // but unselected ids later in the page still fill the cap (prefixing
    // from 0 would no-op here).
    let items = (0..<300).map { _ in
      BudgetTransaction(payee: "x", amountCents: 100)
    }
    var sel = BulkSelection()
    for id in items.prefix(150).map(\.id) { _ = sel.select(id) }
    XCTAssertEqual(sel.count, 150)
    sel.selectAll(
      in: TransactionQueryResult(sections: [TransactionSection(id: "s", title: "t", items: items)]))
    XCTAssertEqual(sel.count, BulkSelection.cap)
    XCTAssertTrue(sel.isFull)
  }

  func testPendingUploadDotsTrackOutboxDrain() async throws {
    // The pending-upload dot appears on add; a sync drain (outbox-only, no
    // row mutation) clears the derived set and publishes through the store
    // so observing views re-render.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let outbox = OutboxStore(directory: dir)
    let store = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    let tx = BudgetTransaction(payee: "Coffee", amountCents: 100)
    await store.addTransaction(tx)
    let idsAfterAdd = await store.pendingUploadTransactionIDs
    XCTAssertTrue(idsAfterAdd.contains(tx.id))
    var published = false
    let cancellable = store.objectWillChange.sink { _ in published = true }
    let drained = outbox.pending.count
    XCTAssertGreaterThan(drained, 0)
    outbox.removeFirst(drained)
    let idsAfterDrain = await store.pendingUploadTransactionIDs
    XCTAssertFalse(idsAfterDrain.contains(tx.id))
    XCTAssertTrue(published)
    _ = cancellable
  }

  func testResolvedCategoryIDPrefersExplicit() {
    let picked = UUID(), fill = UUID(), first = UUID()
    XCTAssertEqual(resolvedCategoryID(picked: picked, payeeDefault: fill, first: first), picked)
    XCTAssertEqual(resolvedCategoryID(picked: nil, payeeDefault: fill, first: first), fill)
    XCTAssertEqual(resolvedCategoryID(picked: nil, payeeDefault: nil, first: first), first)
    XCTAssertNil(resolvedCategoryID(picked: nil, payeeDefault: nil, first: nil))
  }

  func testTransferEditEndpoints() async throws {
    // Edit-sheet transfer endpoints: direction derives from the signed pair —
    // the positive leg leaves toward the partner, the negative leg arrives
    // from it; non-legs resolve nil.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let outbox = OutboxStore(directory: dir)
    let store = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    let fromOpt = await store.addAccount(kind: .banking, nickname: "Checking")
    let fromID = try XCTUnwrap(fromOpt)
    let toOpt = await store.addAccount(kind: .banking, nickname: "Savings")
    let toID = try XCTUnwrap(toOpt)
    let moved = await store.createTransfer(
      from: fromID, to: toID, cents: 5_000, date: Date(), payee: "Move")
    XCTAssertTrue(moved)

    let txs = await store.transactions
    let outLeg = try XCTUnwrap(
      txs.first(where: { $0.transferID != nil && $0.accountID == fromID }))
    let ends = await transferEditEndpoints(for: outLeg, in: store)
    XCTAssertEqual(ends?.from, "Checking")
    XCTAssertEqual(ends?.to, "Savings")

    // Incoming leg reads partner → own (same accounts, mirrored direction).
    let inLeg = try XCTUnwrap(
      txs.first(where: { $0.transferID != nil && $0.accountID == toID }))
    XCTAssertLessThan(inLeg.amountCents, 0)
    let inEnds = await transferEditEndpoints(for: inLeg, in: store)
    XCTAssertEqual(inEnds?.from, "Checking")
    XCTAssertEqual(inEnds?.to, "Savings")

    let ordinary = BudgetTransaction(payee: "Coffee", amountCents: 100)
    let noEnds = await transferEditEndpoints(for: ordinary, in: store)
    XCTAssertNil(noEnds)
    // A leg pointing at a deleted account resolves nil (sheet keeps pickers).
    var dangling = outLeg
    dangling.transferAccountID = UUID()
    let danglingEnds = await transferEditEndpoints(for: dangling, in: store)
    XCTAssertNil(danglingEnds)
  }
}
