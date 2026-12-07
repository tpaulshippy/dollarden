# 08 — Transaction lifecycle (edit, splits, transfers, bulk restore)

Turns transactions from append-only into a full ledger: edit, split,
transfer pairs, and trash restore, all offline-first and convergent.
API/store only, no UI. Ships free.

Related: `plans/00-cloudflare-backend.md` §§4, 7; builds on 02 (cleared +
trash), 03 (payees), 04 (accounts), rides 07 envelopes.
Facts verified against
`apps/ios/Sources/DollarDen/Store/BudgetStore.swift`
(`addTransaction` only; no update/delete paths) and
`packages/loot-core/src/shared/transactions.ts:33-111`
(parent/child sum invariant) plus
`packages/loot-core/src/shared/transfer.ts:3-16`
(different accounts, amounts sum to zero, paired ids).

## 1. Actual today

- iOS: `addTransaction` appends and bumps category `spent`; no update, no
  delete, no split, no transfer. `spent` is denormalized with no recompute.
- Upstream reference: splits are parent (`isParent`) + children
  (`isChild/parent_id`) with `recalculateSplit` enforcing
  `Σ children == parent` else `SplitTransactionError`; transfers are paired
  rows in different accounts summing to zero with a shared link id.

## 2. Target behavior

- Edit any field post-create (amount, date, payee, category, account,
  notes, check number, cleared) with offline LWW per transaction id.
- Split one transaction across N budget items (children carry category +
  amount; parent amount always equals Σ children).
- Transfer between two manual accounts as a linked pair (edit/delete one
  side updates both; deleting the pair removes both).
- Trash restore returns the transaction (and its children/pair) intact;
  empty-trash tombstones permanently.
- Category `spent` stays correct under all of the above, including
  cross-month date edits (spent moves months) and concurrent edits.

## 3. Proposal (no `loot-core` fork)

Extend `BudgetTransaction` + `OutboxChange` in `apps/ios/`; `spent`
becomes maintained, not trusted.

```swift
// Additions to BudgetTransaction
public var splits: [TransactionSplit]?  // nil/empty = unsplit
public var transferID: UUID?            // paired transaction id, if transfer
public var transferAccountID: UUID?    // counterparty account, if transfer

public struct TransactionSplit: Codable, Equatable, Identifiable {
  public let id: UUID
  public var categoryID: UUID?
  public var amountCents: Int           // signed, Σ == parent amount
  public var note: String
}
```

- Invariants enforced at the store boundary (throwing or clamping with
  `SplitTransactionError`-style diagnostics, never silent corruption):
  split children sum to parent; transfer pair sums to zero across two
  distinct accounts; parent category forced nil when split.
- `spent` recompute rule: single-category transaction bumps its category;
  split bumps each child category; transfer bumps nothing (movement, not
  spend); date edit debits the old month and credits the new one.
- Outbox cases: `updateTransaction(id, fields)`, `deleteTransaction(id)`,
  `restoreTransaction(id)`, `setSplits(id, splits)`, `linkTransfer(pair)`.
  All ride 07 `entity: "transaction"` envelopes, one envelope per
  transaction id, LWW on `updatedAt`.

### 3.1 Sync

- Concurrent edit vs edit: last `updatedAt` wins per transaction id;
  field-level merge is out of scope (document whole-row LWW).
- Edit vs delete: delete (tombstone) wins only if newer; restore replays
  the last pre-delete field set so nothing is lost.
- Split/transfer races: children/pair writes are atomic per envelope —
  a partial page apply never leaves a half-split visible (batch write per
  page, per 07).

### 3.2 Interop with web client

- Unsplit edits project 1:1 onto upstream transaction columns.
- Splits project onto upstream parent/child rows; transfers onto the
  paired-row convention. Web totals match; split/transfer detail is fully
  visible there once projected (no iOS-only math).

## 4. Phases

1. Update + delete + restore: field edits, date-cross-month spent move,
   trash interplay (02), unit + convergence tests.
2. Splits: child model, sum invariant, category fan-out, split↔unsplit
   transitions, property tests (random splits preserve Σ spent).
3. Transfers: pair creation, linked edit/delete, cross-account balance
   accounting (04), close-with-balance interplay.
4. Bulk: multi-select delete/restore (feeds the Transactions UI lane),
   `emptyTrash` batch tombstones, idempotence under retry.

## 5. Validation

- Invariants under fuzz: Σ category spent + unassigned == Σ transaction
  amounts; split parents == Σ children; transfer pairs sum to zero.
- Two-device races: edit/edit, edit/delete, edit/split, transfer/transfer
  — deterministic single winner, no half-splits, no orphan pairs.
- Web check: edited/split/transferred months open in the web client with
  identical totals and register rows.

## 6. Open questions

- Should amount edits on reconciled transactions warn or lock? Recommend
  warn in v1 (hard lock follows with the reconcile lane).
- Cap split children per transaction? Recommend 20 for v1 (matches common
  receipt sizes, bounds envelope size).
