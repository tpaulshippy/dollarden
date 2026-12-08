import Foundation
import XCTest

@testable import DollarDen

/// Plan 14 review P0-1: same-tab deep links react (the Track view observes
/// the shared router) and one-shots are consumed/cleared exactly once.
final class DenRouterTests: XCTestCase {
  func testSameTabDeepLinkUpdatesQuery() {
    // Already on Track: a category tap still replaces the filter payload
    // (observation, not navigation, drives the same-tab update).
    let router = DenRouter(tab: .track)
    let first = TransactionQuery(categoryIDs: [UUID()], includeUnassigned: false)
    router.showTransactions(first)
    XCTAssertEqual(router.tab, .track)
    XCTAssertEqual(router.trackQuery, first)
    let second = TransactionQuery(text: "coffee")
    router.showTransactions(second)
    XCTAssertEqual(router.tab, .track)
    XCTAssertEqual(router.trackQuery, second)
    // The Clear-filter control path clears back to the local scope.
    router.trackQuery = nil
    XCTAssertNil(router.trackQuery)
  }

  func testEditOneShotConsumesExactlyOnce() {
    let router = DenRouter()
    let id = UUID()
    router.editTransaction(id)
    XCTAssertEqual(router.tab, .track)
    XCTAssertEqual(router.editTransactionID, id)
    // First consume returns the id; the one-shot clears so a re-render
    // never re-presents the sheet.
    XCTAssertEqual(router.consumeEditTransactionID(), id)
    XCTAssertNil(router.editTransactionID)
    XCTAssertNil(router.consumeEditTransactionID())
  }

  func testMonthJumpConsumesExactlyOnce() {
    // P1-3: monthKey set → consume swaps + clears → second fire no-ops.
    let router = DenRouter()
    router.monthKey = "2026-11"
    XCTAssertEqual(router.consumeMonthJump(), "2026-11")
    XCTAssertNil(router.monthKey)
    XCTAssertNil(router.consumeMonthJump())
  }

  func testTransactionsViewObservesSharedRouter() async throws {
    // The Track view holds the SAME router instance the tabs mutate, so
    // same-tab deep links reach `activeQuery`/chip/`onChange` (P0-1).
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let outbox = OutboxStore(directory: dir)
    let store = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    let router = DenRouter()
    let view = TransactionsView(store: store, router: router)
    XCTAssertTrue(view.router === router)
    let query = TransactionQuery(categoryIDs: [UUID()], includeUnassigned: false)
    router.showTransactions(query)
    XCTAssertEqual(view.router.trackQuery, query)
  }
}
