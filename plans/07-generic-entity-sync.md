# 07 — Generic blind-entity sync engine

Converges the one-off `outbox` transaction pipe into a generic envelope
transport so plans 01–06 (and all future entities) ride one tested path.
No UI. Ships free.

Related: `plans/00-cloudflare-backend.md` §§4, 7 (thin shim, blind E2E);
consumed by 08–10, read-only by 11–14.
Facts verified against
`apps/ios/Sources/DollarDen/Store/BudgetStore.swift:1-60`
(single-month snapshot + outbox FIFO) and
`apps/ios/Sources/DollarDen/Sync/SyncEngine.swift`
(seal/open, version-map, chunked PUT, rowid + ISO cursors, deferred files).

## 1. Actual today

- `BudgetStore` owns one `budget-<monthKey>.json` snapshot + one
  `outbox.json` FIFO of `OutboxChange` (`income/plan/cover/transaction`).
- `SyncEngine.sealPendingEnvelopes` seals `{monthKey, change}` per change
  with a per-envelope stable id; `applyRemoteEnvelopes` dedupes by
  `applied[id] = updatedAt`, routes off-month payloads to
  `deferred-<monthKey>.json`, applies current-month as one batch.
- Push chunks to the 500/batch Worker cap; pull pages `limit 500` while
  `hasMore`, advancing ISO `since` + rowid `afterSeq` cursors only after a
  clean apply. Bad envelopes skip + warn, never abort the page.
- Each new entity (payee, account, expectation, fund) currently needs
  bespoke seal/apply branches — linear copy-paste cost per plan.

## 2. Target behavior

- One `EntityEnvelope<Entity>` path: `seal(entity) / apply(entities)` with
  `entity: String` (`transaction`, `payee`, `payee-alias`, `account`,
  `income-expectation`, `fund`, `fund-assignment`), stable `id` per row,
  LWW on `updatedAt`, `deleted` tombstone flag.
- Outbox becomes `OutboxEntry { id, monthKey?, entity, change }` — month
  scope optional (payees/accounts are household-scoped, transactions and
  expectations are month-scoped). FIFO preserved per entity, global order
  preserved for replay.
- Back-compat: v1 `outbox` payloads decode into the generic path; old
  clients ignore unknown entities but preserve them (round-trip intact).
- Free-tier budget: full sync of a 5k-transaction household in ≤10 pages,
  push retries reuse stable ids (no dupes), empty diff short-circuits
  before any crypto.

## 3. Proposal (no `loot-core` fork)

Generic store in `apps/ios/Sources/DollarDen/Sync/`; `BudgetStore` keeps
snapshot layout, delegates envelope mechanics.

```swift
public struct OutboxEntry: Codable, Equatable, Identifiable {
  public let id: UUID             // stable envelope id, assigned at append
  public var entity: String       // "transaction" | "payee" | ...
  public var monthKey: String?    // nil = household-scoped
  public var change: OutboxChange  // extended enum, one case per mutation
  public var updatedAt: Date
}
```

- `SyncEngine.seal(entries:key:) -> [E2EEnvelope]` and
  `apply(envelopes:stores:)` replace per-entity branches. Per-entity
  appliers register as `(entity, monthKey, change) -> Bool` closures owned
  by their stores — the engine owns cursors, chunking, version-map caps
  (2000 ids), deferred caps (500/month), skip-and-warn.
- `OutboxChange` grows monotonically (new cases in 01–06 + 08); the enum
  stays `Codable` with missing-key defaults so old snapshots load.
- No `api/` D1 change: entities ride existing `e2e_envelopes
  (household_hash, id)` LWW key. Worker envelope-size and batch caps
  unchanged.

### 3.1 Sync

- Push: chunk ≤500, ack stored ids per batch, prefix-contiguous removal
  (stop at first unacked entry — preserves FIFO across retries).
- Pull: `GET since/afterSeq limit 500` loop, one batch write per page per
  store, cursors advance only post-apply, `lastSeq 0`/empty page never
  clobbers a durable rowid cursor.
- Tombstones: `deleted=true` envelope upserts the row as tombstoned;
  appliers hide tombstones from live views but keep ids in the version-map
  so re-delivery never resurrects.

### 3.2 Interop with web client

- Opaque to the Worker and invisible to the web client (unknown JSON keys
  ignored). Shared-month totals verified unchanged in each consuming plan.
- Upstream proposal (separate, optional): none required; the generic path
  projects onto upstream tables 1:1 if ever proposed.

## 4. Phases

1. Generic outbox + registry: `OutboxEntry`, applier registry, v1-compat
   decode (old `income/plan/cover/transaction` entries map in), unit tests
   (FIFO, stable-id retry, unknown-entity preserve).
2. Generic seal/apply: chunking, version-map, deferred routing, skip-warn,
   tombstone handling; port the transaction path onto it with zero behavior
   change; convergence tests (clear vs delete vs restore races).
3. Back-compat + perf harness: new→old→new round-trips, 5k-envelope
   page/throughput test, empty-diff fast path, free-tier request accounting
   (envelopes per sync logged, no new endpoints).
4. Consumer cutover support: thin adapters for 01–06 entities so those
   lanes land as applier registrations + enum cases only.

## 5. Validation

- Property: seal→open→apply is idempotent under duplication, reorder, and
  interleave (fuzz envelope subsets, assert single converged snapshot).
- Retry storm: kill mid-push repeatedly, assert no dupe transactions and
  prefix-contiguous outbox drain.
- Tombstone: delete→restore→delete converges; re-delivered deletes never
  resurrect after restore-wins.
- Perf: 5k-envelope household syncs in ≤10 pull pages on a throttled
  connection; CPU off main thread (crypto/file helpers stay nonisolated).

## 6. Open questions

- Version-map cap 2000: raise per-entity or global? Recommend global with
  per-entity LRU if eviction pressure appears in telemetry.
- Should household-scoped entities bypass deferred files entirely?
  Recommend yes — deferred is month routing only.
