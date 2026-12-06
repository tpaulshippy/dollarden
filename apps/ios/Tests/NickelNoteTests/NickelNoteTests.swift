import XCTest

@testable import NickelNote

final class EnvelopeMathTests: XCTestCase {
  private func sampleMonth() -> BudgetMonth {
    BudgetMonth(
      monthKey: "2026-12",
      plannedIncome: 450_000,
      groups: [
        CategoryGroup(
          name: "Needs",
          categories: [
            BudgetCategory(name: "Rent", planned: 150_000, spent: 150_000),
            BudgetCategory(name: "Groceries", planned: 60_000, spent: 72_500),
          ]
        ),
        CategoryGroup(
          name: "Wants",
          categories: [BudgetCategory(name: "Dining", planned: 20_000, spent: 5_000)]
        ),
      ])
  }

  func testLeftToAssignReachesZero() {
    // 4500.00 income − (1500 + 600 + 200) assigned = 2200.00 left.
    XCTAssertEqual(EnvelopeMath.leftToAssign(sampleMonth()), 220_000)
  }

  func testFullyAssignedMonthIsZero() {
    var month = sampleMonth()
    month.groups[1].categories[0].planned += 220_000
    XCTAssertEqual(EnvelopeMath.leftToAssign(month), 0)
  }

  func testOverspentDetection() {
    let overspent = EnvelopeMath.overspentCategories(sampleMonth())
    XCTAssertEqual(overspent.map(\.name), ["Groceries"])
  }

  func testTotals() {
    XCTAssertEqual(EnvelopeMath.totalPlanned(sampleMonth()), 230_000)
    XCTAssertEqual(EnvelopeMath.totalSpent(sampleMonth()), 227_500)
  }
}

final class SyncDecisionTests: XCTestCase {
  func testUpToDateFastPath() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let outbox = OutboxStore(directory: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = SyncEngine(client: client, outbox: outbox)
    // No head yet and empty outbox → pull.
    XCTAssertEqual(engine.decide(serverMerkle: "abc"), .needsPull(serverMerkle: "abc"))
    outbox.append(.income(100))
    XCTAssertEqual(engine.decide(serverMerkle: "abc"), .needsPush)
  }

  func testOutboxChangeRoundTrip() throws {
    let change = OutboxChange.plan(categoryID: UUID(), cents: 42_00)
    let data = try JSONEncoder().encode([change])
    let decoded = try JSONDecoder().decode([OutboxChange].self, from: data)
    XCTAssertEqual(decoded, [change])
  }
}
