# 10 — Multi-month history, rollover, and month navigation

Promotes the store from single-month to household ledger: every month
addressable, rollover explicit, closed months immutable, offline-first.
API/store only, no UI. Ships free.

Related: `plans/00-cloudflare-backend.md` §§4, 7; builds on 02 (trash is
per-transaction, not per-month), 05 (expectations are month-keyed), 07
(deferred routing); feeds the Budget UI month switcher.
Facts verified against
`apps/ios/Sources/DollarDen/Store/BudgetStore.swift:24-31`
(one `budget-<monthKey>.json` file per month, single-month in memory) and
`packages/loot-core/src/server/budget/actions.ts:62-69`
(`YYYYMM` month ids, `budget-<month>` note convention) plus
`packages/loot-core/src/server/budget/envelope.ts`
(leftover/carryover/buffered semantics).

## 1. Actual today

- iOS holds one `BudgetMonth` + its transactions; the visible month follows
  the clock with auto-rebuild on scene-active. Prior months are files on
  disk but unreachable; future months do not exist until the clock arrives.
  Cross-month remote payloads park in `deferred-<monthKey>.json` and replay
  on open.
- Upstream reference: months are `YYYYMM` ints with `createdMonths` set,
  `created_budgets` ledger, per-category `carryover`, and `buffered` hold;
  range derives from earliest transaction → current + 12 months ahead.

## 2. Target behavior

- Any month since household genesis opens instantly (LRU-cached snapshots,
  current + neighbors warm); swipe or jump between months with no reload
  spinner for cached months.
- Rollover is an explicit, reviewable event: new month inherits groups,
  planned amounts, fund flags, and expectations as drafts; carryover and
  holds apply per the envelope rules; the user confirms or adjusts before
  the month goes live.
- Closed months are immutable (edits require reopen); deleted months are
  never fabricated — empty months show the empty-plan state, not zeros.
- Cross-device month creation converges: two devices opening the same new
  month offline produce one month, not divergent duplicates.

## 3. Proposal (no `loot-core` fork)

`BudgetStore` becomes a month coordinator over per-month snapshots;
month files stay `budget-<monthKey>.json`, outbox stays account-wide.

```swift
public struct MonthDescriptor: Codable, Equatable {
  public var monthKey: String      // "2026-12"
  public var state: MonthState     // draft | open | closed
  public var createdAt: Date
  public var closedAt: Date?
  public var rolloverFrom: String?  // source monthKey, if rolled
}
```

- `MonthStore` (new, `apps/ios`): descriptor list + LRU snapshot cache
  (cap ~6 months in memory), `open(monthKey)` replays that month's
  deferred queue on first open, `createNextMonth(from:)` clones structure
  (never transactions) as `draft`, `close(monthKey)` freezes edits.
- Carryover/hold: per-category `carryover` flag (forced on for funds per
  06) + per-expectation `heldForNextMonth` (05) applied at rollover into
  the draft's opening balances; draft shows a rollover preview (carried
  amounts by category) before confirm.
- Month-scoped envelopes keep working: 07 deferred routing already parks
  off-month payloads; this lane adds per-month version-maps so pages for
  month A never block month B.

### 3.1 Sync

- New envelope `entity: "month"` for descriptors (state transitions are
  LWW; `closed` wins over `open` on ties — closes are never lost).
- Budget/transaction/expectation envelopes unchanged; deferred replay
  becomes per-month and idempotent (replay twice = same snapshot).
- Month creation race: deterministic `rolloverFrom` + idempotent draft
  creation — second creator's draft converges to the first's descriptor,
  structure diffs merge by category id, never duplicate groups.

### 3.2 Interop with web client

- Descriptors project onto upstream `created_budgets` / `zero_budgets`
  month presence; `closed` maps to convention (no upstream close state —
  document as iOS-only guard, amounts still match when reopened).
- Web check per release: open three consecutive months in the web client,
  assert per-category planned/spent/leftover parity incl. carryover.

## 4. Phases

1. Coordinator: descriptor list, LRU cache, `open` with deferred replay,
   unit tests (open cold/warm, missing month, corrupt-file move-aside).
2. Rollover: draft creation (clone structure, zero actuals), carryover +
   hold preview, confirm/publish, tests (funds force-carryover, holds move
   to next month's available).
3. Close/reopen: immutable closed months (store rejects edits with typed
   error), reopen audit (who/when), close-vs-edit race tests.
4. Cross-month sync: per-month version-maps, parallel page application,
   creation-race convergence, offline-month-then-sync replay tests.

## 5. Validation

- Round-trip: create → roll → close → reopen across two offline devices,
  assert one descriptor, identical structures, no duplicated groups.
- Invariant: Σ all months' spent == Σ all transactions; carryover chains
  never double-count (fuzz rollovers with random holds).
- Perf: cold open of a 12-month household <500ms to interactive current
  month; neighbor prefetch off the critical path.

## 6. Open questions

- Auto-create next month's draft how early? Recommend on first navigation
  past month-end + background prefetch 7 days before, never silently
  without the rollover preview.
- Should closed months hide from the switcher or show locked? Recommend
  show locked (history stays discoverable).
