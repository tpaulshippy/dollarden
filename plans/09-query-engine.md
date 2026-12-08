# 09 — Local query engine (search, filter, sort, bulk select)

One in-memory query path for every list screen: instant full-text search,
composable filters, stable sorts, and bulk selection — all offline, no
server index (the server stays blind). API/store only, no UI. Ships free.

Related: `plans/00-cloudflare-backend.md` §§4, 7 (client-heavy, no server
search); reads 01 (check number), 02 (cleared/trash), 03 (payees), 04
(accounts); feeds the Transactions/Budget/Accounts UI lanes.
Facts verified against
`apps/ios/Sources/DollarDen/Views/TransactionsView.swift`
(day-grouped list, no search/filter/sort) and
`packages/loot-core/src/server/aql/schema/index.ts:230-437`
(live-view + mapping-applied ordering precedent).

## 1. Actual today

- iOS list is `group-by-day, sort date desc` with a linear scan; no query
  abstraction. Search, payee/category/account filters, cleared scoping,
  and bulk ops do not exist.
- Upstream precedent: `v_transactions` views filter `tombstone=0`, null
  dead FKs, and order by `date desc, starting_balance, sort_order, id` —
  deterministic and mapping-aware. That logic lives in SQL; DollarDen
  needs the equivalent over JSON snapshots.

## 2. Target behavior

- Query: `text + filters + sort + scope` returns sections in <16ms for
  10k transactions on an iPhone 12 (no spinner, type-as-you-find).
- Text matches payee display name, raw import name, notes, check number,
  and amount strings (`10`, `10.00`, `$10`) — case/diacritic-insensitive.
  Check numbers match EXACTLY (`000123` and `123` are distinct, plan 01 §6
  locked). Amount strings normalize through the shared cents parser
  (plan 09 §6 locked), so `10,00` / `1.000` match €10.00 under de-DE.
- Filters compose: accounts (multi), categories/groups (multi, incl.
  unassigned), payees (multi, incl. favorites shortcut), cleared
  (all/cleared/pending), date presets (this month, last 30/90d, custom
  range), amount range, has-note/has-check/split/transfer-only.
- Scopes: `alive` (default), `trash`, `pending-only`. Sorts: date desc/asc,
  amount desc/asc, payee A–Z. Sections: day (with per-day totals), payee,
  category, account — one grouping API for all screens.
- Bulk: selection set survives filter changes; bulk delete/restore/clear/
  recategorize/reassign-account as single atomic store writes.

## 3. Proposal (no `loot-core` fork)

Pure-Swift value layer in `apps/ios/Sources/DollarDen/Store/` over the
existing snapshot; no persistence change, no envelope change.

```swift
public struct TransactionQuery: Equatable {
  public var text: String
  public var accountIDs: Set<UUID>?
  public var categoryIDs: Set<UUID>?   // nil member = unassigned
  public var payeeIDs: Set<UUID>?
  public var cleared: ClearedFilter    // all | cleared | pending
  public var scope: QueryScope         // alive | trash | pendingOnly
  public var dateRange: DateRange?
  public var amountRange: ClosedRange<Int>?
  public var flags: QueryFlags         // hasNote, hasCheck, isSplit, isTransfer
  public var sort: TransactionSort
  public var groupBy: TransactionGrouping
}
```

- Tokenized in-memory index rebuilt on snapshot apply (payee/notes/check
  tokens + normalized amount strings), incremental per batch — never a
  full rescan per keystroke.
- Filtering is a pure function `(snapshot, query) -> [Section]` so UI
  lanes and insights reuse it; bulk ops resolve to the 08 store APIs
  (`deleteTransaction`, `updateTransaction`, `setSplits`) in one batch.
- Tombstones and mapping-forwarding (03 payee merges) applied before
  filtering — deleted/merged rows never leak into `alive` results.

### 3.1 Sync

- No new envelopes. Query correctness under sync is a freshness rule:
  index version tracks the snapshot version; a page apply bumps the
  version and the index rebuilds incrementally before the next query.
- Saved filters sync later as household-scoped entities (out of scope —
  this lane is local-only queries, no new sync surface).

### 3.2 Interop with web client

- None required: queries never mutate amounts, only views. Bulk edits go
  through 08 paths, which already project onto upstream rows.

## 4. Phases

1. Core: text index (payee/raw/notes/check/amount), alive/trash/pending
   scopes, day sections with totals, date-desc sort; perf harness (10k
   rows, <16ms p95 keystroke).
2. Filters + grouping: account/category/payee/cleared/date/amount/flag
   composition, payee/category/account sections, empty-state reasons
   (which filter excluded everything — feeds UI copy).
3. Bulk: stable selection across requeries, atomic bulk
   delete/restore/clear/recategorize/reassign, undo via single inverse
   batch.
4. Saved views (follow-up): pinned filter presets per device; sync as
   household entity only after this lane validates local behavior.

## 5. Validation

- Equivalence: every query result equals the naive linear-scan result
  (fuzz queries × snapshots, assert identical id sets + order).
- Perf: 10k-transaction fixture, 100 sampled keystrokes, p95 <16ms on
  device; index rebuild after a 500-envelope page <100ms.
- Selection stability: apply a sync page mid-selection, assert selected
  ids persist and bulk actions apply to the intended set.

## 6. Decisions (locked)

- Amount-text match normalizes locale decimal separators through the
  existing cents parser.
- Recent searches persist per device, local-only, cap 10.
