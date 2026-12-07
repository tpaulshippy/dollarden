# 01 — Check numbers on transactions

Fills data-model gap 1: transactions have no first-class check-number
field. Paper checks and some bank exports carry one; without a dedicated
field it ends up overloaded into notes or lost.

Related: `plans/00-cloudflare-backend.md` §§4, 7 (thin shim, blind E2E).
Facts verified against
`packages/loot-core/src/server/db/types/index.ts:190-215`
(`DbTransaction` has `financial_id`, `imported_description`, `notes` — no
check field) and the manual-add flow in
`packages/docs/docs/transactions/importing.md` (payee + category fields, no
check field).

## 1. Actual today

- `DbTransaction` columns for identity/reference: `financial_id`
  (import id for dedup), `imported_description` (raw bank text), `notes`
  (free text). Nothing check-specific.
- Dedup (`importing.md` “Avoiding duplicate transactions”) keys on import
  id, then date + amount + payee similarity. A check number, where present
  in OFX/QFX, has no column to land in.

## 2. Target behavior

- Optional check-number field on manual transactions (blank default — most
  transactions aren’t checks).
- Preserved from imports where the source provides one (OFX check-number
  mapping comes later with the importer; the model must accept it now).
- Visible in transaction detail, matched by search, preserved across sync
  and devices.

## 3. Proposal (no `loot-core` fork)

DollarDen-native field on the iOS transaction; no new envelope entity.

```swift
// Addition to BudgetTransaction (apps/ios/Sources/DollarDen/Models.swift)
public var checkNumber: String?   // nil = not a check / unknown
```

- Free text, trimmed, max 32 chars. Never coerced to a number — leading
  zeros are significant.
- `Codable` optional: old payloads (missing key) decode as `nil`, so no
  sync migration and no envelope version bump. New payloads carrying the
  field are simply ignored by older clients for display but preserved
  (they round-trip the full struct).
- Search matches check number alongside payee and notes.

### 3.1 Interop with web client

- iOS-native for now; the field is preserved iOS-to-iOS through the opaque
  transaction payload. Web clients ignore unknown JSON keys, so shared
  months keep working with the field invisible there.
- Upstream proposal (separate, optional): `check_number` column on
  `transactions` plus OFX/QFX import mapping. Not required for DollarDen
  parity.

## 4. Phases

1. Model + store: `checkNumber` field, trim/length normalization, snapshot
   round-trip (old snapshots without the key load as `nil`), unit tests.
2. Sync: confirm back-compat both directions (new→old→new preserves the
   field); `syncNowV2` round-trip tests.
3. UI: detail row + edit field in the add/edit sheet, search integration.
4. Import mapping (later, with the importer lane): map OFX/QFX check-number
   into the field; dedup may additionally key on it.

## 5. Validation

- Property: any transaction survives encode→decode→encode byte-identical
  whether or not the field is set.
- Two devices editing the same transaction’s check number offline → LWW on
  the transaction envelope, single winner, no duplication.
- Web check: month with check numbers opens in the web client with amounts
  and totals identical.

## 6. Open questions

- Include check images / attachments? No — out of scope; notes-style
  reference only if ever needed.
- Should search treat `000123` and `123` as equal? Recommend exact match
  first; revisit if users report otherwise.
