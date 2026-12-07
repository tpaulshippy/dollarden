import CryptoKit
import Foundation
import Security
import XCTest

@testable import DollarDen

/// Plan 04 phases 1–3: validated manual accounts, derived balances, opening
/// entries, close/reopen/delete rules, transaction links, and blind sync.
final class AccountsTests: XCTestCase {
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

  private func seedStore(
    monthKey: String = "2026-12", dir: URL, month: BudgetMonth? = nil,
    transactions: [BudgetTransaction] = []
  ) async throws -> (BudgetStore, OutboxStore) {
    try JSONEncoder().encode(
      Snap(month: month ?? BudgetMonth(monthKey: monthKey), transactions: transactions)
    ).write(
      to: dir.appendingPathComponent("budget-\(monthKey).json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    return (await BudgetStore(monthKey: monthKey, directory: dir, outbox: outbox), outbox)
  }

  // MARK: - Taxonomy validation

  func testValidatedTaxonomyAndNicknameRules() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)

    // Banking without a subtype normalizes to .other (never rejects).
    let checkingOpt = await store.addAccount(kind: .banking, nickname: "Checking")
    let checkingID = try XCTUnwrap(checkingOpt)
    let checkingRowOpt = await store.account(id: checkingID)
    let checking = try XCTUnwrap(checkingRowOpt)
    XCTAssertEqual(checking.subtype, .other)

    // Cash forces no subtype and hides the institution field.
    let cashOpt = await store.addAccount(
      kind: .cash, subtype: .savings, institutionName: "Bank",
      nickname: "Wallet", startingBalance: 5_000)
    let cashID = try XCTUnwrap(cashOpt)
    let cashRowOpt = await store.account(id: cashID)
    let cash = try XCTUnwrap(cashRowOpt)
    XCTAssertNil(cash.subtype)
    XCTAssertEqual(cash.institutionName, "")

    // Blank nicknames are a clean no-op.
    let blankOpt = await store.addAccount(kind: .cash, nickname: "   ")
    XCTAssertNil(blankOpt)
    let count = await store.accounts.count
    XCTAssertEqual(count, 2)

    // Rename edits nickname only; blank renames no-op; institution immutable.
    await store.renameAccount(id: checkingID, nickname: "  Primary Checking ")
    let renamedOpt = await store.account(id: checkingID)
    let renamed = try XCTUnwrap(renamedOpt)
    XCTAssertEqual(renamed.nickname, "Primary Checking")
    XCTAssertEqual(renamed.institutionName, "")
    await store.renameAccount(id: checkingID, nickname: "  ")
    let stillOpt = await store.account(id: checkingID)
    let still = try XCTUnwrap(stillOpt)
    XCTAssertEqual(still.nickname, "Primary Checking")
  }

  // MARK: - Opening entry + derived balance

  func testOpeningEntryAndDerivedBalance() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir)
    let idOpt = await store.addAccount(
      kind: .banking, subtype: .checking, institutionName: "Bank",
      nickname: "Checking", startingBalance: 100_000)
    let id = try XCTUnwrap(idOpt)

    let balance = await store.currentBalance(accountID: id)
    XCTAssertEqual(balance, 100_000)
    let txs = await store.transactions
    XCTAssertEqual(txs.count, 1)
    let opening = try XCTUnwrap(txs.first)
    XCTAssertEqual(opening.isOpeningBalance, true)
    XCTAssertEqual(opening.amountCents, 100_000)
    XCTAssertEqual(opening.accountID, id)
    XCTAssertNil(opening.categoryID)

    // Opening markers never inflate the spend summary…
    let month = await store.month
    XCTAssertEqual(
      EnvelopeMath.totalSpentIncludingUnassigned(month, transactions: txs), 0)
    // …but they persist across reloads with the ledger.
    let store2 = await BudgetStore(
      monthKey: "2026-12", directory: dir, outbox: OutboxStore(directory: dir))
    let balance2 = await store2.currentBalance(accountID: id)
    XCTAssertEqual(balance2, 100_000)
    let entities = outbox.entries.map(\.entity)
    XCTAssertTrue(entities.contains(SyncEntity.account))
    XCTAssertTrue(entities.contains(SyncEntity.transaction))
  }

  func testSpendAndTransferDeltas() async throws {
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "G", categories: [BudgetCategory(id: foodID, name: "Food", planned: 10_000)])])
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let aOpt = await store.addAccount(kind: .banking, nickname: "A", startingBalance: 100_000)
    let bOpt = await store.addAccount(kind: .banking, nickname: "B", startingBalance: 0)
    let a = try XCTUnwrap(aOpt)
    let b = try XCTUnwrap(bOpt)

    // Categorized spend reduces the linked account and bumps the category.
    await store.addTransaction(BudgetTransaction(
      payee: "Groceries", categoryID: foodID, amountCents: 20_000, accountID: a))
    let balanceA = await store.currentBalance(accountID: a)
    XCTAssertEqual(balanceA, 80_000)
    // Unlinked spend touches no account.
    await store.addTransaction(BudgetTransaction(
      payee: "Cash", categoryID: foodID, amountCents: 5_000, accountID: nil))
    let balanceA2 = await store.currentBalance(accountID: a)
    XCTAssertEqual(balanceA2, 80_000)

    // Transfer pair: equal-magnitude opposite-sign, category-free, no spend.
    let ok = await store.createTransfer(
      from: a, to: b, cents: 30_000, date: Date(), payee: "Move")
    XCTAssertTrue(ok)
    let balanceA3 = await store.currentBalance(accountID: a)
    let balanceB = await store.currentBalance(accountID: b)
    XCTAssertEqual(balanceA3, 50_000)
    XCTAssertEqual(balanceB, 30_000)
    let legs = await store.transactions.filter { $0.transferID != nil }
    XCTAssertEqual(legs.count, 2)
    XCTAssertEqual(legs.reduce(0) { $0 + $1.amountCents }, 0, "pair sums to zero")
    XCTAssertNotEqual(legs[0].accountID, legs[1].accountID, "distinct accounts")
    XCTAssertTrue(legs.allSatisfy { $0.categoryID == nil })
    let spent = await store.month.groups.flatMap(\.categories).first?.spent
    XCTAssertEqual(spent, 25_000, "transfers never bump spend")

    // Invalid transfers fail cleanly.
    let badSame = await store.createTransfer(
      from: a, to: a, cents: 10, date: Date(), payee: "X")
    XCTAssertFalse(badSame)
    let badZero = await store.createTransfer(
      from: a, to: b, cents: 0, date: Date(), payee: "X")
    XCTAssertFalse(badZero)
    let badName = await store.createTransfer(
      from: a, to: b, cents: 10, date: Date(), payee: "  ")
    XCTAssertFalse(badName)
    let badUnknown = await store.createTransfer(
      from: UUID(), to: b, cents: 10, date: Date(), payee: "X")
    XCTAssertFalse(badUnknown)
  }

  func testDerivedBalancesFuzz() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let aOpt = await store.addAccount(kind: .banking, nickname: "A", startingBalance: 100_000)
    let bOpt = await store.addAccount(kind: .cash, nickname: "B", startingBalance: 0)
    let a = try XCTUnwrap(aOpt)
    let b = try XCTUnwrap(bOpt)

    // Deterministic pseudo-random op sequence (seeded LCG — no flakiness).
    var seed: UInt64 = 42
    func next(_ modulus: UInt64) -> UInt64 {
      seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return (seed >> 33) % modulus
    }
    var expectedA = 100_000
    var expectedB = 0
    for i in 0..<200 {
      let op = next(4)
      let cents = Int(next(5_000)) + 1
      if op == 0 {
        await store.addTransaction(BudgetTransaction(
          payee: "Spend \(i)", amountCents: cents, accountID: a))
        expectedA -= cents
      } else if op == 1 {
        await store.addTransaction(BudgetTransaction(
          payee: "Spend \(i)", amountCents: cents, accountID: b))
        expectedB -= cents
      } else if op == 2 {
        _ = await store.createTransfer(
          from: a, to: b, cents: cents, date: Date(), payee: "T\(i)")
        expectedA -= cents
        expectedB += cents
      } else {
        _ = await store.createTransfer(
          from: b, to: a, cents: cents, date: Date(), payee: "T\(i)")
        expectedB -= cents
        expectedA += cents
      }
    }
    let balanceA = await store.currentBalance(accountID: a)
    let balanceB = await store.currentBalance(accountID: b)
    XCTAssertEqual(balanceA, expectedA)
    XCTAssertEqual(balanceB, expectedB)
    let global = expectedA + expectedB
    let derived = (balanceA ?? 0) + (balanceB ?? 0)
    XCTAssertEqual(derived, global, "per-account and global sums agree")
  }

  // MARK: - Close / reopen / delete

  func testCloseRequiresZeroOrReceiver() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let aOpt = await store.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)
    let bOpt = await store.addAccount(kind: .banking, nickname: "B", startingBalance: 0)
    let a = try XCTUnwrap(aOpt)
    let b = try XCTUnwrap(bOpt)

    // Nonzero balance without a receiver: clean no-op, money never strands.
    let refused = await store.closeAccount(id: a)
    XCTAssertFalse(refused)
    let stillOpen = await store.openAccounts.map(\.id)
    XCTAssertTrue(stillOpen.contains(a))
    let balanceA = await store.currentBalance(accountID: a)
    XCTAssertEqual(balanceA, 10_000)

    // With a receiver: transfer pair posts, balance lands, account closes.
    let closed = await store.closeAccount(id: a, receivingAccountID: b)
    XCTAssertTrue(closed)
    let balanceA2 = await store.currentBalance(accountID: a)
    let balanceB = await store.currentBalance(accountID: b)
    XCTAssertEqual(balanceA2, 0)
    XCTAssertEqual(balanceB, 10_000)
    let openAfter = await store.openAccounts.map(\.id)
    XCTAssertFalse(openAfter.contains(a))
    let closedList = await store.closedAccounts.map(\.id)
    XCTAssertEqual(closedList, [a])

    // Reopen returns it to the default list.
    await store.reopenAccount(id: a)
    let openAgain = await store.openAccounts.map(\.id)
    XCTAssertTrue(openAgain.contains(a))
  }

  func testCloseZeroBalanceNeedsNoReceiver() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let aOpt = await store.addAccount(kind: .cash, nickname: "Empty")
    let a = try XCTUnwrap(aOpt)
    let closed = await store.closeAccount(id: a)
    XCTAssertTrue(closed)
    let legs = await store.transactions.filter { $0.transferID != nil }
    XCTAssertTrue(legs.isEmpty, "zero-balance close posts no transfer")
  }

  func testDeleteOnlyWhenZero() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir)
    let aOpt = await store.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)
    let a = try XCTUnwrap(aOpt)
    // Funded delete refuses.
    let refused = await store.deleteAccount(id: a)
    XCTAssertFalse(refused)
    let alive = await store.account(id: a)
    XCTAssertNotNil(alive)
    // Drain via spend, then delete tombstones.
    await store.addTransaction(BudgetTransaction(payee: "Out", amountCents: 10_000, accountID: a))
    let deleted = await store.deleteAccount(id: a)
    XCTAssertTrue(deleted)
    let gone = await store.account(id: a)
    XCTAssertNil(gone)
    let tombstoned = await store.accounts.first(where: { $0.id == a })
    XCTAssertEqual(tombstoned?.tombstone, true)
    let deletedDefault = await store.defaultAccountID()
    XCTAssertNil(deletedDefault, "no open accounts left")
    XCTAssertTrue(outbox.entries.map(\.entity).contains(SyncEntity.account))
  }

  // MARK: - Last-used default

  func testDefaultAccountIsLastUsedElseFirst() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let none = await store.defaultAccountID()
    XCTAssertNil(none)
    let aOpt = await store.addAccount(kind: .banking, nickname: "A")
    let bOpt = await store.addAccount(kind: .banking, nickname: "B")
    let a = try XCTUnwrap(aOpt)
    let b = try XCTUnwrap(bOpt)
    // Account creation writes opening entries, so history always exists
    // past this point. The default is the most recent OPENING entry under
    // the documented rule — recomputed here from the visible rows (dates +
    // ids) so the test asserts the exact fallback, not "any open account".
    let initial = await store.defaultAccountID()
    let initialID = try XCTUnwrap(initial)
    let txsAfterCreate = await store.transactions
    let expectedInitial = txsAfterCreate
      .filter { $0.accountID == a || $0.accountID == b }
      .max(by: {
        if $0.date != $1.date { return $0.date < $1.date }
        return $0.id.uuidString < $1.id.uuidString
      })?.accountID
    XCTAssertEqual(initialID, expectedInitial)
    await store.addTransaction(BudgetTransaction(
      date: Date().addingTimeInterval(10), payee: "X", amountCents: 10,
      accountID: b))
    await store.addTransaction(BudgetTransaction(
      date: Date().addingTimeInterval(20), payee: "Y", amountCents: 10,
      accountID: a))
    let lastUsed = await store.defaultAccountID()
    XCTAssertEqual(lastUsed, a, "most recently referenced open account wins")
    // Same-dated transactions tie-break deterministically on the
    // transaction id (larger uuidString wins, mirroring
    // `defaultAccountID` — account ids are NOT the tie-break key), and
    // repeated calls agree, so synced devices choose the same account.
    // Dated past every earlier row so the tie pair — not X/Y — decides.
    let sameDate = Date().addingTimeInterval(30)
    await store.addTransaction(BudgetTransaction(
      date: sameDate, payee: "Tie A", amountCents: 1, accountID: a))
    await store.addTransaction(BudgetTransaction(
      date: sameDate, payee: "Tie B", amountCents: 1, accountID: b))
    let tieRows = await store.transactions.filter {
      $0.payee == "Tie A" || $0.payee == "Tie B"
    }
    let tieWinner = tieRows.max(by: {
      if $0.date != $1.date { return $0.date < $1.date }
      return $0.id.uuidString < $1.id.uuidString
    })?.accountID
    let first = await store.defaultAccountID()
    let second = await store.defaultAccountID()
    XCTAssertEqual(first, tieWinner)
    XCTAssertEqual(second, tieWinner)
    // Explicit nils survive the store (no backfill): "No account" is real.
    await store.addTransaction(BudgetTransaction(payee: "Z", amountCents: 5))
    let explicitNil = await store.transactions.last?.accountID
    XCTAssertNil(explicitNil)
    // Closing removes it from the default pool (balance moves to B first).
    let closedA = await store.closeAccount(id: a, receivingAccountID: b)
    XCTAssertTrue(closedA)
    let afterClose = await store.defaultAccountID()
    XCTAssertEqual(afterClose, b)
  }

  func testRemoteLegacyTransactionsKeepNilAccount() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let legacy = BudgetTransaction(payee: "Legacy", amountCents: 40)
    XCTAssertNil(legacy.accountID)
    await store.applyRemoteChange(monthKey: "2026-12", change: .transaction(legacy))
    // Unwrap the stored row (not just the first accountID): the assertion
    // must fail if the remote row never applied at all (cubic PR #11).
    let storedTxs = await store.transactions
    let stored = try XCTUnwrap(storedTxs.first(where: { $0.id == legacy.id }))
    XCTAssertEqual(stored.id, legacy.id)
    XCTAssertNil(stored.accountID, "nil-safe back-compat for legacy payloads")
  }

  // MARK: - Sync

  func testAccountEnvelopesRoundTrip() async throws {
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
    await storeB.registerSyncEntities(on: engineB)

    let aOpt = await storeA.addAccount(
      kind: .banking, subtype: .checking, nickname: "Checking", startingBalance: 50_000)
    let a = try XCTUnwrap(aOpt)
    await storeA.renameAccount(id: a, nickname: "Primary")
    // Transaction link rides the transaction envelope nil-safe.
    await storeA.addTransaction(BudgetTransaction(payee: "Shop", amountCents: 100, accountID: a))

    let sealed = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    XCTAssertFalse(sealed.isEmpty)
    let applied = try await engineB.applyRemoteEnvelopes(
      sealed, hash: hash, householdId: hid, store: storeB)
    XCTAssertGreaterThanOrEqual(applied, sealed.count - 1)
    let rowBOpt = await storeB.account(id: a)
    let rowB = try XCTUnwrap(rowBOpt)
    XCTAssertEqual(rowB.nickname, "Primary")
    XCTAssertEqual(rowB.subtype, .checking)
    let txsB = await storeB.transactions
    XCTAssertTrue(txsB.contains(where: { $0.accountID == a }))
    let balanceB = await storeB.currentBalance(accountID: a)
    // Opening + spend replicated through ordinary envelopes.
    XCTAssertEqual(balanceB, 49_900)

    let again = try await engineB.applyRemoteEnvelopes(
      sealed, hash: hash, householdId: hid, store: storeB)
    XCTAssertEqual(again, 0)
  }

  func testRenameVsCloseRaceConvergesLastWriterWins() async throws {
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
    await storeA.registerSyncEntities(on: engineA)
    await storeB.registerSyncEntities(on: engineB)

    let aOpt = await storeA.addAccount(kind: .cash, nickname: "Wallet")
    let a = try XCTUnwrap(aOpt)
    let seed = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    _ = try await engineB.applyRemoteEnvelopes(seed, hash: hash, householdId: hid, store: storeB)

    // Concurrent offline edits: A renames (older), B closes (newer).
    await storeA.renameAccount(id: a, nickname: "Cash")
    try await Task.sleep(nanoseconds: 50_000_000)
    let closedB = await storeB.closeAccount(id: a)
    XCTAssertTrue(closedB)

    let envA = try await engineA.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    let envB = try await engineB.sealPendingEnvelopes(hash: hash, householdId: hid, kid: kid)
    _ = try await engineA.applyRemoteEnvelopes(envB, hash: hash, householdId: hid, store: storeA)
    _ = try await engineB.applyRemoteEnvelopes(envA, hash: hash, householdId: hid, store: storeB)
    // Newest row wins whole-row LWW: B's close stands, with A's rename folded
    // only if A's envelope were newer (it is not). Compare the full closed
    // rows — ids alone would pass with divergent nicknames (cubic PR #11).
    let closedA = await storeA.closedAccounts
    let closedBList = await storeB.closedAccounts
    XCTAssertEqual(closedA.map(\.id), closedBList.map(\.id))
    XCTAssertEqual(closedA, closedBList)
    XCTAssertEqual(closedA.map(\.id), [a])
  }

  func testDeleteVsEditConverges() async throws {
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (storeA, _) = try await seedStore(dir: dirA)
    let (storeB, _) = try await seedStore(dir: dirB)
    let aOpt = await storeA.addAccount(kind: .cash, nickname: "Wallet")
    let a = try XCTUnwrap(aOpt)
    let rowAOpt = await storeA.account(id: a)
    let rowA = try XCTUnwrap(rowAOpt)
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .account(rowA))

    // A deletes; B's concurrent rename is OLDER than the tombstone → the
    // delete wins on both sides (stale edit never resurrects).
    let deletedA = await storeA.deleteAccount(id: a)
    XCTAssertTrue(deletedA)
    var stale = rowA
    stale.nickname = "Pocket"
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .account(stale))
    let storedBOpt = await storeB.account(id: a)
    // B already held `rowA` at the same clock: tie keeps the stored row.
    XCTAssertEqual(storedBOpt?.nickname, "Wallet")
    // A's tombstone (strictly newer) drops B's row too.
    let tombRows = await storeA.accounts
    let tombRow = try XCTUnwrap(tombRows.first(where: { $0.id == a }))
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .account(tombRow))
    let tombstonedB = await storeB.account(id: a)
    XCTAssertNil(tombstonedB, "newer tombstone wins over the older rename")

    // A strictly newer rename resurrects on both sides (restore wins).
    var fresh = tombRow
    fresh.nickname = "Pocket"
    fresh.tombstone = false
    fresh.updatedAt = Date().addingTimeInterval(60)
    await storeA.applyRemoteChange(monthKey: "2026-12", change: .account(fresh))
    await storeB.applyRemoteChange(monthKey: "2026-12", change: .account(fresh))
    let aliveA = await storeA.account(id: a)
    let aliveB = await storeB.account(id: a)
    XCTAssertEqual(aliveA?.nickname, "Pocket")
    XCTAssertEqual(aliveB?.nickname, "Pocket")
  }

  // MARK: - Web-client totals parity

  func testAccountsNeverMoveBudgetTotals() async throws {
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 50_000,
      groups: [CategoryGroup(
        name: "G", categories: [BudgetCategory(id: foodID, name: "Food", planned: 10_000)])])
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let before = await store.month
    let beforeTotals = (
      EnvelopeMath.totalPlanned(before),
      EnvelopeMath.totalSpentIncludingUnassigned(before, transactions: []))

    let aOpt = await store.addAccount(kind: .banking, nickname: "A", startingBalance: 100_000)
    let bOpt = await store.addAccount(kind: .banking, nickname: "B")
    let a = try XCTUnwrap(aOpt)
    let b = try XCTUnwrap(bOpt)
    await store.addTransaction(BudgetTransaction(
      payee: "Shop", categoryID: foodID, amountCents: 1_000, accountID: a))
    _ = await store.createTransfer(from: a, to: b, cents: 5_000, date: Date(), payee: "Move")
    _ = await store.closeAccount(id: b, receivingAccountID: a)
    await store.renameAccount(id: a, nickname: "Primary")
    _ = await store.closeAccount(id: a)

    let after = await store.month
    let afterTotals = (
      EnvelopeMath.totalPlanned(after),
      EnvelopeMath.totalSpentIncludingUnassigned(after, transactions: await store.transactions))
    // Only the categorized spend moved anything; accounts/transfers/close
    // left planned + category spent untouched.
    XCTAssertEqual(afterTotals.0, beforeTotals.0)
    XCTAssertEqual(afterTotals.1, beforeTotals.1 + 1_000)
  }

  // MARK: - Transfer pair deletion

  func testDeleteTransferRemovesBothLegs() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let aOpt = await store.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)
    let bOpt = await store.addAccount(kind: .banking, nickname: "B")
    let a = try XCTUnwrap(aOpt)
    let b = try XCTUnwrap(bOpt)
    let ok = await store.createTransfer(from: a, to: b, cents: 4_000, date: Date(), payee: "Move")
    XCTAssertTrue(ok)
    let legs = await store.transactions.filter { $0.transferID != nil }
    XCTAssertEqual(legs.count, 2)
    let firstID = try XCTUnwrap(legs.first?.id)
    let removed = await store.deleteTransfer(id: firstID)
    XCTAssertTrue(removed)
    let remaining = await store.transactions.filter { $0.transferID != nil }
    XCTAssertTrue(remaining.isEmpty)
    let balanceA = await store.currentBalance(accountID: a)
    let balanceB = await store.currentBalance(accountID: b)
    XCTAssertEqual(balanceA, 10_000)
    XCTAssertEqual(balanceB, 0)
    // Non-transfer rows and unknown ids refuse.
    await store.addTransaction(BudgetTransaction(payee: "X", amountCents: 10))
    let plainTxs = await store.transactions
    let plainID = try XCTUnwrap(plainTxs.last?.id)
    let refusedPlain = await store.deleteTransfer(id: plainID)
    XCTAssertFalse(refusedPlain)
    let refusedUnknown = await store.deleteTransfer(id: UUID())
    XCTAssertFalse(refusedUnknown)
  }

  // MARK: - Cubic PR #11 review regressions

  func testOpeningRowEditCannotMoveTotals() async throws {
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 50_000,
      groups: [CategoryGroup(
        name: "G", categories: [BudgetCategory(id: foodID, name: "Food", planned: 10_000)])])
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let aOpt = await store.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)
    let a = try XCTUnwrap(aOpt)
    let openingOpt = await store.transactions.first(where: \.isOpeningBalance)
    var opening = try XCTUnwrap(openingOpt)

    // A hostile edit: attach a category, change the amount, rename the link.
    opening.categoryID = foodID
    opening.amountCents = 99_999
    opening.transferID = UUID()
    opening.accountID = nil
    await store.updateTransaction(opening)

    let storedOpt = await store.transactions.first(where: { $0.id == opening.id })
    let stored = try XCTUnwrap(storedOpt)
    XCTAssertTrue(stored.isOpeningBalance, "opening-ness is immutable")
    XCTAssertNil(stored.categoryID, "opening rows never carry spend")
    XCTAssertEqual(stored.amountCents, 10_000, "baseline amount is pinned to creation")
    XCTAssertNil(stored.transferID, "opening rows never join a transfer pair")
    XCTAssertEqual(stored.accountID, a, "opening rows never detach from their account")
    // Totals + derived balance untouched.
    let spent = await store.month.groups.flatMap(\.categories).map(\.spent)
    XCTAssertEqual(spent, [0])
    let summary = EnvelopeMath.totalSpentIncludingUnassigned(
      await store.month, transactions: await store.transactions)
    XCTAssertEqual(summary, 0)
    let balanceAfterEdit = await store.currentBalance(accountID: a)
    XCTAssertEqual(balanceAfterEdit, 10_000)
  }

  func testTransferLegEditMirrorsPartner() async throws {
    let foodID = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 50_000,
      groups: [CategoryGroup(
        name: "G", categories: [BudgetCategory(id: foodID, name: "Food", planned: 10_000)])])
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let aOpt = await store.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)
    let bOpt = await store.addAccount(kind: .banking, nickname: "B")
    let a = try XCTUnwrap(aOpt)
    let b = try XCTUnwrap(bOpt)
    let ok = await store.createTransfer(from: a, to: b, cents: 4_000, date: Date(), payee: "Move")
    XCTAssertTrue(ok)
    let legs = await store.transactions.filter { $0.transferID != nil }
    XCTAssertEqual(legs.count, 2)
    var outLeg = try XCTUnwrap(legs.first(where: { $0.amountCents > 0 }))
    let partnerID = try XCTUnwrap(outLeg.transferID)

    // A hostile edit: new amount + a category + re-pointed accounts.
    outLeg.amountCents = 1_500
    outLeg.categoryID = foodID
    outLeg.accountID = b
    outLeg.transferAccountID = b
    outLeg.payee = "Renamed"
    await store.updateTransaction(outLeg)

    let rows = await store.transactions
    let storedOutOpt = rows.first(where: { $0.id == outLeg.id })
    let storedOut = try XCTUnwrap(storedOutOpt)
    let storedInOpt = rows.first(where: { $0.id == partnerID })
    let storedIn = try XCTUnwrap(storedInOpt)
    XCTAssertNil(storedOut.categoryID)
    XCTAssertNil(storedIn.categoryID)
    XCTAssertEqual(storedOut.accountID, a, "leg account pointers are preserved")
    XCTAssertEqual(storedOut.amountCents, 1_500)
    XCTAssertEqual(storedIn.amountCents, -1_500, "partner mirrors equal-magnitude opposite-sign")
    XCTAssertEqual(storedIn.payee, "Renamed", "descriptors propagate to the partner")
    XCTAssertEqual(storedIn.transferID, storedOut.id)
    // Pair still nets to zero in balances and never touches spent.
    let balanceA = await store.currentBalance(accountID: a)
    let balanceB = await store.currentBalance(accountID: b)
    XCTAssertEqual(balanceA, 10_000 - 1_500)
    XCTAssertEqual(balanceB, 1_500)
    let spent = await store.month.groups.flatMap(\.categories).map(\.spent)
    XCTAssertEqual(spent, [0])
  }

  func testTrashAndRestoreTransferTrashBothLegs() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let aOpt = await store.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)
    let bOpt = await store.addAccount(kind: .banking, nickname: "B")
    let a = try XCTUnwrap(aOpt)
    let b = try XCTUnwrap(bOpt)
    let ok = await store.createTransfer(from: a, to: b, cents: 4_000, date: Date(), payee: "Move")
    XCTAssertTrue(ok)
    let legs = await store.transactions.filter { $0.transferID != nil }
    let firstID = try XCTUnwrap(legs.first?.id)

    await store.trashTransaction(id: firstID)
    let trashed = await store.transactions.filter { $0.transferID != nil && $0.deletedAt != nil }
    XCTAssertEqual(trashed.count, 2, "trashing one leg trashes the partner")
    await store.restoreTransaction(id: firstID)
    let restored = await store.transactions.filter { $0.transferID != nil && $0.deletedAt == nil }
    XCTAssertEqual(restored.count, 2, "restoring one leg restores the partner")
    // Balances whole again.
    let balanceA = await store.currentBalance(accountID: a)
    let balanceB = await store.currentBalance(accountID: b)
    XCTAssertEqual(balanceA, 10_000 - 4_000)
    XCTAssertEqual(balanceB, 4_000)
  }

  func testExpungeSkipsOpeningAndTransferMarkers() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let aOpt = await store.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)
    let bOpt = await store.addAccount(kind: .banking, nickname: "B")
    let a = try XCTUnwrap(aOpt)
    let b = try XCTUnwrap(bOpt)
    let ok = await store.createTransfer(from: a, to: b, cents: 4_000, date: Date(), payee: "Move")
    XCTAssertTrue(ok)

    let openingOpt = await store.transactions.first(where: \.isOpeningBalance)
    let opening = try XCTUnwrap(openingOpt)
    await store.trashTransaction(id: opening.id)
    let legs = await store.transactions.filter { $0.transferID != nil }
    await store.trashTransaction(id: try XCTUnwrap(legs.first?.id))
    await store.emptyTrash()
    // Neither the opening baseline nor the transfer pair credits the
    // unassigned-spend ledger.
    let ledger = await store.expungedUnassignedCents
    XCTAssertEqual(ledger, 0)
    let summary = EnvelopeMath.totalSpentIncludingUnassigned(
      await store.month, transactions: await store.transactions)
    XCTAssertEqual(summary, 0)
  }

  func testTotalSpentExcludesPartialTransferLeg() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    // A lone leg with no partner (partially applied / malformed sync): it
    // must never move the spending total.
    let lone = BudgetTransaction(
      payee: "Half transfer", amountCents: 5_000, transferID: UUID(),
      transferAccountID: UUID())
    await store.applyRemoteChange(monthKey: "2026-12", change: .transaction(lone))
    let stored = await store.transactions
    XCTAssertTrue(stored.contains(where: { $0.id == lone.id }))
    let summary = EnvelopeMath.totalSpentIncludingUnassigned(
      await store.month, transactions: stored)
    XCTAssertEqual(summary, 0)
    // Remote deletes cascade to the partner, so a single tombstone cannot
    // strand half a pair either.
    let aOpt = await store.addAccount(kind: .banking, nickname: "A", startingBalance: 10_000)
    let bOpt = await store.addAccount(kind: .banking, nickname: "B")
    let a = try XCTUnwrap(aOpt)
    let b = try XCTUnwrap(bOpt)
    let ok = await store.createTransfer(from: a, to: b, cents: 2_000, date: Date(), payee: "Move")
    XCTAssertTrue(ok)
    // Pairs are identified by MUTUAL linkage (the lone leg's transferID
    // points at a random id with no row in the store).
    let afterCreate = await store.transactions
    let pairLegs = afterCreate.filter { leg in
      leg.transferID.map { pid in afterCreate.contains(where: { $0.id == pid }) } ?? false
    }
    XCTAssertEqual(pairLegs.count, 2)
    let victim = try XCTUnwrap(pairLegs.first)
    await store.applyRemoteChange(
      monthKey: "2026-12",
      change: .deleteTransaction(id: victim.id, at: Date().addingTimeInterval(60)))
    let afterDelete = await store.transactions
    let remaining = afterDelete.filter { leg in
      leg.transferID.map { pid in afterDelete.contains(where: { $0.id == pid }) } ?? false
    }
    XCTAssertTrue(remaining.isEmpty, "remote single-leg delete cascades to the partner")
    // The unrelated lone leg is untouched by the pair's tombstone.
    XCTAssertTrue(afterDelete.contains(where: { $0.id == lone.id }))
  }

  func testAccountDecodeNormalizesTaxonomy() throws {
    let decoder = JSONDecoder()
    // Cash with a subtype and an institution: decode coerces both away.
    // (Dates encode as epoch doubles under the default strategy, so the
    // fixture uses numbers, not ISO strings.)
    let cashJSON = """
      {"id":"\(UUID().uuidString)","kind":"cash","subtype":"savings",\
      "institutionName":"Bank","nickname":"Wallet","startingBalance":0,\
      "offBudget":false,"closedAt":null,"tombstone":false,\
      "updatedAt":799632000}
      """.data(using: .utf8)!
    let cash = try decoder.decode(Account.self, from: cashJSON)
    XCTAssertNil(cash.subtype)
    XCTAssertEqual(cash.institutionName, "")
    // Banking without a subtype: decode fills .other.
    let bankJSON = """
      {"id":"\(UUID().uuidString)","kind":"banking",\
      "institutionName":"Bank","nickname":"Checking","startingBalance":0,\
      "offBudget":false,"closedAt":null,"tombstone":false,\
      "updatedAt":799632000}
      """.data(using: .utf8)!
    let bank = try decoder.decode(Account.self, from: bankJSON)
    XCTAssertEqual(bank.subtype, .other)
    XCTAssertEqual(bank.institutionName, "Bank")
    // Round-trip: encode → decode preserves a valid row.
    let row = Account(kind: .banking, subtype: .checking, nickname: "C")
    let roundTripped = try decoder.decode(Account.self, from: JSONEncoder().encode(row))
    XCTAssertEqual(roundTripped, row)
  }
}
