# 04 — Manual accounts (validated taxonomy)

Fills data-model gap 4: the iOS app has no account entity at all, and
upstream’s taxonomy is free-text (`type`/`subtype` nullable, never
validated). Manual tracking needs an enumerated kind/subtype, an
institution name distinct from the nickname, a starting balance that
creates a proper opening entry, and close/reopen semantics.

Related: `plans/00-cloudflare-backend.md` §§4, 7 (thin shim, blind E2E);
dependency of plan 06 (the balancer reads per-account balances).
Facts verified against
`packages/loot-core/src/server/db/types/index.ts:8-48`
(`DbAccount` + `DbAccountGroup`) and
`packages/docs/docs/accounts/index.md` (create = Name + Off budget +
Balance; close transfers the balance and stays reopenable; delete is
separate).

## 1. Actual today

- `accounts {id, name, offbudget, closed, sort_order, tombstone,
  account_id/mask/official_name/bank/type/subtype, sync source + status,
  last_sync, balances, account_group_id}`. `type`/`subtype` are free text,
  populated by bank sync, never validated.
- Create flow is Name + Off budget + Balance; the balance materializes as a
  starting-balance transaction. Closing moves the balance to another
  account and keeps the row (reopenable); deleting is destructive and
  separate. Groups come from `account_groups`.

## 2. Target behavior

- Add-account flow: pick a kind (**Banking** | **Cash**), then a validated
  subtype for banking (**Checking** | **Savings** | **Money Market** |
  **Other**); cash has no subtype.
- Details: **Institution Name** (e.g. the bank), **Nickname** (display
  name), **Starting Balance**. Every manual account carries a manual badge
  vs later synced accounts.
- Account list shows per-account balances; closing an account requires its
  balance to move elsewhere (or be zero) and is reversible; deleting is a
  separate, explicit destructive action.
- Every transaction links to an account (`accountID`); new entries default
  to a sensible account (last-used, else first). This link is what plan 06
  sums per account.

## 3. Proposal (no `loot-core` fork)

New `Account` entity in `apps/ios/`; transactions gain an optional account
link (nil-safe for legacy payloads).

```swift
public enum AccountKind: String, Codable { case banking, cash }
public enum BankingSubtype: String, Codable {
  case checking, savings, moneyMarket, other
}

public struct Account: Codable, Equatable, Identifiable {
  public let id: UUID
  public var kind: AccountKind
  public var subtype: BankingSubtype?  // nil for cash
  public var institutionName: String   // "" when not applicable
  public var nickname: String          // display name
  public var startingBalance: Int      // cents at creation
  public var offBudget: Bool           // mirrors upstream semantics
  public var closedAt: Date?           // nil = open
  public var tombstone: Bool           // delete (separate from close)
}

// Addition to BudgetTransaction
public var accountID: UUID?            // nil = unassigned (legacy)
```

- `currentBalance` is **derived** (`startingBalance + Σ transactions`),
  never stored — same rule as category leftovers.
- Creation writes an opening entry (starting-balance-flagged transaction,
  mirroring upstream) so history, search, and math see one consistent
  ledger instead of a magic constant.
- Close: set `closedAt` (account leaves the default list, stays visible
  under closed, reopenable by clearing the date). Close with nonzero
  balance requires choosing a receiving account (transfer pair, mirroring
  upstream close flow). Delete: tombstone, only via explicit action, only
  when the balance is zero (or after transfer).
- Rename edits `nickname` only; `institutionName` never changes implicitly.

### 3.1 Sync

- New envelope `entity: "account"`, LWW on `(household_hash, id)`.
  Transaction `accountID` rides the transaction envelope (nil-safe).
- Close/reopen/delete are field edits on the same envelope — no new cases.
- Opening entries are ordinary transactions, so they sync through the
  existing transaction path with zero special handling. No `api/` D1 change.

### 3.2 Interop with web client

- Shape projects 1:1 onto upstream `accounts` later (`kind`/`subtype` fold
  into upstream’s free-text columns; nickname → `name`; institution →
  `bank`/`official_name`). For now iOS-native; web ignores unknown keys and
  shared-month totals are unaffected (accounts don’t move budget amounts).
- Synced (bank-connected) accounts reuse this entity later with
  `manual = false` semantics; no second model.

## 4. Phases

1. Model + store: `Account` CRUD, validated kind/subtype, derived balance,
   opening entry, close/reopen/delete rules, transaction `accountID` +
   last-used default, unit tests (derivation, close preconditions).
2. Sync: `account` envelopes + `accountID` back-compat (nil for legacy),
   convergence tests (rename vs close races, delete vs edit).
3. UI: account list (manual badge, balances, closed section), add flow
   (kind picker → details), close/reopen/delete flows, account picker in
   the transaction sheet.
4. Groups + off-budget filtering (follow-up): account groups and
   on/off-budget scoping once two or more accounts exist in the wild.

## 5. Validation

- Property: derived balances always equal starting + signed transactions
  (fuzz inserts/edits/deletes, assert per-account and global sums).
- Close/delete preconditions hold under concurrent edits (second writer’s
  transfer clamps or fails cleanly, never strands money).
- Web check: shared months show identical budget totals (accounts carry no
  budget amounts, only the transaction link).

## 6. Open questions

- Default account when several are open: last-used wins (recommend);
  confirm in UI review.
- Cash `institutionName`: hide the field for cash, or allow e.g. “Wallet”?
  Recommend hide — nickname covers it.
