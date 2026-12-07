import XCTest

@testable import DollarDen

final class AmountParserTests: XCTestCase {
  private var sep: String { Locale.current.decimalSeparator ?? "." }
  /// Locale grouping separator, or "" when the locale has none (or it
  /// collides with the decimal separator — then grouping is disabled).
  private var grp: String {
    let g = Locale.current.groupingSeparator ?? ""
    return (g.isEmpty || g == sep) ? "" : g
  }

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

  func testRejectsTrailingGarbage() {
    XCTAssertNil(centsFromDollars("12abc"))
    XCTAssertNil(centsFromDollars("12\(sep)50abc"))
    XCTAssertNil(centsFromDollars("abc12"))
    XCTAssertNil(centsFromDollars("$12"))
    XCTAssertNil(centsFromDollars("12\(sep)50!"))
    // More than one decimal separator is never valid.
    XCTAssertNil(centsFromDollars("1\(sep)2\(sep)3"))
  }

  func testRejectsMalformedGrouping() {
    guard !grp.isEmpty else { return }
    // Doubled separator.
    XCTAssertNil(centsFromDollars("1\(grp)\(grp)234"))
    // Misplaced separator (not a group of 3).
    XCTAssertNil(centsFromDollars("12\(grp)34"))
    XCTAssertNil(centsFromDollars("1234\(grp)567"))
    // Leading / trailing separator.
    XCTAssertNil(centsFromDollars("\(grp)234"))
    XCTAssertNil(centsFromDollars("1234\(grp)"))
    // Well-formed grouping still parses.
    XCTAssertEqual(centsFromDollars("1\(grp)234"), 123_400)
    XCTAssertEqual(centsFromDollars("1\(grp)234\(sep)56"), 123_456)
  }

  func testRoundsFractionalCents() {
    XCTAssertEqual(centsFromDollars("1\(sep)999"), 200)
    XCTAssertEqual(centsFromDollars("1\(sep)994"), 199)
    XCTAssertEqual(centsFromDollars("1\(sep)995"), 200)
    XCTAssertEqual(centsFromDollars("0\(sep)005"), 1)
    XCTAssertEqual(centsFromDollars("2\(sep)5"), 250)
  }

  func testLocalePrefillRoundTrip() {
    // dollarsText(cents:) is what the sheets prefill; every value must
    // survive a round-trip through centsFromDollars under any device locale.
    for cents in [0, 1, 5, 50, 1_050, 450_000, 123_456_789] {
      let text = dollarsText(cents: cents)
      XCTAssertEqual(
        centsFromDollars(text), cents, "prefill '\(text)' should round-trip")
    }
  }

  func testRejectsNegativeAndNonFinite() {
    XCTAssertNil(centsFromDollars("-5"))
    XCTAssertNil(centsFromDollars("-0\(sep)01"))
    XCTAssertNil(centsFromDollars("inf"))
    XCTAssertNil(centsFromDollars("nan"))
  }

  func testSignedParsesNegatives() {
    // Unsigned callers still reject signs; the starting-balance field opts in.
    XCTAssertNil(centsFromDollars("-5"))
    XCTAssertEqual(centsFromDollars("-5", signed: true), -500)
    XCTAssertEqual(centsFromDollars("-0\(sep)01", signed: true), -1)
    XCTAssertEqual(centsFromDollars("+12\(sep)50", signed: true), 1_250)
    XCTAssertEqual(centsFromDollars(" -250\(sep)00 ", signed: true), -25_000)
    XCTAssertEqual(centsFromDollars("-0", signed: true), 0)
    XCTAssertEqual(centsFromDollars("25", signed: true), 2_500)
    // Signs compose with grouping but never double up or trail.
    XCTAssertEqual(centsFromDollars("-1\(grp)234", signed: true), -123_400)
    XCTAssertNil(centsFromDollars("--5", signed: true))
    XCTAssertNil(centsFromDollars("- 5 -", signed: true))
    XCTAssertNil(centsFromDollars("5-", signed: true))
    XCTAssertNil(centsFromDollars("-", signed: true))
    XCTAssertNil(centsFromDollars("-abc", signed: true))
  }

  func testCapBoundary() {
    XCTAssertEqual(centsFromDollars("99999999\(sep)99"), 9_999_999_999)
    XCTAssertNil(centsFromDollars("100000000\(sep)00"))
    XCTAssertNil(centsFromDollars("1e20"))
  }
}
