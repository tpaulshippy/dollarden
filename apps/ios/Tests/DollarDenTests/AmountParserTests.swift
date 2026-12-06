import XCTest

@testable import DollarDen

final class AmountParserTests: XCTestCase {
  private var sep: String { Locale.current.decimalSeparator ?? "." }

  func testWholeDollars() {
    XCTAssertEqual(centsFromDollars("25"), 2_500)
    XCTAssertEqual(centsFromDollars("0"), 0)
  }

  func testLocaleDecimalSeparator() {
    XCTAssertEqual(centsFromDollars("12\(sep)50"), 1_250)
    XCTAssertEqual(centsFromDollars("0\(sep)10"), 10)
  }

  func testRejectsGarbage() {
    XCTAssertNil(centsFromDollars(""))
    XCTAssertNil(centsFromDollars("   "))
    XCTAssertNil(centsFromDollars("abc"))
  }

  func testRejectsNegativeAndNonFinite() {
    XCTAssertNil(centsFromDollars("-5"))
    XCTAssertNil(centsFromDollars("-0\(sep)01"))
    XCTAssertNil(centsFromDollars("inf"))
    XCTAssertNil(centsFromDollars("nan"))
  }

  func testCapBoundary() {
    XCTAssertEqual(centsFromDollars("99999999\(sep)99"), 9_999_999_999)
    XCTAssertNil(centsFromDollars("100000000\(sep)00"))
    XCTAssertNil(centsFromDollars("1e20"))
  }
}
