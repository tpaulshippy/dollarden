# 12 — Transactions tab (log, find, fix)

The daily logging surface: instant list, one-thumb add, search and
filters, pending/trash, splits and transfers. UI only over the 01–04 and
07–09 stores; no new sync. Ships free.

Related: consumes 01 (check number), 02 (cleared/trash), 03 (payee
autocomplete), 04 (account picker), 07–09 (envelopes, lifecycle, query).
Parallel with 11/13/14.
Facts verified against
`apps/ios/Sources/DollarDen/Views/TransactionsView.swift`
(day-grouped list, add sheet with payee/amount/category/date/note) and
`packages/docs/docs/transactions/payees.md` (default category, merge).

## 1. Actual today

- `TransactionsView`: day sections with per-day totals, add sheet, no
  edit/delete, no search, no filter/sort, no bulk, no pending/trash
  distinction. Add sheet has no account, check, split, or type toggle.

## 2. Target behavior

- List: month-grouped rows with date badge, payee, category link, amount
  (signed), cleared dot, pending/uncleared styling; search field in
  header; `Show Pending` toggle; trash entry point; bulk `Select` mode;
  large add button reachable one-handed.
- Row actions: swipe to clear/unclear, edit, trash; bulk bar for select
  mode (delete, restore, clear, recategorize, reassign account).
- Add/edit sheet: type toggle (spending vs income — relabels name field),
  amount, date (clamped to open months), name with autocomplete
  (favorites + recency, creates-or-picks payee per 03), account picker
  (last-used default per 04), budget-item picker (multi-select for splits
  with per-item remaining guidance), check-number field, notes, cleared
  toggle, validation-first Save (disabled until amount + name + item).
- Detail: full field list, split breakdown with per-child amounts, linked
  transfer counterpart jump, history (created/edited/cleared by device).

## 3. Proposal (no `loot-core` fork)

SwiftUI in `apps/ios/Sources/DollarDen/Views/Transactions/` over the 09
query API; mutations call 08 store methods.

- Components: `TransactionList`, `TransactionRow`, `SearchField`,
  `PendingToggle`, `TrashLink`, `BulkBar`, `AddButton`,
  `AddEditSheet`, `PayeeField` (03), `AccountPicker` (04),
  `BudgetItemPicker` (multi, remaining-sorted), `SplitEditor`,
  `TransferLinkRow`. Shared with 11: `MoneyField`, `ProgressBar`.
- Entry defaults: amount empty (no accidental $0 saves), date today,
  account last-used, cleared false for new manual entries (02), type
  spending. Every default is visible and one tap from done.
- Forgiving validation: inline errors per field (amount > 0, name
  non-blank, split sums), never a blocking alert; disabled Save explains
  itself via the first invalid field's caption.

### 3.1 Sync

- None new. Pending state and bulk ops reuse 07/08 envelopes; the list
  shows per-row sync state (pending-upload dot) without blocking.

### 3.2 Interop with web client

- All fields project onto upstream transaction columns per 01–04; splits
  and transfers render natively upstream (08 web checks).

## 4. Phases

1. List + search + pending/trash: 09 query wiring, toggle, trash screen
   (restore/empty), per-day totals, empty states with coaching + CTA.
2. Add/edit core: type toggle, payee autocomplete (03), account picker
   (04), budget-item picker (single), check/notes/cleared, validation.
3. Splits + transfers: multi-select picker with remaining guidance,
   `SplitEditor` with sum guard, transfer pair creation + counterpart UI.
4. Bulk + polish: select mode, bulk bar, swipe actions, haptics,
   VoiceOver, 10k-row scroll perf, snapshot matrix.

## 5. Validation

- Task time: log a transaction one-handed in <10s on device (timed
  manual pass: launch → add → save → visible in list and budget spent).
- Correctness: split sums enforced in UI and store (double-guarded);
  fuzz add/edit/split/trash sequences, assert 08 invariants hold.
- A11y + visual: VoiceOver labels per row/action, Dynamic Type audit,
  light/dark snapshots (empty, populated, select mode, trash).

## 6. Open questions

- Should the add button be a floating action or a header item? Recommend
  floating on the list + header item on desktop-width, confirm in review.
- Cap bulk selection size? Recommend 200 with chunked writes (bounds a
  single outbox flush).
