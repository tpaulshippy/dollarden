import CryptoKit
import Foundation
import Security
import XCTest

@testable import DollarDen

/// Plan 07 phases 1–2: generic outbox entries, v1 migration, applier
/// registry, unknown-entity preservation, envelope tombstones, and
/// convergence of the ported transaction path (zero behavior change).
final class EntitySyncTests: XCTestCase {
  // MARK: - Harness

  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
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

  private func requiresKeychain() throws {
    guard keychainAvailable() else {
      throw XCTSkip("Keychain unavailable on this runner — skipping live-Keychain test.")
    }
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

  private struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }

  private func seedStore(dir: URL) async throws -> (BudgetStore, OutboxStore) {
    try JSONEncoder().encode(Snap(month: BudgetMonth(monthKey: "2026-12"), transactions: [])).write(
      to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    return (await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox), outbox)
  }

  /// Seal an arbitrary payload with the household file key (bypasses the
  /// outbox — for unknown-entity / foreign-tombstone envelopes no writer
  /// produces through the normal path).
  private func sealPayload(
    engine: SyncEngine, payload: SyncEngine.V2Payload, id: UUID,
    updatedAt: String, envelopeEntity: String = SyncEntity.legacyOutbox,
    deleted: Bool = false, hash: String, householdId: String, kid: String
  ) async throws -> SyncClient.E2EEnvelope {
    let key = try await engine.v2FileKey(householdId: householdId)
    let plaintext = try JSONEncoder().encode(payload)
    let (nonceB64, ctB64) = try SyncEngine.sealOnePlaintext(plaintext, key: key)
    return SyncClient.E2EEnvelope(
      kid: kid, householdHash: hash, id: id.uuidString,
      entity: envelopeEntity, updatedAt: updatedAt,
      deviceId: UUID().uuidString, deleted: deleted,
      nonce: nonceB64, ciphertext: ctB64)
  }

  private func iso(_ interval: TimeInterval) -> String {
    SyncEngine.v2ISO.string(from: Date(timeIntervalSince1970: interval))
  }

  // MARK: - Generic entries: FIFO, entities, stable-id retry

  func testEntriesDeriveEntitiesAndResealStable() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let outbox = OutboxStore(directory: dir)
    let tx = BudgetTransaction(payee: "T", amountCents: 10)
    outbox.append(.income(100), monthKey: "2026-12")
    outbox.append(.transaction(tx), monthKey: "2026-12")
    outbox.append(.deleteTransaction(id: UUID(), at: Date()), monthKey: "2026-12")
    XCTAssertEqual(
      outbox.entries.map(\.entity),
      [SyncEntity.budget, SyncEntity.transaction, SyncEntity.transaction])
    XCTAssertEqual(outbox.monthKeys, ["2026-12", "2026-12", "2026-12"])

    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)
    let first = try await engine.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    let second = try await engine.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertEqual(first.map(\.id), second.map(\.id), "retry reuses stable ids")
    // Blindness: every plaintext envelope entity is uniform.
    XCTAssertTrue(first.allSatisfy { $0.entity == SyncEntity.legacyOutbox })
    // Dispatch entities ride inside the sealed payloads.
    let opened = try await engine.openEnvelope(first[0], householdId: hid)
    XCTAssertEqual(opened.entity, SyncEntity.budget)
    let openedTx = try await engine.openEnvelope(first[1], householdId: hid)
    XCTAssertEqual(openedTx.resolvedEntity, SyncEntity.transaction)

    // Persist + reload: entries, ids, and entities survive.
    let reloaded = OutboxStore(directory: dir)
    XCTAssertEqual(reloaded.entries, outbox.entries)
  }

  // MARK: - v1 migration

  func testV1FileMigratesToGenericEntries() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let txID = UUID()
    let explicitID = UUID()
    // NOTE: synthesized enum coding wraps each associated value in a
    // `{"_0": …}` container — this is the exact on-disk v1 shape.
    let v1JSON = """
      [{"monthKey":"2026-12","change":{"income":{"_0":9}}},\
      {"monthKey":"","change":{"transaction":{"_0":\
      {"id":"\(txID.uuidString)","date":789000000,"payee":"V1",\
      "amountCents":50,"note":""}}}},\
      {"monthKey":"2026-11","change":{"income":{"_0":1}},\
      "envelopeId":"\(explicitID.uuidString)"}]
      """.data(using: .utf8)!
    try v1JSON.write(to: dir.appendingPathComponent("outbox.json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    XCTAssertNil(outbox.lastLoadError)
    XCTAssertEqual(outbox.pending.count, 3)
    XCTAssertEqual(
      outbox.entries.map(\.entity),
      [SyncEntity.budget, SyncEntity.transaction, SyncEntity.budget])
    // "" scope (unscoped legacy append) maps to household nil.
    XCTAssertEqual(outbox.monthKeys, ["2026-12", nil, "2026-11"])
    // Missing ids minted (first two); the explicit v1 id survives byte-identical.
    XCTAssertEqual(outbox.envelopeIds.count, 3)
    XCTAssertEqual(Set(outbox.envelopeIds).count, 3)
    XCTAssertEqual(outbox.envelopeIds[2], explicitID)
    // The legacy transaction (no cleared/deletedAt/updatedAt keys) decodes
    // with plan-01/02 defaults.
    if case .transaction(let tx) = outbox.pending[1] {
      XCTAssertEqual(tx.id, txID)
      XCTAssertTrue(tx.cleared)
      XCTAssertNil(tx.deletedAt)
    } else {
      XCTFail("expected transaction entry")
    }
  }

  func testV1PayloadDecodesWithDerivedEntity() throws {
    // A v1 sealed payload (no entity key) resolves by change.
    let legacy = """
      {"monthKey":"2026-12","change":{"income":{"_0":9}}}
      """.data(using: .utf8)!
    let payload = try JSONDecoder().decode(SyncEngine.V2Payload.self, from: legacy)
    XCTAssertEqual(payload.entity, SyncEntity.legacyOutbox)
    XCTAssertEqual(payload.resolvedEntity, SyncEntity.budget)

    let legacyTx = """
      {"monthKey":"2026-12","change":{"transaction":{"_0":\
      {"id":"\(UUID().uuidString)","date":789000000,"payee":"V1",\
      "amountCents":50,"note":""}}}}
      """.data(using: .utf8)!
    let txPayload = try JSONDecoder().decode(SyncEngine.V2Payload.self, from: legacyTx)
    XCTAssertEqual(txPayload.resolvedEntity, SyncEntity.transaction)
  }

  // MARK: - Registry + unknown-entity preservation

  func testUnknownEnvelopeEntityPreservedWithoutDecrypt() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store, outbox) = try await seedStore(dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    // A future writer's entity: opaque bytes the current client must preserve
    // (record + count) without decrypting.
    let foreign = SyncClient.E2EEnvelope(
      kid: kid, householdHash: hash, id: UUID().uuidString,
      entity: "payee", updatedAt: iso(1_790_000_000),
      deviceId: UUID().uuidString, nonce: "eA", ciphertext: "eA")
    let applied = try await engine.applyRemoteEnvelopes(
      [foreign], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(applied, 1, "preserved envelopes count as applied")
    let txc = await store.transactions.count
    XCTAssertEqual(txc, 0)
    let skipped = await engine.lastSkippedCount
    XCTAssertEqual(skipped, 0, "preservation is not a skip (no warning)")
    let warned = await engine.lastSyncWarning
    XCTAssertNil(warned)

    // Redelivery is a no-op (version recorded).
    let again = try await engine.applyRemoteEnvelopes(
      [foreign], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(again, 0)
  }

  func testUnknownPayloadEntityPreservedAndCustomApplierDispatched() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store, outbox) = try await seedStore(dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    // Unknown payload entity with no applier: preserved, store untouched.
    let mystery = try await sealPayload(
      engine: engine,
      payload: SyncEngine.V2Payload(
        monthKey: "2026-12", change: .income(777), entity: "mystery"),
      id: UUID(), updatedAt: iso(1_790_000_000),
      hash: hash, householdId: hid, kid: kid)
    let applied = try await engine.applyRemoteEnvelopes(
      [mystery], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(applied, 1)
    let income = await store.month.plannedIncome
    XCTAssertEqual(income, 0, "unknown entities never apply")

    // A registered applier receives its entity as ONE batch, in order.
    var received: [[(monthKey: String?, change: OutboxChange)]] = []
    await MainActor.run {
      engine.registerEntityApplier("mystery") { items in
        received.append(items)
        return items.count
      }
    }
    let second = try await sealPayload(
      engine: engine,
      payload: SyncEngine.V2Payload(
        monthKey: "2026-12", change: .income(1), entity: "mystery"),
      id: UUID(), updatedAt: iso(1_790_000_001),
      hash: hash, householdId: hid, kid: kid)
    let third = try await sealPayload(
      engine: engine,
      payload: SyncEngine.V2Payload(
        monthKey: "2026-12", change: .income(2), entity: "mystery"),
      id: UUID(), updatedAt: iso(1_790_000_002),
      hash: hash, householdId: hid, kid: kid)
    let applied2 = try await engine.applyRemoteEnvelopes(
      [mystery, second, third], hash: hash, householdId: hid, store: store)
    // mystery already versioned → only the two new envelopes apply.
    XCTAssertEqual(applied2, 2)
    XCTAssertEqual(received.count, 1, "one batch per entity per page")
    XCTAssertEqual(received.first?.count, 2)
    if case .income(1) = received.first?[0].change {} else {
      XCTFail("batch order must match envelope order")
    }
    let income2 = await store.month.plannedIncome
    XCTAssertEqual(income2, 0, "custom entities bypass the store")
  }

  func testRegistryOverrideTakesPrecedenceOverStore() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store, outbox) = try await seedStore(dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)
    outbox.append(.income(4242), monthKey: "2026-12")

    var intercepted = false
    await MainActor.run {
      engine.registerEntityApplier(SyncEntity.budget) { _ in
        intercepted = true
        return 1
      }
    }
    let sealed = try await engine.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    _ = try await engine.applyRemoteEnvelopes(
      sealed, hash: hash, householdId: hid, store: store)
    XCTAssertTrue(intercepted, "registered applier wins over built-in routing")
    let income = await store.month.plannedIncome
    XCTAssertEqual(income, 0, "store routing bypassed by the override")
  }

  // MARK: - Envelope tombstones (foreign deleted=true)

  func testDeletedEnvelopeTombstonesRow() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store, outbox) = try await seedStore(dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)
    let tx = BudgetTransaction(
      payee: "Marked", amountCents: 60,
      updatedAt: Date(timeIntervalSince1970: 1_790_000_000))
    await store.addTransaction(tx)

    // Foreign deleted=true envelope names the row → tombstoned.
    let tomb = try await sealPayload(
      engine: engine,
      payload: SyncEngine.V2Payload(monthKey: "2026-12", change: .transaction(tx)),
      id: UUID(), updatedAt: iso(1_790_000_100), deleted: true,
      hash: hash, householdId: hid, kid: kid)
    let applied = try await engine.applyRemoteEnvelopes(
      [tomb], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(applied, 1)
    let txs = await store.transactions
    XCTAssertTrue(txs.isEmpty)

    // A stale live version can no longer resurrect it.
    let stale = try await sealPayload(
      engine: engine,
      payload: SyncEngine.V2Payload(monthKey: "2026-12", change: .transaction(tx)),
      id: UUID(), updatedAt: iso(1_790_000_050),
      hash: hash, householdId: hid, kid: kid)
    let appliedStale = try await engine.applyRemoteEnvelopes(
      [stale], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(appliedStale, 0, "version recorded for dedupe, but no row wins (tombstone holds)")
    let txs2 = await store.transactions
    XCTAssertTrue(txs2.isEmpty, "tombstone suppresses the stale live version")
  }

  // MARK: - Applier idempotency (at-least-once contract)

  func testSameRowRedeliveredUnderNewEnvelopeIdAppliesOnce() async throws {
    // Retry replays envelopes the version map never recorded (e.g. a crash
    // between group flushes, or a relay redelivery under a new id). The
    // store batch must absorb the duplicate: one row, spent counted once.
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let foodID = UUID()
    struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "G", categories: [BudgetCategory(id: foodID, name: "Food", planned: 10_000)])])
    try JSONEncoder().encode(Snap(month: month, transactions: [])).write(
      to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    let store = await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    let tx = BudgetTransaction(
      payee: "Dup", categoryID: foodID, amountCents: 400,
      updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    let first = try await sealPayload(
      engine: engine,
      payload: SyncEngine.V2Payload(monthKey: "2026-12", change: .transaction(tx)),
      id: UUID(), updatedAt: iso(1_700_000_010),
      hash: hash, householdId: hid, kid: kid)
    let second = try await sealPayload(
      engine: engine,
      payload: SyncEngine.V2Payload(monthKey: "2026-12", change: .transaction(tx)),
      id: UUID(), updatedAt: iso(1_700_000_020),
      hash: hash, householdId: hid, kid: kid)
    let applied = try await engine.applyRemoteEnvelopes(
      [first, second], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(applied, 1, "first wins the row; the duplicate tie-skips (still versioned, never double-counts spent)")
    let txs = await store.transactions
    XCTAssertEqual(txs.count, 1, "LWW tie skips the duplicate row")
    let spent = await store.month.groups.flatMap(\.categories).first?.spent
    XCTAssertEqual(spent, 400, "spent counted exactly once")
  }

  // MARK: - Deferred tombstones + nil-scope preserve + replay routing

  func testOffMonthTombstoneDefersConvertedDelete() async throws {
    // A foreign deleted=true envelope for another month must defer the
    // CONVERTED tombstone — replaying a live row would resurrect it.
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store, outbox) = try await seedStore(dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)
    let tx = BudgetTransaction(
      payee: "OffMonth", amountCents: 60,
      updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    let tomb = try await sealPayload(
      engine: engine,
      payload: SyncEngine.V2Payload(monthKey: "2026-11", change: .transaction(tx)),
      id: UUID(), updatedAt: iso(1_700_000_100), deleted: true,
      hash: hash, householdId: hid, kid: kid)
    let applied = try await engine.applyRemoteEnvelopes(
      [tomb], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(applied, 0, "off-month tombstones stage (versioned) with zero activity toward the routing store (P2-1)")
    let queued = try await MainActor.run {
      try engine.loadDeferredPayloads(monthKey: "2026-11", directory: dir)
    }
    XCTAssertEqual(queued.count, 1)
    if case .deleteTransaction(let id, _) = queued.first?.change {
      XCTAssertEqual(id, tx.id, "deferred as the converted tombstone, not the live row")
    } else {
      XCTFail("expected deferred .deleteTransaction, got \(String(describing: queued.first?.change))")
    }

    // Replay into the other month drops the row (no resurrect).
    let store11 = await BudgetStore(monthKey: "2026-11", directory: dir, outbox: outbox)
    await store11.applyRemoteChange(monthKey: "2026-11", change: .transaction(tx))
    let replayed = try await engine.replayDeferred(monthKey: "2026-11", store: store11)
    XCTAssertEqual(replayed, 1)
    let txs11 = await store11.transactions
    XCTAssertTrue(txs11.isEmpty)
  }

  func testNilScopePreservedWithoutApplying() async throws {
    // Household (`""`) scopes never coerce onto the open month: recorded +
    // counted, never applied.
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (store, outbox) = try await seedStore(dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)
    let env = try await sealPayload(
      engine: engine,
      payload: SyncEngine.V2Payload(monthKey: "", change: .income(999)),
      id: UUID(), updatedAt: iso(1_700_000_000),
      hash: hash, householdId: hid, kid: kid)
    let applied = try await engine.applyRemoteEnvelopes(
      [env], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(applied, 1, "preserved + counted")
    let income = await store.month.plannedIncome
    XCTAssertEqual(income, 0, "nil scope never touches the open month")
    let again = try await engine.applyRemoteEnvelopes(
      [env], hash: hash, householdId: hid, store: store)
    XCTAssertEqual(again, 0)
  }

  func testReplayDeferredDispatchesThroughRegistry() async throws {
    // Deferred replay uses the same registry: a registered applier receives
    // the replayed batch instead of the store.
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let (_, outbox) = try await seedStore(dir: dir)
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)

    // Seed a deferred queue for 2026-11 directly.
    let tx = BudgetTransaction(
      payee: "Replay", amountCents: 75,
      updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    let payload = SyncEngine.V2Payload(monthKey: "2026-11", change: .transaction(tx))
    try await MainActor.run {
      try engine.storeDeferredPayloads([payload], monthKey: "2026-11", directory: dir)
    }
    var received: [[(monthKey: String?, change: OutboxChange)]] = []
    await MainActor.run {
      engine.registerEntityApplier(SyncEntity.transaction) { items in
        received.append(items)
        return items.count
      }
    }
    let store11 = await BudgetStore(monthKey: "2026-11", directory: dir, outbox: outbox)
    let replayed = try await engine.replayDeferred(monthKey: "2026-11", store: store11)
    XCTAssertEqual(replayed, 1)
    XCTAssertEqual(received.count, 1, "replay dispatches through the registry")
    XCTAssertEqual(received.first?.count, 1)
    let txs11 = await store11.transactions
    XCTAssertTrue(txs11.isEmpty, "store routing bypassed by the override")
  }

  // MARK: - Convergence on the generic path

  func testThreeWayClearDeleteRestoreConverges() async throws {
    try requiresKeychain()
    let (savedID, savedSeed) = stashDevice()
    defer { restoreDevice(id: savedID, seed: savedSeed) }
    _ = try DeviceAuth.ensureCredentials()
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (hid, _, hash, kid, saved) = try makeHousehold()
    defer { cleanupHousehold(id: hid, hash: hash, saved: saved, dir: nil) }

    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let (storeA, outboxA) = try await seedStore(dir: dirA)
    let (storeB, outboxB) = try await seedStore(dir: dirB)
    let engineA = await SyncEngine(client: client, outbox: outboxA)
    let engineB = await SyncEngine(client: client, outbox: outboxB)

    let base = BudgetTransaction(
      payee: "Race", amountCents: 300,
      updatedAt: Date(timeIntervalSince1970: 1_790_000_000))
    await storeA.addTransaction(base)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .transaction(base))

    // A: clear → trash → empty (tombstone). B concurrently edits (newest).
    await storeA.setCleared(id: base.id, cleared: true)
    await storeA.trashTransaction(id: base.id)
    await storeA.emptyTrash()
    try await Task.sleep(nanoseconds: 50_000_000)
    var editB = await storeB.transactions.first!
    editB.payee = "Race (confirmed)"
    await storeB.updateTransaction(editB)

    // Full exchange both directions (relay order = rowid order).
    let envA = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    let envB = try await engineB.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    _ = try await engineB.applyRemoteEnvelopes(envA, hash: hash, householdId: hid, store: storeB)
    _ = try await engineA.applyRemoteEnvelopes(envB, hash: hash, householdId: hid, store: storeA)

    // Newest live version (B's edit) beats the older tombstone on BOTH sides.
    let txsA = await storeA.transactions
    let txsB = await storeB.transactions
    XCTAssertEqual(txsA.count, 1)
    XCTAssertEqual(txsB, txsA)
    XCTAssertEqual(txsA.first?.payee, "Race (confirmed)")
    XCTAssertNil(txsA.first?.deletedAt)

    // A deletes again (newest) → both converge to gone.
    try await Task.sleep(nanoseconds: 50_000_000)
    await storeA.trashTransaction(id: base.id)
    await storeA.emptyTrash()
    let envA2 = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    // Only the two newest entries are unversioned on B (older ids dedupe).
    let appliedB = try await engineB.applyRemoteEnvelopes(
      envA2, hash: hash, householdId: hid, store: storeB)
    XCTAssertGreaterThanOrEqual(appliedB, 1)
    let txsA2 = await storeA.transactions
    let txsB2 = await storeB.transactions
    XCTAssertTrue(txsA2.isEmpty)
    XCTAssertEqual(txsB2, txsA2)
  }
}
