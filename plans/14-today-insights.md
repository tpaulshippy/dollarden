# 14 — Today digest + spending insights (all free)

The glanceable layer: a welcoming Today digest and a no-paywall insights
suite (breakdown, trends, recents) computed locally from the existing
snapshot. UI + read-only queries only; no new sync, no tracking SDK.
Ships free.

Related: reads 04 (accounts), 05 (expectations), 06 (funds), 09 (query),
10 (months). Parallel with 11–13 (shared components only).
Facts verified against
`packages/loot-core/src/server/budget/envelope.ts`
(total-income/available/to-budget/leftover rollups) and the iOS hero in
`apps/ios/Sources/DollarDen/Views/MonthlyPlanView.swift`.

## 1. Actual today

- iOS opens directly into the Budget tab; no digest, no greeting, no
  cross-month view. Upstream insights live in custom reports/dashboards
  (`DbCustomReport`, `DbDashboard` types) — powerful but desktop-shaped,
  not a phone digest.

## 2. Target behavior

- Today tab: time-aware greeting, month summary card (planned income,
  assigned, spent, left-to-assign with proportional bar), top-category
  rows with share bars, attention list (overspent, unassigned funds per
  06, pending transactions per 02, unclosed rollover draft per 10), recent
  activity (5 latest transactions with jump-to-edit), all tappable into
  the relevant tab (deep links, not dead cards).
- Insights tab: month spend-down bar (cumulative spend vs pace), category
  breakdown (spent + share, income vs expense split), 6-month trend
  (planned vs spent per month from 10 snapshots), merchant leaderboard
  (top payees from 03 data with default-category chips), account
  balances over time (from 04 derived balances), all computed on-device.
- Both tabs respect hidden categories, closed accounts, and trash scope
  (alive-only by default, documented); every number links to its
  backing query (tap a bar → filtered Transactions list per 09).

## 3. Proposal (no `loot-core` fork)

SwiftUI in `apps/ios/Sources/DollarDen/Views/Today/` + `Insights/`;
pure derived selectors in `Store/Insights.swift` over snapshots — no
persistence, no envelopes.

```swift
public struct MonthDigest: Equatable {
  public var plannedIncome, assigned, spent, leftToAssign: Int
  public var topCategories: [(id: UUID, spent: Int, share: Double)]
  public var attention: [AttentionItem]  // overspent | unassignedFunds |
                                        // pendingCount | rolloverDraft
  public var recents: [BudgetTransaction]
}
public enum InsightRange { case month, last3, last6 }
```

- All math reuses envelope semantics (leftover/carryover/buffered) and
  09 queries; trend reads cached month snapshots (10) without opening
  them all (descriptor + summary cache, full snapshot only on drill-in).
- Privacy: no analytics, no export, no account aggregation beyond the
  household; insights never leave the device except through existing
  blind sync (which carries only source rows, never computed reports).

### 3.1 Sync

- None. Insights are views; freshness follows snapshot version (same rule
  as 09). No new entities, no Worker work, no cron.

### 3.2 Interop with web client

- None required (read-only). Custom reports upstream remain the
  power-tool; this lane is the phone digest, with identical underlying
  totals (shared envelope math).

## 4. Phases

1. Today digest: greeting, summary card, top categories, recents,
   attention list with deep links; empty/new-household states.
2. Breakdown + pace: spend-down vs pace bar, category breakdown with
   income/expense split, tap-through to filtered lists.
3. Trends + leaderboard: 6-month planned-vs-spent, payee leaderboard,
   balance-over-time; summary cache for instant tab switches.
4. Polish: snapshot matrix, VoiceOver (charts get data-table
   alternatives), reduced-motion (bars animate only when enabled),
   perf (digest <100ms from cache, full recompute off critical path).

## 5. Validation

- Parity: every digest/insight total equals its Budget/Transactions tab
  counterpart (property test over randomized months: digest == store
  math, no independent formulas).
- Perf: cold Today render <300ms on 10k-transaction household; cached
  <100ms; trend over 6 months without opening all snapshots.
- A11y: every chart has a labelled list equivalent; dynamic-type and
  reduced-motion passes.

## 6. Open questions

- Should insights include forecasting (scheduled autopost preview)?
  Recommend read-only schedule overlay in v2 of this lane (uses existing
  schedule machinery, no auto-post changes).
- Digest personalization (hide cards)? Recommend per-device card order in
  a follow-up, local-only until saved-views sync exists (09 phase 4).
