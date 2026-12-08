import CryptoKit
import Foundation
import Security
import XCTest

@testable import DollarDen

/// V2 engine hardening: chunking, version-map (skip + LWW-newer), bad-envelope
/// policy, deferred routing/replay, stable-id reseal, and device-enrollment
/// rotation. Live-Keychain tests skip when the runner has no Keychain access.
final class SyncEngineV2Tests: XCTestCase {
  // MARK: - Harness

  private func keychainAvailable() -> Bool {
    let probeID = "probe-\(UUID().uuidString)"
    do {
      try E2EKeyManager.generateFileKey(fileID: probeID)
      E2EKeyManager.deleteFileKey(fileID: probeID)
      return true
    } catch {
      E2EKeyManager.deleteFileKey(fileID: probeID)
      return false
    }
  }

  private func requiresKeychain() throws {
    guard keychainAvailable() else {
      throw XCTSkip("Keychain unavailable on this runner — skipping live-Keychain test.")
    }
  }

  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func randomBytes(_ count: Int) throws -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw E2EKeyManager.KeyError.generationFailed
    }
    return Data(bytes)
  }

  private func makeHousehold() throws -> (id: String, code: Data, hash: String, kid: String, saved: String?) {
    let saved = UserDefaults.standard.string(forKey: HouseholdIdentity.householdIDKey)
    let householdId = UUID().uuidString
    let code = try randomBytes(32)
    try E2EKeyManager.storeRawKey(code, fileID: HouseholdIdentity.accountName(for: householdId))
    try E2EKeyManager.storeRawKey(code, fileID: householdId)
    UserDefaults.standard.set(householdId, forKey: HouseholdIdentity.householdIDKey)
    let hash = HouseholdIdentity.householdHash(syncCode: code, householdId: householdId)
    let kid = HouseholdIdentity.kid(for: code)
    return (householdId, code, hash, kid, saved)
  }

  private func cleanupHousehold(id: String, hash: String, saved: String?, dir: URL?) {
    E2EKeyManager.deleteFileKey(fileID: id)
    E2EKeyManager.deleteFileKey(fileID: HouseholdIdentity.accountName(for: id))
    UserDefaults.standard.removeObject(forKey: SyncEngine.v2SinceKey(for: hash))
    UserDefaults.standard.removeObject(forKey: SyncEngine.v2SeqKey(for: hash))
    UserDefaults.standard.removeObject(forKey: SyncEngine.v2AppliedKey(for: hash))
    if let saved {
      UserDefaults.standard.set(saved, forKey: HouseholdIdentity.householdIDKey)
    } else {
      UserDefaults.standard.removeObject(forKey: HouseholdIdentity.householdIDKey)
    }
    if let dir { try? FileManager.default.removeItem(at: dir) }
  }

  private func stashDevice() -> (String?, Data?) {
    (UserDefaults.standard.string(forKey: DeviceAuth.deviceIDKey), DeviceAuth.loadPrivateSeed())
  }

  private func restoreDevice(id: String?, seed: Data?) {
    if let id {
      UserDefaults.standard.set(id, forKey: DeviceAuth.deviceIDKey)
    } else {
      UserDefaults.standard.removeObject(forKey: DeviceAuth.deviceIDKey)
    }
    if let seed {
      try? DeviceAuth.storePrivateSeed(seed)
    } else {
      DeviceAuth.deletePrivateSeed()
    }
  }

  private func seedStore(monthKey: String, dir: URL, income: Int = 0) async throws -> (BudgetStore, OutboxStore) {
    struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }
    let month = BudgetMonth(monthKey: monthKey, plannedIncome: income)
    try JSONEncoder().encode(Snap(month: month, transactions: [])).write(
      to: dir.appendingPathComponent("budget-\(monthKey).json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    return (await BudgetStore(monthKey: monthKey, directory: dir, outbox: outbox), outbox)
  }

  private func sealOne(
    change: OutboxChange, scope: String, hash: String, householdId: String, kid: String,
    client: SyncClient
  ) async throws -> SyncClient.E2EEnvelope {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let outbox = OutboxStore(directory: dir)
    outbox.append(change, monthKey: scope)
    let engine = await SyncEngine(client: client, outbox: outbox)
    let envs = try await engine.sealPendingEnvelopes(
      hash: hash, householdId: householdId, kid: kid)
    XCTAssertEqual(envs.count, 1)
    return try XCTUnwrap(envs.first)
  }

  // MARK: - Chunking (500 boundary, small-batch mock)

  func testChunkEnvelopesBoundary() {
    func fake(_ i: Int) -> SyncClient.E2EEnvelope {
      SyncClient.E2EEnvelope(
        kid: "k", householdHash: String(repeating: "a", count: 64), id: "\(i)",
        updatedAt: "2026-12-06T00:00:00.000Z", deviceId: UUID().uuidString,
        nonce: "eA", ciphertext: "eA")
    }
    let big = (0..<501).map(fake)
    let chunks = SyncEngine.chunkEnvelopes(big, size: 500)
    XCTAssertEqual(chunks.count, 2)
    XCTAssertEqual(chunks[0].count, 500)
    XCTAssertEqual(chunks[1].count, 1)
    XCTAssertEqual(SyncEngine.chunkEnvelopes(Array(big.prefix(500)), size: 500).count, 1)
    XCTAssertEqual(SyncEngine.chunkEnvelopes([], size: 500), [])
  }

  func testChunkingSmallBatchesPreservesStableIds() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let outbox = OutboxStore(directory: dir)
    for i in 0..<3 { outbox.append(.income(i), monthKey: "2026-12") }
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)
    await MainActor.run { engine.pushBatchSize = 2 }
    let sealed = try await engine.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertEqual(sealed.count, 3)
    let batchSize = await engine.pushBatchSize
    let chunks = SyncEngine.chunkEnvelopes(sealed, size: batchSize)
    XCTAssertEqual(chunks.count, 2)
    XCTAssertEqual(chunks[0].count, 2)
    XCTAssertEqual(chunks[1].count, 1)
    // Chunking never re-mints: flattened ids equal the sealed ids in order.
    XCTAssertEqual(chunks.flatMap { $0 }.map(\.id), sealed.map(\.id))
  }

  // MARK: - Version-map skip + LWW-newer

  func testVersionMapSkipAndLWWNewerApplies() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store, outbox) = try await seedStore(monthKey: "2026-12", dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    var env1 = try await sealOne(
      change: .income(100), scope: "2026-12", hash: hash, householdId: hid, kid: kid,
      client: client)
    env1.updatedAt = "2026-12-06T00:00:00.000Z"
    let __apply1 = try await engine.applyRemoteEnvelopes([env1], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(__apply1, 1)
    let __inc100 = await store.month.plannedIncome
    XCTAssertEqual(__inc100, 100)
    // Same id + same updatedAt → skip (relay redelivery).
    let __apply2 = try await engine.applyRemoteEnvelopes([env1], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(__apply2, 0)

    // Same id, NEWER updatedAt, different payload → LWW applies.
    var env2 = try await sealOne(
      change: .income(200), scope: "2026-12", hash: hash, householdId: hid, kid: kid,
      client: client)
    env2.id = env1.id
    env2.updatedAt = "2026-12-07T00:00:00.000Z"
    let __apply3 = try await engine.applyRemoteEnvelopes([env2], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(__apply3, 1)
    let __inc200 = await store.month.plannedIncome
    XCTAssertEqual(__inc200, 200)

    // Same id, OLDER updatedAt → skip (stale relay replacement).
    var envOld = try await sealOne(
      change: .income(1), scope: "2026-12", hash: hash, householdId: hid, kid: kid,
      client: client)
    envOld.id = env1.id
    envOld.updatedAt = "2026-12-05T00:00:00.000Z"
    let __apply4 = try await engine.applyRemoteEnvelopes([envOld], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(__apply4, 0)
    let __inc200b = await store.month.plannedIncome
    XCTAssertEqual(__inc200b, 200)
  }

  // MARK: - Bad-envelope skip policy

  func testBadEnvelopeSkipPolicyCountsAndContinues() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store, outbox) = try await seedStore(monthKey: "2026-12", dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    var good = try await sealOne(
      change: .income(50), scope: "2026-12", hash: hash, householdId: hid, kid: kid,
      client: client)
    good.updatedAt = "2026-12-06T00:00:00.000Z"
    var badNonce = good
    badNonce.id = UUID().uuidString
    badNonce.nonce = "!!!not-base64!!!"
    badNonce.updatedAt = "2026-12-06T00:00:01.000Z"
    var badCt = good
    badCt.id = UUID().uuidString
    badCt.ciphertext = Data("tampered".utf8).base64EncodedString()
    badCt.updatedAt = "2026-12-06T00:00:02.000Z"

    let applied = try await engine.applyRemoteEnvelopes(
      [badNonce, good, badCt], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(applied, 1, "one bad envelope never blocks the rest")
    let __inc50 = await store.month.plannedIncome
    XCTAssertEqual(__inc50, 50)
    let __skipped = await engine.lastSkippedCount
    XCTAssertEqual(__skipped, 2)
    let __warn = await engine.lastSyncWarning
    XCTAssertNotNil(__warn)

    // The good id is recorded: redelivery skips without decrypting.
    let again = try await engine.applyRemoteEnvelopes(
      [good], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(again, 0)
  }

  // MARK: - Future-schema payloads preserve without applying (P1-2)

  func testFutureSchemaPayloadPreservedWithoutApply() async throws {
    // An envelope that decrypts cleanly but carries a shape this client
    // cannot decode (a future writer's new `OutboxChange` case) is a
    // future schema, NOT corruption: preserve-without-apply (version
    // recorded, counted once, no warning) instead of skip-and-warn every
    // pull. Matches the unknown-entity policy.
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store, outbox) = try await seedStore(monthKey: "2026-12", dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    let futureJSON = """
      {"monthKey":"2026-12","entity":"outbox","change":{"futureWidget":{"id":"\(UUID().uuidString)"}}}
      """.data(using: .utf8)!
    let key = try await engine.v2FileKey(householdId: hid)
    let (nonceB64, ctB64) = try SyncEngine.sealOnePlaintext(futureJSON, key: key)
    let future = SyncClient.E2EEnvelope(
      kid: kid, householdHash: hash, id: UUID().uuidString,
      updatedAt: "2026-12-06T00:00:00.000Z", deviceId: UUID().uuidString,
      nonce: nonceB64, ciphertext: ctB64)

    let applied = try await engine.applyRemoteEnvelopes(
      [future], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(applied, 1, "future-schema counts once without applying")
    let __skipped = await engine.lastSkippedCount
    XCTAssertEqual(__skipped, 0, "future-schema is not corruption: no skip")
    let __warn = await engine.lastSyncWarning
    XCTAssertNil(__warn, "future-schema warns never, not every pull")
    let versions = await engine.v2LoadAppliedVersions(hash: hash)
    XCTAssertNotNil(versions[future.id], "version recorded so the relay resends never")

    // Re-pull: the recorded version skips without decrypting — still no
    // warning, still no apply.
    let again = try await engine.applyRemoteEnvelopes(
      [future], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(again, 0)
    let __skipped2 = await engine.lastSkippedCount
    XCTAssertEqual(__skipped2, 0)
    let __warn2 = await engine.lastSyncWarning
    XCTAssertNil(__warn2)
  }

  // MARK: - Deferred round-trip

  func testDeferredRoundTrip() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store12, outbox) = try await seedStore(monthKey: "2026-12", dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    var cur = try await sealOne(
      change: .income(111), scope: "2026-12", hash: hash, householdId: hid, kid: kid,
      client: client)
    cur.updatedAt = "2026-12-06T00:00:00.000Z"
    var other = try await sealOne(
      change: .income(222), scope: "2026-11", hash: hash, householdId: hid, kid: kid,
      client: client)
    other.updatedAt = "2026-12-06T00:00:01.000Z"

    let applied = try await engine.applyRemoteEnvelopes(
      [cur, other], hash: hash, householdId: hid, store: store12)
    XCTAssertEqual(applied, 1, "deferred off-month payloads stage their version but never count toward the routing store (P2-1)")
    let __inc111 = await store12.month.plannedIncome
    XCTAssertEqual(__inc111, 111)
    // Cross-month payload did not touch the current store — it persisted.
    let deferredURL = SyncEngine.deferredFileURL(monthKey: "2026-11", directory: dir)
    XCTAssertTrue(FileManager.default.fileExists(atPath: deferredURL.path))

    // Opening the other month replays + clears.
    let store11 = await BudgetStore(monthKey: "2026-11", directory: dir, outbox: outbox)
    let replayed = try await engine.replayDeferred(monthKey: "2026-11", store: store11)
    XCTAssertEqual(replayed, 1)
    let __inc222 = await store11.month.plannedIncome
    XCTAssertEqual(__inc222, 222)
    XCTAssertFalse(FileManager.default.fileExists(atPath: deferredURL.path))
    // Replay is one-shot: a second call finds nothing.
    let __replay2 = try await engine.replayDeferred(monthKey: "2026-11", store: store11)
    XCTAssertEqual(__replay2, 0)
  }

  // MARK: - Stable-id reseal

  func testStableIdResealEquality() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let outbox = OutboxStore(directory: dir)
    outbox.append(.income(1), monthKey: "2026-12")
    outbox.append(.income(2), monthKey: "2026-12")
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    let first = try await engine.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    let second = try await engine.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertEqual(first.map(\.id), second.map(\.id), "reseal must reuse stable ids (no server dupes)")

    // Legacy rows without ids get minted ids at load, then stay stable.
    let legacyDir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: legacyDir) }
    let legacyJSON = """
      [{"monthKey":"2026-12","change":{"income":{"_0":9}}}]
      """.data(using: .utf8)!
    try legacyJSON.write(to: legacyDir.appendingPathComponent("outbox.json"), options: .atomic)
    let legacy = OutboxStore(directory: legacyDir)
    XCTAssertEqual(legacy.pending, [.income(9)])
    // v1 migration: entity derived, scope kept, stable id minted at load.
    XCTAssertEqual(legacy.entries.map(\.entity), [SyncEntity.budget])
    XCTAssertEqual(legacy.monthKeys, ["2026-12"])
    // Minted ids persist across restart (no reseal dupes after relaunch).
    let minted = legacy.envelopeIds
    let reloaded = OutboxStore(directory: legacyDir)
    XCTAssertNil(reloaded.lastLoadError)
    XCTAssertEqual(reloaded.envelopeIds, minted)
    let diskData = try Data(contentsOf: legacyDir.appendingPathComponent("outbox.json"))
    XCTAssertNoThrow(try JSONDecoder().decode([OutboxEntry].self, from: diskData))
    let legacyEngine = await SyncEngine(client: client, outbox: legacy)
    let a = try await legacyEngine.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    let b = try await legacyEngine.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertEqual(a.map(\.id), b.map(\.id))
  }

  // MARK: - Rowid cursor preservation (empty page after non-zero cursor)

  func testEmptyPagePreservesRowidCursor() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store, outbox) = try await seedStore(monthKey: "2026-12", dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)
    // Durable cursor from a previous pull.
    await MainActor.run { engine.v2StoreSeq(42, hash: hash) }
    // Stub an empty page that reports lastSeq 0 (no progress).
    await MainActor.run {
      engine.e2ePushStub = { _, _ in [] }
      engine.e2eListStub = { _, _, _, _ in
        SyncClient.E2EListResult(envelopes: [], lastSeq: 0, hasMore: false)
      }
    }
    let applied = try await engine.syncNowV2(
      hash: hash, householdId: hid, kid: kid, store: store)
    XCTAssertEqual(applied, 0)
    let seq = await MainActor.run { engine.v2LoadSeq(hash: hash) }
    XCTAssertEqual(seq, 42, "empty lastSeq-0 page must not overwrite the durable cursor")
  }

  // MARK: - Deferred write ordering (no dupes when the batch fails)

  func testFailingBatchWriteLeavesNoDeferredDupes() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    // Block snapshot writes by parking a directory where the budget file
    // goes, so `applyRemoteBatch` throws.
    let budgetURL = dir.appendingPathComponent("budget-2026-12.json")
    try FileManager.default.createDirectory(at: budgetURL, withIntermediateDirectories: true)
    let outbox = OutboxStore(directory: dir)
    let store = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    let engine = await SyncEngine(client: client, outbox: outbox)

    var cur = try await sealOne(
      change: .income(111), scope: "2026-12", hash: hash, householdId: hid, kid: kid,
      client: client)
    cur.updatedAt = "2026-12-06T00:00:00.000Z"
    var other = try await sealOne(
      change: .income(222), scope: "2026-11", hash: hash, householdId: hid, kid: kid,
      client: client)
    other.updatedAt = "2026-12-06T00:00:01.000Z"

    do {
      _ = try await engine.applyRemoteEnvelopes(
        [cur, other], hash: hash, householdId: hid, store: store)
      XCTFail("expected applyRemoteBatch to throw while the snapshot file is blocked")
    } catch {
      // Expected: batch write failed, deferred files untouched.
    }
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: SyncEngine.deferredFileURL(monthKey: "2026-11", directory: dir).path),
      "deferred files must persist only after the batch succeeds")

    // Unblock snapshot writes, then retry: the current-month row applies (1),
    // the off-month payload stages (0 toward this store) — no dupes.
    try FileManager.default.removeItem(at: budgetURL)
    let applied = try await engine.applyRemoteEnvelopes(
      [cur, other], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(applied, 1)
    let queued = try await MainActor.run {
      try engine.loadDeferredPayloads(monthKey: "2026-11", directory: dir)
    }
    XCTAssertEqual(queued.count, 1)
    XCTAssertEqual(queued.first?.change, .income(222))
    // Redelivery is a no-op: the version map was recorded on success.
    let again = try await engine.applyRemoteEnvelopes(
      [cur, other], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(again, 0)
    let queuedAgain = try await MainActor.run {
      try engine.loadDeferredPayloads(monthKey: "2026-11", directory: dir)
    }
    XCTAssertEqual(queuedAgain.count, 1, "retry must not duplicate deferred payloads")
  }

  // MARK: - Deferred queue never drops (review finding #4)

  func testDeferredQueueNeverDrops() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store12, outbox) = try await seedStore(monthKey: "2026-12", dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    // 1005 out-of-month changes: over twice the old 500 cap, which used to
    // evict the oldest payloads while still marking their ids applied
    // (silent loss the server would never resend). The sender uses its own
    // directory so the receiver's outbox stays untouched.
    let senderDir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: senderDir) }
    let senderOutbox = OutboxStore(directory: senderDir)
    for i in 0..<1005 { senderOutbox.append(.income(i), monthKey: "2026-11") }
    let sender = await SyncEngine(
      client: client, outbox: senderOutbox, accountID: "sender-\(UUID().uuidString)")
    let envs = try await sender.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertEqual(envs.count, 1005)

    let applied = try await engine.applyRemoteEnvelopes(
      envs, hash: hash, householdId: hid, store: store12)
    XCTAssertEqual(applied, 0, "all 1005 are off-month: staged (versioned) with zero activity toward the routing store (P2-1)")
    XCTAssertTrue(outbox.pending.isEmpty, "remote apply must not enqueue")
    let queued = try XCTUnwrap(
      SyncEngine.readDeferredFile(monthKey: "2026-11", directory: dir),
      "deferred queue must never evict")
    XCTAssertEqual(queued.count, 1005, "deferred queue must never evict")

    // All of them replay into the other month (one-shot, file cleared).
    let store11 = await BudgetStore(monthKey: "2026-11", directory: dir, outbox: outbox)
    let replayed = try await engine.replayDeferred(monthKey: "2026-11", store: store11)
    XCTAssertEqual(replayed, 1005)
    let __inc = await store11.month.plannedIncome
    XCTAssertEqual(__inc, 1004, "last income wins")
    XCTAssertFalse(FileManager.default.fileExists(
      atPath: SyncEngine.deferredFileURL(monthKey: "2026-11", directory: dir).path))
  }

  func testCorruptDeferredFileMovesAsideAndThrows() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store12, outbox) = try await seedStore(monthKey: "2026-12", dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    // Poison the deferred file for the other month.
    let deferredURL = SyncEngine.deferredFileURL(monthKey: "2026-11", directory: dir)
    try Data("not-json".utf8).write(to: deferredURL, options: .atomic)

    var other = try await sealOne(
      change: .income(222), scope: "2026-11", hash: hash, householdId: hid, kid: kid,
      client: client)
    other.updatedAt = "2026-12-06T00:00:00.000Z"

    // The corrupt file must never be overwritten: the sync fails instead,
    // with the bytes preserved for forensics and nothing marked applied.
    do {
      _ = try await engine.applyRemoteEnvelopes(
        [other], hash: hash, householdId: hid, store: store12)
      XCTFail("expected DeferredError.corruptFile")
    } catch let error as SyncEngine.DeferredError {
      guard case .corruptFile = error else {
        return XCTFail("expected corruptFile, got \(error)")
      }
    }
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: deferredURL.path),
      "corrupt file must be moved aside, not left in place")
    let versions = await MainActor.run { engine.v2LoadAppliedVersions(hash: hash) }
    XCTAssertNil(versions[other.id], "nothing must be marked applied on failure")

    // Self-heal: the moved-aside bytes stay for forensics, and a retry
    // redownloads from the server because cursors never advanced. The retry
    // stages the off-month payload (0 toward this store); the replay owns it.
    let retried = try await engine.applyRemoteEnvelopes(
      [other], hash: hash, householdId: hid, store: store12)
    XCTAssertEqual(retried, 0)
    let queued = try XCTUnwrap(
      SyncEngine.readDeferredFile(monthKey: "2026-11", directory: dir))
    XCTAssertEqual(queued.count, 1)
  }

  func testInvalidMonthKeySkipsWithoutEnqueueing() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store12, outbox) = try await seedStore(monthKey: "2026-12", dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    // Sealed plaintext scope is attacker-controlled on a compromised
    // device, so craft a hostile scope via a second sender.
    let evilOutbox = OutboxStore(directory: dir)
    evilOutbox.append(.income(1), monthKey: "../evil")
    let evilSender = await SyncEngine(
      client: client, outbox: evilOutbox, accountID: "evil-\(UUID().uuidString)")
    let evilEnvs = try await evilSender.sealPendingEnvelopes(
      hash: hash, householdId: hid, kid: kid)
    XCTAssertEqual(evilEnvs.count, 1)

    let applied = try await engine.applyRemoteEnvelopes(
      evilEnvs, hash: hash, householdId: hid, store: store12)
    XCTAssertEqual(applied, 0, "invalid month scope applies nothing")
    let __evilSkipped = await engine.lastSkippedCount
    XCTAssertEqual(__evilSkipped, 1)
    XCTAssertFalse(FileManager.default.fileExists(
      atPath: SyncEngine.deferredFileURL(monthKey: "../evil", directory: dir).path),
      "invalid scope must never name a deferred file")
  }

  // MARK: - Skipped count survives a clean page (review finding #5)

  func testSkippedCountSurvivesCleanPage() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: dir) }

    let (store, outbox) = try await seedStore(monthKey: "2026-12", dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    var good1 = try await sealOne(
      change: .income(50), scope: "2026-12", hash: hash, householdId: hid, kid: kid,
      client: client)
    good1.updatedAt = "2026-12-06T00:00:00.000Z"
    var bad = good1
    bad.id = UUID().uuidString
    bad.nonce = "!!!not-base64!!!"
    bad.updatedAt = "2026-12-06T00:00:01.000Z"
    var good2 = try await sealOne(
      change: .income(51), scope: "2026-12", hash: hash, householdId: hid, kid: kid,
      client: client)
    good2.updatedAt = "2026-12-06T00:00:02.000Z"

    var calls = 0
    var seen: [(since: String?, afterSeq: Int64?, limit: Int?)] = []
    let stub: (String, String?, Int64?, Int?) async throws -> SyncClient.E2EListResult = {
      hashArg, sinceArg, afterSeqArg, limitArg in
      calls += 1
      seen.append((sinceArg, afterSeqArg, limitArg))
      _ = hashArg
      if calls == 1 {
        return SyncClient.E2EListResult(envelopes: [bad, good1], lastSeq: 5, hasMore: true)
      }
      return SyncClient.E2EListResult(envelopes: [good2], lastSeq: 9, hasMore: false)
    }
    await MainActor.run { engine.e2eListStub = stub }
    let applied = try await engine.syncNowV2(
      hash: hash, householdId: hid, kid: kid, store: store)
    XCTAssertEqual(applied, 2)
    // The clean second page must not clear the first page's skip.
    XCTAssertEqual(calls, 2, "both pages are fetched")
    XCTAssertEqual(seen.count, 2)
    XCTAssertNil(seen[0].afterSeq, "first page seeds from the ISO cursor")
    XCTAssertEqual(seen[0].limit, 500)
    XCTAssertEqual(seen[1].afterSeq, 5, "second page resumes from lastSeq")
    let __skipped = await engine.lastSkippedCount
    XCTAssertEqual(__skipped, 1)
    let __warn = await engine.lastSyncWarning
    XCTAssertNotNil(__warn)
  }
}

// MARK: - Device enrollment rotation (mock URLSession, live Keychain for creds)

private final class MockURLProtocol: URLProtocol {
  static var handler: ((URLRequest) -> (Int, Data))?
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let (status, data) = Self.handler?(request) ?? (500, Data())
    let resp = HTTPURLResponse(
      url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

final class DeviceAuthRotationTests: XCTestCase {
  private let testHash = String(repeating: "a", count: 64)

  /// URLSession moves `httpBody` into `httpBodyStream` when the task runs,
  /// so the mock protocol must read both.
  private func requestBody(of request: URLRequest) -> Data? {
    if let direct = request.httpBody { return direct }
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
      let n = stream.read(&buffer, maxLength: buffer.count)
      if n <= 0 { break }
      data.append(buffer, count: n)
    }
    return data
  }
  private func keychainAvailable() -> Bool {
    let probeID = "probe-\(UUID().uuidString)"
    do {
      try E2EKeyManager.generateFileKey(fileID: probeID)
      E2EKeyManager.deleteFileKey(fileID: probeID)
      return true
    } catch {
      E2EKeyManager.deleteFileKey(fileID: probeID)
      return false
    }
  }

  private func stashDevice() -> (String?, Data?) {
    (UserDefaults.standard.string(forKey: DeviceAuth.deviceIDKey), DeviceAuth.loadPrivateSeed())
  }

  private func restoreDevice(id: String?, seed: Data?) {
    if let id {
      UserDefaults.standard.set(id, forKey: DeviceAuth.deviceIDKey)
    } else {
      UserDefaults.standard.removeObject(forKey: DeviceAuth.deviceIDKey)
    }
    if let seed {
      try? DeviceAuth.storePrivateSeed(seed)
    } else {
      DeviceAuth.deletePrivateSeed()
    }
  }

  private func mockSession(handler: @escaping (URLRequest) -> (Int, Data)) -> URLSession {
    MockURLProtocol.handler = handler
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockURLProtocol.self]
    return URLSession(configuration: config)
  }

  func testEnroll201Returns() throws {
    guard keychainAvailable() else {
      throw XCTSkip("Keychain unavailable on this runner.")
    }
    let (sid, seed) = stashDevice()
    defer { restoreDevice(id: sid, seed: seed) }
    DeviceAuth.deletePrivateSeed()
    UserDefaults.standard.removeObject(forKey: DeviceAuth.deviceIDKey)
    let before = try DeviceAuth.ensureCredentials().deviceId

    // Capture the request body: the binding hash must ride along, and no
    // invite key is sent when none was given.
    var seenBody: Data?
    let session = mockSession {
      seenBody = self.requestBody(of: $0)
      return (201, Data("{}".utf8))
    }
    XCTAssertNoThrow(
      try _ = {
        let exp = expectation(description: "enroll")
        var caught: Error?
        Task {
          do { try await DeviceAuth.enrollIfNeeded(baseURL: URL(string: "http://localhost:5006")!, householdHash: testHash, session: session) }
          catch { caught = error }
          exp.fulfill()
        }
        wait(for: [exp], timeout: 5)
        if let caught { throw caught }
      }())
    XCTAssertEqual(DeviceAuth.currentDeviceId, before, "201 must not rotate")
    let payload = try XCTUnwrap(seenBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
    XCTAssertEqual(payload["householdHash"] as? String, testHash)
    XCTAssertNil(payload["inviteCode"])
  }

  func testEnroll200Returns() throws {
    guard keychainAvailable() else {
      throw XCTSkip("Keychain unavailable on this runner.")
    }
    let (sid, seed) = stashDevice()
    defer { restoreDevice(id: sid, seed: seed) }
    DeviceAuth.deletePrivateSeed()
    UserDefaults.standard.removeObject(forKey: DeviceAuth.deviceIDKey)
    let before = try DeviceAuth.ensureCredentials().deviceId

    let session = mockSession { _ in (200, Data("{}".utf8)) }
    let exp = expectation(description: "enroll200")
    var caught: Error?
    Task {
      do { try await DeviceAuth.enrollIfNeeded(baseURL: URL(string: "http://localhost:5006")!, householdHash: testHash, session: session) }
      catch { caught = error }
      exp.fulfill()
    }
    wait(for: [exp], timeout: 5)
    XCTAssertNil(caught)
    XCTAssertEqual(DeviceAuth.currentDeviceId, before)
  }

  func testEnroll409RotateThen201() throws {
    guard keychainAvailable() else {
      throw XCTSkip("Keychain unavailable on this runner.")
    }
    let (sid, seed) = stashDevice()
    defer { restoreDevice(id: sid, seed: seed) }
    DeviceAuth.deletePrivateSeed()
    UserDefaults.standard.removeObject(forKey: DeviceAuth.deviceIDKey)
    let before = try DeviceAuth.ensureCredentials().deviceId

    var calls = 0
    let session = mockSession { _ in
      calls += 1
      return calls == 1 ? (409, Data()) : (201, Data("{}".utf8))
    }
    let exp = expectation(description: "rotate")
    var caught: Error?
    Task {
      do { try await DeviceAuth.enrollIfNeeded(baseURL: URL(string: "http://localhost:5006")!, householdHash: testHash, session: session) }
      catch { caught = error }
      exp.fulfill()
    }
    wait(for: [exp], timeout: 5)
    XCTAssertNil(caught)
    XCTAssertEqual(calls, 2)
    XCTAssertNotEqual(DeviceAuth.currentDeviceId, before, "409 must rotate before retry")
  }

  func testEnrollRetryRejectThrows() throws {
    guard keychainAvailable() else {
      throw XCTSkip("Keychain unavailable on this runner.")
    }
    let (sid, seed) = stashDevice()
    defer { restoreDevice(id: sid, seed: seed) }
    DeviceAuth.deletePrivateSeed()
    UserDefaults.standard.removeObject(forKey: DeviceAuth.deviceIDKey)
    _ = try DeviceAuth.ensureCredentials()

    for retry in [409, 410] {
      var calls = 0
      let session = mockSession { _ in
        calls += 1
        return calls == 1 ? (409, Data()) : (retry, Data())
      }
      let exp = expectation(description: "reject-\(retry)")
      var caught: Error?
      Task {
        do { try await DeviceAuth.enrollIfNeeded(baseURL: URL(string: "http://localhost:5006")!, householdHash: testHash, session: session) }
        catch { caught = error }
        exp.fulfill()
      }
      wait(for: [exp], timeout: 5)
      guard let auth = caught as? DeviceAuth.AuthError else {
        return XCTFail("retry \(retry) must throw .http(\(retry)), got \(String(describing: caught))")
      }
      XCTAssertEqual(auth, .http(retry), "retry 409/410 must throw, never silently succeed")
    }
  }

  func testEnroll403ThrowsWithoutRotate() throws {
    guard keychainAvailable() else {
      throw XCTSkip("Keychain unavailable on this runner.")
    }
    let (sid, seed) = stashDevice()
    defer { restoreDevice(id: sid, seed: seed) }
    DeviceAuth.deletePrivateSeed()
    UserDefaults.standard.removeObject(forKey: DeviceAuth.deviceIDKey)
    let before = try DeviceAuth.ensureCredentials().deviceId

    // Occupied household without an invite: 403 must surface immediately —
    // rotating the deviceId cannot fix a missing invite.
    var calls = 0
    let session = mockSession { _ in
      calls += 1
      return (403, Data())
    }
    let exp = expectation(description: "enroll403")
    var caught: Error?
    Task {
      do {
        try await DeviceAuth.enrollIfNeeded(
          baseURL: URL(string: "http://localhost:5006")!, householdHash: testHash, session: session)
      } catch { caught = error }
      exp.fulfill()
    }
    wait(for: [exp], timeout: 5)
    XCTAssertEqual(calls, 1, "403 must not trigger a rotate-and-retry")
    guard let auth = caught as? DeviceAuth.AuthError else {
      return XCTFail("403 must throw .http(403), got \(String(describing: caught))")
    }
    XCTAssertEqual(auth, .http(403))
    XCTAssertEqual(DeviceAuth.currentDeviceId, before)
  }

  func testMintInviteCodeRoundTrip() throws {
    guard keychainAvailable() else {
      throw XCTSkip("Keychain unavailable on this runner.")
    }
    let (sid, seed) = stashDevice()
    defer { restoreDevice(id: sid, seed: seed) }
    DeviceAuth.deletePrivateSeed()
    UserDefaults.standard.removeObject(forKey: DeviceAuth.deviceIDKey)
    _ = try DeviceAuth.ensureCredentials()

    let code = String(repeating: "0", count: 32)
    var seenPath = ""
    let session = mockSession {
      seenPath = $0.url?.path ?? ""
      let json = #"{"status":"ok","data":{"code":"\#(code)","expiresAt":"2026-01-02T00:00:00.000Z"}}"#
      return (201, Data(json.utf8))
    }
    let exp = expectation(description: "mint")
    var invite: DeviceAuth.ServerInvite?
    var caught: Error?
    Task {
      do {
        invite = try await DeviceAuth.mintInviteCode(
          baseURL: URL(string: "http://localhost:5006")!, householdHash: testHash, session: session)
      } catch { caught = error }
      exp.fulfill()
    }
    wait(for: [exp], timeout: 5)
    XCTAssertNil(caught)
    XCTAssertEqual(invite?.code, code)
    XCTAssertTrue(seenPath.hasSuffix("/v2/sync/\(testHash)/invites"), "mint hits the bucket invites route, got \(seenPath)")

    let denied = mockSession { _ in (403, Data()) }
    let exp2 = expectation(description: "mint403")
    var caught2: Error?
    Task {
      do {
        _ = try await DeviceAuth.mintInviteCode(
          baseURL: URL(string: "http://localhost:5006")!, householdHash: testHash, session: denied)
      } catch { caught2 = error }
      exp2.fulfill()
    }
    wait(for: [exp2], timeout: 5)
    XCTAssertEqual(caught2 as? DeviceAuth.AuthError, .http(403))
  }
}
