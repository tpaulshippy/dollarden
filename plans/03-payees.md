# 03 — Payees (canonical merchants/sources)

Fills data-model gap 3: the iOS transaction stores a raw payee string, so
“Target Debit Crd…” and “Target” are different payees, history can’t
autocomplete, and there is no per-payee default category, favorite, or
merge. Income sources have the same problem under a different label.

Related: `plans/00-cloudflare-backend.md` §§4, 7 (thin shim, blind E2E).
Facts verified against
`packages/loot-core/src/server/db/types/index.ts:132-141` (`DbPayee` +
`DbPayeeMapping` merge forwarding), `packages/loot-core/src/server/db`
(payee mapping applied in transaction views), and
`packages/docs/docs/transactions/payees.md` (import-name rules exact /
contains, default category, favorites, merge, transfer payees).

## 1. Actual today

- `payees {id, name, favorite, learn_categories, tombstone}` plus
  `payee_mapping {id → targetId}` so deleted/merged payees forward history.
- Imports create payees from raw bank names, then ordered rules (exact or
  contains) resolve them to canonical payees; a matched payee can auto-fill
  its default category. Merge reassigns transactions and tombstones the
  loser while mapping preserves its history. Transfer pseudo-payees
  (`transfer_acct`) reuse the same machinery.

## 2. Target behavior

- Typed payee list with autocomplete when entering a transaction (favorites
  first), instead of free-typing a new string every time.
- Raw import/entry names resolve to canonical payees (exact match first,
  then contains rules); the raw text is retained for audit.
- Per-payee default category and favorite flag; merging duplicates
  reassigns history without loss. Income sources use the same list.

## 3. Proposal (no `loot-core` fork)

Promote payee from string to entity in `apps/ios/`; transactions reference
by id with cached display text for back-compat.

```swift
public struct Payee: Codable, Equatable, Identifiable {
  public let id: UUID
  public var name: String                 // canonical display name
  public var favorite: Bool
  public var defaultCategoryID: UUID?     // auto-fill on entry
  public var tombstone: Bool              // merged/deleted
}

public struct PayeeAlias: Codable, Equatable, Identifiable {
  public let id: UUID
  public var payeeID: UUID                // canonical target
  public var pattern: String              // raw text or substring
  public var match: AliasMatch            // exact | contains
  public var position: Int                // evaluation order
}

// Addition to BudgetTransaction
public var payeeID: UUID?                 // canonical payee
public var payeeName: String              // cached display (offline-safe)
public var importedName: String?          // raw text before resolution
```

- Entry flow: type → autocomplete (favorites, then recency) → pick existing
  (fills default category) or create new (also records an exact alias for
  the typed text). Import flow: raw name → exact alias → contains aliases
  in `position` order → else create payee + exact alias.
- Merge: reassignment = update transactions’ `payeeID`; loser tombstoned;
  loser aliases repoint to the winner (same forwarding idea as upstream
  `payee_mapping`, but as data, not a separate table).
- Back-compat: old payloads carry only a name string → synthesize a payee
  row on apply (case-insensitive first-seen-wins), set both `payeeID` and
  `payeeName`. Display never blocks on the payee table (`payeeName` cache).

### 3.1 Sync

- Two envelope entities: `payee` and `payee-alias`, LWW on
  `(household_hash, id)`. Transaction `payeeID` rides the transaction
  envelope (nil-safe for old clients, which keep showing `payeeName`).
- Merge race (both devices merge overlapping sets offline): alias repoints
  are idempotent; transaction reassignments converge per-transaction LWW.
  No `api/` D1 change.

### 3.2 Interop with web client

- Downward-compatible: transactions still carry a display name, so the web
  register renders correctly; canonicalization is iOS-side until/unless
  proposed upstream.
- Upstream proposal (separate, optional): reuse of `payees` /
  `payee_mapping` tables as-is — the iOS model is deliberately shaped to
  project onto them 1:1 later.

## 4. Phases

1. Model + store: `Payee` + alias table, autocomplete query, favorite +
   default-category fill, snapshot migration (distinct strings → rows),
   unit tests (resolution order, case-insensitivity).
2. Merge: reassign + tombstone + alias repoint, convergence tests,
   undo via un-tombstone (history intact).
3. Sync: `payee` / `payee-alias` envelopes, old-string synthesis on apply,
   round-trip + race tests.
4. Rules UI (later): ordered alias editor (reorder, exact-vs-contains);
   v1 auto-manages aliases without user editing.

## 5. Validation

- Property: resolution is deterministic for any alias set (ordered
  evaluation, exact-before-contains); fuzz alias insertions, assert single
  winner.
- Import idempotence: re-importing the same raw names creates no duplicate
  payees and reassigns no transactions.
- Web check: canonical names render in the web register; totals unchanged
  by payee edits (payees never move amounts).

## 6. Open questions

- Transfer pseudo-payees: deferred to a transfers lane (needs paired
  transactions first).
- Should aliases be shared per-household or per-device-learned? Recommend
  shared (they sync as entities); personal tuning later.
