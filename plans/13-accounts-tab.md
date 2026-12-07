# 13 — Accounts tab (manual accounts + balancer)

New tab owning money locations: manual account list, guided add flow,
account detail, close/reopen/delete, and the fund-to-account balancer.
UI only over the 04 + 06 stores; no new sync. Ships free.

Related: consumes 04 (accounts), 06 (funds + map + balancer math), 07
(envelopes), 09 (per-account transaction filtering). Parallel with
11/12/14.
Facts verified against
`packages/docs/docs/accounts/index.md` (Name + Off budget + Balance
create; close-transfers-balance + reopenable; delete separate) and
`packages/loot-core/src/server/db/types/index.ts:8-48`.

## 1. Actual today

- No Accounts tab, no account entity in iOS. Transactions carry no
  account link; balances are not computed anywhere.

## 2. Target behavior

- List: per-account cards with icon, nickname, manual badge, current
  balance (derived), closed section collapsed by default, unassigned-fund
  banner while the balancer worklist is non-empty.
- Add flow: kind picker (Banking | Cash) with forgiving scope note, then
  details (banking subtype radio: Checking | Savings | Money Market |
  Other; institution name; nickname with examples; starting balance with
  explicit $0 default). Disabled-Next/Add until valid, inline guidance.
- Detail: balance header, fund assignment section, recent transactions
  (filterable to the account via 09), edit nickname/institution, close
  (requires zero balance or a receiving-account transfer), reopen, delete
  (explicit, zero-balance only).
- Balancer: `N funds left to assign` banner naming unassigned funds;
  per-account Difference card (`balance − assigned funds` with
  over/under copy), Total Funds Balance breakdown with per-fund unassign
  and jump-to-fund; Assign Funds multi-select (checkboxes + Select All
  over fund list under the account header, Save disabled until ≥1
  selected); balanced success state when every difference is zero and the
  worklist is empty.

## 3. Proposal (no `loot-core` fork)

SwiftUI in `apps/ios/Sources/DollarDen/Views/Accounts/`; math calls 06
derived selectors, mutations call 04/06 store methods.

- Components: `AccountList`, `AccountCard`, `AddAccountFlow`
  (kind → details), `AccountDetail`, `CloseAccountSheet`
  (receiving-account picker + transfer preview), `BalancerBanner`,
  `DifferenceCard`, `FundsBreakdown`, `AssignFundsSheet`.
- Balances are always derived (`starting + Σ signed transactions`) and
  labeled as such; the UI never shows a stored balance that could drift.
- Destructive actions are two-step (confirm sheet with typed account
  nickname for delete) but never moralizing; close is framed as
  reversible, delete as permanent.

### 3.1 Sync

- None new. Close/reopen/delete/assign ride 04/06/07 envelopes; the tab
  surfaces per-account sync state without blocking.

### 3.2 Interop with web client

- Accounts project onto upstream `accounts` per 04; the map and balancer
  are iOS overlays (amounts unchanged, 06 web check applies).

## 4. Phases

1. List + add flow: kind picker, details validation, manual badge,
   derived balances, empty state with coaching + CTA.
2. Detail + close/reopen/delete: recent transactions, edit flows,
   close-with-transfer, explicit delete, closed section.
3. Balancer: worklist banner, difference cards, breakdown, Assign Funds
   multi-select, balanced success state.
4. Polish: groups + off-budget scoping (follow-up in 04), VoiceOver,
   snapshot matrix (empty, one account, many, unbalanced, balanced).

## 5. Validation

- Balance invariant on device: every card equals starting + signed
  transactions after fuzzed inserts/edits/deletes (04 property test
  surfaced in UI).
- Balancer invariant in UI: every fund appears 0× (worklist) or 1×
  (exactly one account card); Σ assigned + unassigned == Σ fund
  balances; screenshot the balanced state as the release gate.
- Two-device assign race: same fund to two accounts offline → single
  deterministic winner per 06, UI shows no duplicated fund rows.

## 6. Open questions

- Should closed accounts keep showing in net-worth totals? Recommend yes
  with a closed marker (matches upstream visibility), confirm in review.
- Cash institution field: hide for cash (nickname covers it) — confirm in
  UI copy review.
