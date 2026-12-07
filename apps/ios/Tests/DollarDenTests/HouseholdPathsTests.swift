import CryptoKit
import Foundation
import XCTest

@testable import DollarDen

/// `HouseholdPaths` leaf contract: sanitized-stem prefix + hash8, raw ID
/// never used as a path, collisions disambiguated, `.`/`..` safe.
final class HouseholdPathsTests: XCTestCase {
  func testNilAndEmptyMapToSignedOut() {
    XCTAssertEqual(HouseholdPaths.directory(for: nil).lastPathComponent, "__signedOut")
    XCTAssertEqual(HouseholdPaths.directory(for: "").lastPathComponent, "__signedOut")
  }

  func testSlashVsUnderscoreDistinctLeaves() {
    let a = HouseholdPaths.directory(for: "a/b").lastPathComponent
    let b = HouseholdPaths.directory(for: "a_b").lastPathComponent
    XCTAssertNotEqual(a, b, "sanitized stems collide — the hash must disambiguate")
    XCTAssertTrue(a.hasPrefix("a_b-"), "got \(a)")
    XCTAssertTrue(b.hasPrefix("a_b-"), "got \(b)")
  }

  func testDotDotSafe() {
    for tricky in [".", "..", "../..", "/etc/passwd"] {
      let leaf = HouseholdPaths.directory(for: tricky).lastPathComponent
      XCTAssertFalse(leaf == ".", "raw dot must never be a leaf: \(tricky)")
      XCTAssertFalse(leaf == "..", "raw dot-dot must never be a leaf: \(tricky)")
      XCTAssertFalse(leaf.contains("/"), "leaf must be a single component: \(leaf)")
    }
  }

  func testStableLeafForKnownUUID() {
    let id = "123e4567-e89b-12d3-a456-426614174000"
    let first = HouseholdPaths.directory(for: id).lastPathComponent
    let second = HouseholdPaths.directory(for: id).lastPathComponent
    XCTAssertEqual(first, second)
    // Stem is the sanitized ID prefix (UUID chars are all allowed) + hash8.
    let digest = SHA256.hash(data: Data(id.utf8))
    let hash8 = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    XCTAssertTrue(first.hasSuffix("-\(hash8)"), "got \(first), want suffix -\(hash8)")
    XCTAssertFalse(first.contains(id), "raw ID must never appear as a path")
  }
}
