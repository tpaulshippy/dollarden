# 11 — Budget tab (plan, track, cover)

The monthly planning surface: month navigation, Planned/Spent/Remaining
lens, group and category management, income line items, fund rows, and
inline cover flow. UI only over the 01–10 stores; no new sync. Ships free.

Related: `plans/00-cloudflare-backend.md` §12 (zero-based UX);
consumes 05 (income expectations), 06 (funds), 07 (envelopes), 08 (cover),
10 (month navigation). Parallel with 12–14 (shared components only).
Facts verified against
`apps/ios/Sources/DollarDen/Views/MonthlyPlanView.swift`
(hero banner, summary card, paycheck row, overspent card, collapsible
groups, edit sheets) and
`packages/docs/docs/budgeting/index.md` (assign-every-dollar semantics).

## 1. Actual today

- Single-month `BudgetHomeView`: Left-to-Budget hero, Planned/Spent/
  Remaining summary, paycheck row, overspent card with Move-money sheet,
  collapsible group cards, per-category planned pill + progress.
  No month switcher, no group/category CRUD (empty plan defers to web),
  no lens toggle, no per-paycheck rows.

## 2. Target behavior

- Header: month title with dropdown switcher (jump to any created month,
  create-next-month draft entry), reorder affordance, `+` menu (add
  group, add category, add income).
- Persistent hero: amount left to assign, always visible, with empty,
  fully-assigned, and over-assigned states and one-tap guidance.
- Lens toggle: Planned (editing goals), Spent (actuals + ring), Remaining
  (leftover math + blue progress) — one list, three readings, hero pinned
  across all three.
- Group cards: header total + disclose, line items with per-item progress,
  inline add affordance per group; income group renders expectation rows
  (05) with received-vs-expected + hold toggle; fund items (06) render
  Current-vs-Target + due-date chip.
- Category rows: planned pill (tap to edit), spent/remaining caption with
  overspend red, cover entry point, swipe actions (rename, hide, delete),
  drag to reorder within and across groups.
- Budget-item detail sheet: Remaining hero, spent-of-planned, Schedule
  row, Due Date row, Fund toggle + Fund Details (target/due), Favorite
  toggle, notes, Activity This Month (actuals + plan rows) with footer.

## 3. Proposal (no `loot-core` fork)

SwiftUI in `apps/ios/Sources/DollarDen/Views/Budget/`; stores injected,
previews over fixtures (no live sync in previews).

- Components: `MonthSwitcher`, `LeftToAssignHero`, `LensToggle`,
  `GroupCard`, `CategoryRow`, `IncomeRow` (05), `FundRow` (06),
  `EditPlannedSheet`, `EditIncomeSheet`, `MoveMoneySheet`,
  `BudgetItemDetailSheet`, `AddGroupSheet`, `AddCategorySheet`.
  Shared `MoneyField` (locale-aware cents parser) and `ProgressBar`.
- State: lens + collapsed groups + switcher selection are view-local;
  all amounts derive from stores (never cached in view state).
- Accessibility: full VoiceOver labels per row (name, spent, remaining),
  Dynamic Type to AX3, decimal-pad with locale fallback, haptic on cover.

### 3.1 Sync

- None new. All mutations reuse 07/08 outbox cases; the tab shows pending
  sync state (outbox depth) but never blocks editing on it.

### 3.2 Interop with web client

- Read/write parity: every edit in this tab projects onto upstream
  budget amounts (verified in 05/06 web checks); no iOS-only amount math.

## 4. Phases

1. Header + hero + lens: switcher (10), hero states, lens toggle with
   ring/progress variants; snapshot tests (3 lenses × 3 hero states).
2. Groups/categories CRUD: add/rename/hide/delete/reorder with undo,
   empty-plan onboarding, overspend card + Move-money flow; unit tests
   for reorder persistence.
3. Income + fund rows: expectation rows (05) with hold, fund rows (06)
   with target/due chips, detail sheet with activity + footer.
4. Polish: swipe actions, drag reorder, haptics, VoiceOver audit,
   performance (60fps scroll on 200-category months).

## 5. Validation

- Interaction: create→plan→spend→cover→rollover end-to-end on device
  with airplane-mode interludes, assert hero reaches zero and stays there
  after sync.
- Visual: snapshot matrix (light/dark × 3 lenses × empty/assigned/over).
- A11y: VoiceOver pass on rows/sheets, Dynamic Type AX3 no-clipping audit.

## 6. Open questions

- Should hiding a category require zero balance? Recommend warn-but-allow
  (matches upstream hidden semantics), confirm in review.
- Does the lens toggle persist per month or globally? Recommend global
  default Planned, per-month memory after first switch.
