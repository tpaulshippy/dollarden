# 05 — Planned income (expected paychecks)

Fills data-model gap 5: Actual has no first-class “expected paycheck”
object. Income is a category flag + a monthly budgeted amount; the expected
date/amount lives separately in a schedule. The target UX is per-paycheck
line items with expected-vs-received tracking.

Related: `plans/00-cloudflare-backend.md` §§4, 7, 12 (thin shim, blind E2E,
`apps/ios/` owns UX). Facts below verified against
`packages/loot-core/src/server/budget/envelope.ts`,
`packages/loot-core/src/server/budget/actions.ts`,
`packages/docs/docs/{budgeting/index.md, budgeting/categories.md, schedules.md}`.

## 1. Actual today

- One income group, cannot be deleted
  (`packages/docs/docs/budgeting/categories.md`: “Only one income group can
  ever exist”). Paycheck = income category + `zero_budgets {month, category,
  amount}`.
- Money flow (`envelope.ts:98-209`):
  `available-funds = total-income (sum-amount of income group) + from-last-month`,
  `to-budget = available + last-month-overspent + total-budgeted − buffered`.
  `sum-amount` = received transactions; `budget` = planned. No row says
  “$10k expected on the 1st, $0 received.”
- Expected timing lives in schedules
  (`packages/docs/docs/schedules.md`): recurring rule, approximate `~` amount
  (±7.5%), `Automatically add transaction`, upcoming-length, match/link. A
  schedule posts the *actual* transaction; the plan side is just the budget
  amount.
- Deferral is `buffered`/`buffered-auto` + Actual's `Hold for next month` /
  auto-hold per income category (ours reads `Set aside for next month`)
  (`packages/docs/docs/budgeting/index.md:42-65,107-123`).

## 2. Target behavior

- Income group with dated line items (e.g. `paycheck $10,000.00`), per-item
  `Remaining`, `Add Income` affordance, progress bar.
- Paycheck detail: `Remaining` hero, `$received received of $expected`
  subtitle, `Schedule` row, notes, `Activity This Month` listing both
  actuals (e.g. `Dec 6 Work +$9,000.00`) and the plan row (e.g.
  `Dec 1 Planned This Month $10,000.00`) with a remaining footer.
- Schedule row: pay-date scheduling + month cash-flow projection +
  overspending-risk warnings. Everything here ships free.
- Budgeted / Spent / On hand lens applies to income items too.
- Missing a paycheck is visible (expected ≠ received); holding income for
  next month is explicit.

## 3. Proposal (no `loot-core` fork)

DollarDen-native overlay in `apps/ios/` + one additive blind-sync entity.
Upstream `packages/` untouched.

### 3.1 Client model (`apps/ios/Sources/DollarDen/Models.swift`)

```swift
public struct IncomeExpectation: Codable, Equatable, Identifiable {
  public let id: UUID
  public var incomeCategoryID: UUID   // category in the income group
  public var monthKey: String         // "2026-12"
  public var name: String             // "paycheck"
  public var expectedAmount: Int      // cents
  public var expectedDate: Date?      // nil = any time this month
  public var scheduleID: UUID?        // link to schedule, if created from one
  public var heldForNextMonth: Bool   // maps to buffered/hold semantics
  public var tombstone: Bool          // soft delete, syncs as deleted flag
}
```

Derived, never stored: `receivedAmount` = sum of month transactions in the
linked income category (reuse existing `sum-amount` semantics);
`remaining = expected − received`.

### 3.2 Sync

- New envelope `entity: "income-expectation"`, plaintext
  `{ monthKey, expectation }`, stable `id` per expectation, LWW on
  `updatedAt`, `deleted` flag for tombstones. Reuses the `e2e_envelopes`
  `(household_hash, id)` key and `SyncEngine` version-map/chunk/deferred
  machinery — no `api/` D1 change (server stays blind).
- Outbox gains `createIncomeExpectation / updateIncomeExpectation /
  deleteIncomeExpectation` cases alongside existing `income/plan/cover/
  transaction`. Envelope cap and 500/batch limits unchanged.

### 3.3 UX (`apps/ios/` Budget tab)

- Income group renders expectations as line items with per-item
  `planned / received / remaining` + progress; `Add Income` creates an
  expectation (name + amount + optional date), not just a scalar bump.
- `plannedIncome: Int` becomes derived (`sum(expectedAmount)`) once any
  expectation exists; keep scalar path for legacy months with no items.
- Spent lens shows received; Remaining lens shows `expected − received`.
- Hold toggle per item sets `heldForNextMonth` (excluded from this month’s
  `to-budget`, included next month — mirrors upstream `buffered`).
- Paycheck detail shows the expectation + `Schedule` row + notes + activity
  (actuals and plan row) with a remaining footer — all free.
- Schedule linkage ships free: expected date drives pay-date scheduling,
  month cash-flow projection, and overspending-risk warnings.

### 3.4 Interop with web client

- Expectations project down to primitives the web client already understands:
  linked income-category `budget.amount` = `expectedAmount`, optional
  schedule for the date. Web shows correct totals; per-paycheck rows are an
  iOS enhancement until/unless proposed upstream.
- Upstream proposal (separate, optional): `expected_income` table or
  schedule↔budget link row. Not required to ship DollarDen parity.

## 4. Phases

1. Model + store: `IncomeExpectation`, CRUD in `BudgetStore`, snapshot
   migration (months with scalar income get one synthesized “paycheck”
   expectation so math is unchanged), unit tests for derived sums.
2. Sync: outbox cases + `income-expectation` envelopes + version-map apply +
   tombstone handling + `syncNowV2` round-trip tests.
3. UI: income line items, `Add Income` sheet, set-aside toggle, Budgeted/Spent/
   On hand lens for income, paycheck detail (activity + remaining footer).
4. Schedule linkage + cash-flow projection + overspending-risk warnings,
   all free: expected date drives pay-date scheduling and the month
   projection. Reuses existing schedule machinery (recurring rule,
   auto-post, match/link).
5. Web-parity check: open an iOS-planned month in the web client, confirm
   totals/buffers match; document divergences in this file.

## 5. Validation

- `yarn workspace` iOS tests: derived `received/remaining`, hold math,
  legacy-month migration, LWW + delete replay, cross-month deferral.
- Manual: two devices, airplane-mode edits to the same paycheck, reordering
  and deletes; confirm no lost updates and web totals agree.
- Free-tier: expectations ride existing envelope pages — no new endpoints,
  no extra cron, no D1 migration.

## 6. Decisions (locked)

- An expectation links to its schedule from the start (`scheduleID`);
  auto-post on payday reuses the existing schedule machinery.
- Holding is per-item (composes to whole-month).
