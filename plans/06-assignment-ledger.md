# 06 — Funds + Assign Funds + Account Balancer

Fills data-model gap 6: Actual records assignment *amounts* but not
assignment *intent*, and never answers whether bank balances back the
envelopes. The target flow has three parts: a fund flag on a budget item
(savings with a target and rollover), a fund→account location map, and a
per-account balancer that reconciles the two. An audit log remains useful
but is phase 4 — the balancer does not read it.

Related: `plans/00-cloudflare-backend.md` §§4, 7 (client-heavy, blind E2E).
Facts verified against
`packages/loot-core/src/server/budget/actions.ts:643-701,852-903`,
`packages/loot-core/src/server/budget/envelope.ts:193-209`,
`packages/docs/docs/{budgeting/index.md, accounts/reconciliation.md}`.

## 1. Actual today

- `to-budget = available-funds + last-month-overspent + total-budgeted −
  buffered-selected` (`envelope.ts:193-209`). Covering = `setBudget(from,
  −X)` + `setBudget(to, +X)` in one `batchMessages`
  (`actions.ts:676-692`), clamped to the covering category’s leftover.
- Rollover exists per category (`carryover` flag) and targets exist via
  `goal_def`/`long_goal` + templates — but there is **no explicit `isFund`
  flag**, no Current-vs-Target fund UI, and no per-category due date or
  favorite marker.
- Only assignment history is `addMovementNotes` (`actions.ts:852-903`):
  appends `- Reassigned $X from A → B on March 04` to
  `notes.id = budget-YYYY-MM`. No id, actor, device, or reversal link.
- Reconciliation (`accounts/reconciliation.md`) checks bank-vs-ledger
  (cleared/uncleared, lock), never bank-vs-budget. Actual assumes the
  on-budget account total *is* available-funds by definition — there is no
  per-envelope location.

## 2. Target behavior

1. **Budget-item detail**: header with `Remaining` and `spent of planned`,
   rows for `Schedule`, `Due Date`, `Fund`, `Favorite` toggle, notes, and
   `Activity This Month`.
2. **Fund explainer** (on tapping Fund): funds are for saving toward
   expenses; leftover carries month-to-month. Canonical example: a bill due
   in three months, plan $100/mo, have $300 by then. CTA to make the item
   a fund.
3. **Fund Details**: `Current Balance` (total in the fund now) + `Target
   Amount` (total to save), an explainer link, and `Save`.
4. **Assign Funds to** (account header with balance): multi-select
   checkboxes + `Select All` over the fund list. `Save` disabled until ≥1
   selected.
5. **Account Balancer**: step banner `N funds left to assign` (“each fund
   should represent real money saved in bank accounts — assign each fund
   to the account where it’s located!”, naming the unassigned funds).
   Per-account card with `Difference` (`account.balance − assigned funds`,
   with copy for over- vs under-assignment), `Total Funds Balance`
   breakdown with per-fund rows, and an `Assign Funds` link back to (4).

Equivalence rule the balancer enforces, per account:

```
difference[acct] = acct.balance − Σ fundBalance(f) for f assigned to acct
unassigned       = funds with no account mapping   // step-1 worklist
```

## 3. Proposal (no `loot-core` fork)

DollarDen-native overlay in `apps/ios/` + two additive blind-sync entities.
Upstream `packages/` untouched; web client keeps working (it sees amounts,
not the fund/map overlay).

### 3.1 Part A — Fund attributes on a budget item

```swift
public struct FundState: Codable, Equatable, Identifiable {
  public let id: UUID            // = BudgetCategory.id
  public var isFund: Bool        // false = ordinary envelope
  public var targetAmount: Int?  // cents; nil = no target
  public var dueDate: Date?      // mirrors Due Date row
  public var isFavorite: Bool    // mirrors Favorite toggle
  public var tombstone: Bool
}
```

- `Current Balance` is derived (category leftover incl. rollover), never
  stored. `Target Amount` is the only new money value; it maps to upstream
  `goal_def` semantics when projecting down for the web client.
- Making an item a fund sets `isFund = true` (+ optional target/due date);
  unmaking keeps history, hides it from Assign Funds. Carryover is forced on
  while `isFund` (matches “leftover carries month-to-month”).
- Schedule and Due Date rows ship in v1; Due Date starts as a plain date,
  schedule linkage follows the same machinery as plan 05.

### 3.2 Part B — Fund→account assignment map

```swift
public struct FundAssignment: Codable, Equatable, Identifiable {
  public let id: UUID            // = FundState.id (1:1, one account per fund)
  public var accountID: UUID     // manual or synced account
  public var updatedAt: Date
  public var tombstone: Bool     // unassign = tombstoned mapping
}
```

- One fund → at most one account; one account → many funds (matches
  multi-select UI: picking funds under an account header writes one mapping
  row per checked fund).
- `Select All` checks every unassigned fund; saving writes mappings
  atomically (single snapshot write, like existing `applyRemoteBatch`).
- Unassigning (uncheck + save, or remove in balancer) tombstones the row;
  the fund returns to the step-1 worklist.

### 3.3 Part C — Account Balancer (derived view, no new server state)

Per account, computed client-side from snapshot + map:

```
assignedBalance[acct] = Σ fundBalance(f), f mapped to acct
difference[acct]      = acct.balance − assignedBalance[acct]
```

- Header banner = step `N funds left to assign` while `unassigned` non-empty,
  naming the funds.
- Account card shows `Difference` with directional copy (account holds more
  than assigned funds / funds over-assigned).
- `Total Funds Balance` breakdown lists assigned funds with per-row actions
  (unassign / jump to fund).
- `Difference == 0` everywhere + empty worklist = balanced (success state to
  design in UI lane).

### 3.4 Sync

- Two envelope entities: `entity: "fund"` and `entity: "fund-assignment"`,
  one envelope per state row, LWW on `(household_hash, id)`,
  `deleted` = tombstone. Reuses `e2e_envelopes` key + `SyncEngine`
  version-map/chunk/deferred machinery — no `api/` D1 change.
- Outbox gains `setFundState / assignFund / unassignFund`. `applyRemote`
  upserts by id (newer `updatedAt` wins); unknown ids append, known ids
  compare versions. Fund balances themselves need no envelopes — they ride
  existing budget/transaction sync; only the flag/target/date and the map
  sync here.

### 3.5 Interop with web client

- Downward-compatible: fund flags/targets project to `carryover = true` +
  `goal_def` amount where the web understands them; the map is iOS-only
  until/unless proposed upstream. Web totals never change because of this
  plan (no amount mutation here — that stays in cover/transfer paths).
- Upstream proposal (separate, optional): `is_fund` + `target` columns and
  a `fund_assignments` table. Not required for DollarDen parity.

## 4. Phases

1. Fund attributes: `FundState` model, Fund explainer + Fund Details sheets,
   force-carryover while flagged, unit tests (flag/target/due-date,
   legacy-month default `isFund = false`).
2. Assignment map: `FundAssignment` store, Assign Funds multi-select
   (Select All, per-account header, disabled-Save-until-selection),
   unassign flow, unit tests (1:1 invariant, atomic save, tombstone → worklist).
3. Balancer: per-account Difference cards, unassigned worklist banner naming
   funds, Total Funds Balance breakdown, balanced success state.
4. Audit (optional): append-only assignment/movement event log for history
   (reversals as new events). Explicitly *not* read by the balancer.

## 5. Validation

- Invariants: every fund counted 0× (unassigned worklist) or 1× (exactly one
  account card); Σ assigned + unassigned = Σ fund balances; property test
  with randomized assign/unassign sequences.
- Two devices offline assigning the same fund to different accounts → LWW by
  `updatedAt`, loser’s fund lands deterministically, no duplication across
  two account cards; add a conflict test (same id, newer wins, single owner).
- Web check: fund-flagged month opened in web shows identical `to-budget`
  and balances (flags/map invisible there, amounts unchanged).
- Free-tier: both entities ride existing envelope pages; map/flag lists are
  client-paginated; no new endpoints, cron, or D1 migration.

## 6. Open questions

- Should a fund target block overspend elsewhere (hard) or just display
  progress (soft)? Recommend soft — Actual’s envelope math stays
  authoritative.
- Cap history/balancer lists? Map is tiny (one row per fund); no cap needed,
  but confirm at review.
