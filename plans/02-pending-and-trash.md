# 02 — Pending state + trash

Fills data-model gap 2: transactions have no pending-vs-cleared lifecycle
and no soft-delete bin. A transaction is either present or gone, and there
is no way to say “entered, not yet confirmed against the statement.”

Related: `plans/00-cloudflare-backend.md` §§4, 7 (thin shim, blind E2E).
Facts verified against `packages/loot-core/src/server/db/types/index.ts`
(`cleared` default-cleared semantics; `pending` marked unused; tombstone
soft-delete filtered from live views) and
`packages/docs/docs/accounts/reconciliation.md` (gray uncleared vs green
cleared, cleared/uncleared totals, lock-on-reconcile).

## 1. Actual today

- `cleared` (default set) + `reconciled` (lock). The register shows an
  uncleared gray marker until the user confirms the transaction against the
  statement, then green; the header exposes cleared vs uncleared totals and
  the reconcile tool locks cleared rows.
- The `pending` column and the `pending_transactions` table exist but are
  unused/dead. Deletion is tombstone-based (`tombstone=1` filtered
  everywhere); the API even offers reimport of deleted transactions, but
  there is no user-visible trash to restore from.

## 2. Target behavior

- New manual (and newly imported) transactions arrive **uncleared**
  (pending); the user marks them cleared as they verify against the account.
- Register shows cleared/uncleared state per row plus cleared and uncleared
  totals; a pending filter shows only unconfirmed items.
- Deleting moves a transaction to a **trash bin** (restorable, synced);
  emptying the trash tombstones permanently. Separate from cleared state —
  a cleared transaction can still be trashed and restored.

## 3. Proposal (no `loot-core` fork)

Two fields on the iOS transaction; trash as a state, not a separate entity.

```swift
// Additions to BudgetTransaction (apps/ios/Sources/DollarDen/Models.swift)
public var cleared: Bool         // false = pending confirmation
public var deletedAt: Date?      // nil = alive; set = in trash
```

- Budget math (`spent`, remaining) counts cleared and uncleared alike —
  flags are display + reconcile state only, so introducing them cannot move
  any total.
- Migration: pre-existing snapshot transactions load as `cleared = true`
  (they were never pending-tracked; do not rewrite history). New manual
  and imported transactions default `cleared = false`.
- Trash: delete sets `deletedAt` (restorable, syncs like any field edit);
  empty-trash sets the envelope `deleted` tombstone. Trash listing is a
  filtered view, no new storage.
- `Codable` back-compat: missing `cleared` decodes `true` (current
  behavior), missing `deletedAt` decodes `nil`.

### 3.1 Sync

- Both fields ride the existing transaction envelope — no new entity.
  LWW per transaction id resolves concurrent clear/delete/restore; delete
  vs edit races converge on field order (last `updatedAt` wins per field
  set — document that a restore concurrent with an edit keeps both).
- Outbox: no new cases needed beyond field edits, plus `emptyTrash` as a
  tombstone write. `applyRemote` needs no changes besides the two fields.

### 3.2 Interop with web client

- `cleared` maps 1:1 to upstream `cleared`; `deletedAt`-in-trash maps to
  “present” upstream until empty-trash tombstones it (web then filters as
  today). Upstream needs no changes for parity of totals.
- Reconcile-lock (`reconciled`) stays a later lane; cleared is the
  prerequisite state.

## 4. Phases

1. Model + store: `cleared` + `deletedAt`, migration (existing → cleared),
   filtered views (pending-only, trash), totals unchanged by flags — unit
   tests incl. migration.
2. Sync: back-compat round-trips (new→old→new preserves both fields),
   concurrent clear/delete/restore convergence tests.
3. UI: cleared marker per row, pending filter toggle, cleared/uncleared
   totals, trash screen (restore, empty), delete → trash flow.
4. Reconcile lock (later, separate): statement-balance matching + locking,
   mirroring upstream semantics.

## 5. Validation

- Property: flags never change any budget total (fuzz cleared/deletedAt
  across a month, assert `spent`/remaining invariant).
- Two devices: one clears while the other trashes the same transaction
  offline → deterministic convergence, trash restorable afterwards.
- Web check: cleared states match the web register; trashed-but-not-emptied
  items still count there (documented divergence until emptied).

## 6. Open questions

- Trash retention: manual empty only for v1 (recommend); timed auto-purge
  later.
- Auto-clear on bank match: deferred to the synced-accounts lane (needs a
  match source first).
