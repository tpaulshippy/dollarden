import XCTest

@testable import DollarDen

/// Decode-path tests for `SyncClient` + cursor-resume for `SyncEngine`.
/// No network: every test exercises pure decode/persistence paths directly.
final class SyncClientDecodeTests: XCTestCase {
  private func responseJSON(merkle: String = "abc", messages: [String], since: Int64 = 42)
    -> Data
  {
    let messagesJSON = messages.map { "\"\($0)\"" }.joined(separator: ",")
    return Data(
      "{\"merkle\":\"\(merkle)\",\"messages\":[\(messagesJSON)],\"since\":\(since)}".utf8)
  }

  func testValidBase64MessagesDecode() throws {
    let payload = Data("hello".utf8).base64EncodedString()
    let response = try SyncClient.decodeResponse(
      from: responseJSON(messages: [payload]))
    XCTAssertEqual(response.merkle, "abc")
    XCTAssertEqual(response.messages, [Data("hello".utf8)])
    XCTAssertEqual(response.since, 42)
  }

  func testMalformedBase64ThrowsMalformedMessage() {
    XCTAssertThrowsError(
      try SyncClient.decodeResponse(from: responseJSON(messages: ["!!!not-base64!!!"]))
    ) { error in
      guard case SyncClient.SyncError.malformedMessage(let entry) = error else {
        return XCTFail("expected .malformedMessage, got \(error)")
      }
      XCTAssertEqual(entry, "!!!not-base64!!!")
    }
  }

  func testMalformedBase64PropagatesUnwrapped() {
    // A bad blob is a protocol violation, not a shape change: it must arrive
    // as `.malformedMessage`, never wrapped in `.decode` — or anything else.
    XCTAssertThrowsError(
      try SyncClient.decodeResponse(from: responseJSON(messages: ["***"]))
    ) { error in
      guard case SyncClient.SyncError.malformedMessage = error else {
        return XCTFail("expected .malformedMessage, got \(error)")
      }
    }
  }

  func testShapeMismatchSurfacesDecodeError() {
    // Missing `since` is a JSON shape change → `.decode` with the underlying
    // `DecodingError` kept for diagnostics.
    XCTAssertThrowsError(
      try SyncClient.decodeResponse(from: Data("{\"merkle\":\"abc\",\"messages\":[]}".utf8))
    ) { error in
      guard case SyncClient.SyncError.decode(let underlying) = error else {
        return XCTFail("expected .decode, got \(error)")
      }
      XCTAssertTrue(underlying is DecodingError, "expected DecodingError, got \(underlying)")
    }
  }

  func testClockDriftDetection() {
    // HTTP 400 with a `clock-drift` body → drift.
    XCTAssertTrue(
      SyncClient.isClockDrift(
        statusCode: 400, headers: [:], body: Data("clock-drift detected".utf8)))
    // 401 with the shim's header → drift (header name case-insensitive).
    XCTAssertTrue(
      SyncClient.isClockDrift(
        statusCode: 401, headers: ["X-Actual-Reason": "clock-drift"], body: Data()))
    // Same-shape non-drift responses → not drift.
    XCTAssertFalse(
      SyncClient.isClockDrift(statusCode: 400, headers: [:], body: Data("bad request".utf8)))
    XCTAssertFalse(
      SyncClient.isClockDrift(
        statusCode: 401, headers: ["X-Actual-Reason": "expired"], body: Data()))
    XCTAssertFalse(
      SyncClient.isClockDrift(statusCode: 500, headers: [:], body: Data("boom".utf8)))
  }

  func testEngineResumesPersistedCursor() async throws {
    let account = "test-\(UUID().uuidString)"
    let sinceKey = SyncEngine.sinceKey(for: account)
    let merkleKey = SyncEngine.merkleKey(for: account)
    UserDefaults.standard.set(Int64(123), forKey: sinceKey)
    UserDefaults.standard.set("head-1", forKey: merkleKey)
    defer {
      UserDefaults.standard.removeObject(forKey: sinceKey)
      UserDefaults.standard.removeObject(forKey: merkleKey)
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let outbox = OutboxStore(directory: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    // A fresh engine for the same account resumes instead of starting at 0.
    let engine = await SyncEngine(client: client, outbox: outbox, accountID: account)
    let since = await engine.since
    XCTAssertEqual(since, 123)
    let head = await engine.merkleHead
    XCTAssertEqual(head, "head-1")
    let syncing = await engine.isSyncing
    XCTAssertFalse(syncing)
  }

  func testEngineCursorKeysAreAccountScoped() {
    XCTAssertNotEqual(
      SyncEngine.sinceKey(for: "alice"), SyncEngine.sinceKey(for: "bob"))
    XCTAssertNotEqual(
      SyncEngine.merkleKey(for: "alice"), SyncEngine.merkleKey(for: nil))
  }
}
