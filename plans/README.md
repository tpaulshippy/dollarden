# Plans

Implementation plans for DollarDen. Each file is a self-contained, shippable
lane. Lanes ship incrementally against `master`; every lane keeps the
contracts in `plans/00-cloudflare-backend.md` (thin shim, never fork
`loot-core`, web-client compat).

| Plan | Scope | Status |
|---|---|---|
| [00 — Cloudflare backend](00-cloudflare-backend.md) | Worker shim + blind E2E + iOS build order | Landed (phases 1–2 shipped) |
| [01 — Check number](01-check-number.md) | Optional check-number field on transactions | Proposed |
| [02 — Pending + trash](02-pending-and-trash.md) | Cleared lifecycle + soft-delete bin | Proposed |
| [03 — Payees](03-payees.md) | Canonical merchants/sources: rules, merge, favorites | Proposed |
| [04 — Manual accounts](04-manual-accounts.md) | Validated kind/subtype, institution, close/reopen, txn link | Proposed |
| [05 — Planned income](05-planned-income.md) | Expected paychecks: expected vs received per month | Proposed |
| [06 — Funds + balancer](06-assignment-ledger.md) | Fund flag/target + fund→account map + per-account balancer | Proposed |
| [07 — Entity sync](07-generic-entity-sync.md) | Generic blind envelopes: registry, LWW, tombstones, back-compat | Proposed |
| [08 — Txn lifecycle](08-transaction-lifecycle.md) | Edit, splits, transfers, bulk restore | Proposed |
| [09 — Query engine](09-query-engine.md) | Local search, filter, sort, bulk select | Proposed |
| [10 — Month history](10-month-history.md) | Multi-month cache, rollover drafts, close/reopen | Proposed |
| [11 — Budget tab](11-budget-tab.md) | Month switcher, lens, CRUD, income/fund rows, cover | Proposed |
| [12 — Transactions tab](12-transactions-tab.md) | List, search, add/edit, splits, bulk | Proposed |
| [13 — Accounts tab](13-accounts-tab.md) | Manual accounts + balancer + assign flow | Proposed |
| [14 — Today + insights](14-today-insights.md) | Digest + breakdowns + trends, all on-device | Proposed |

Conventions for new plans:

- Do not touch `packages/` (upstream stays pristine for cheap rebases).
  DollarDen-native behavior lives in `apps/ios/` + additive `api/` routes.
- Blind sync stays blind: new state is a new opaque envelope entity with
  LWW + tombstones, never a server-side schema the Worker decrypts.
- Each plan lists phases, validation, and open questions.
- DollarDen has no gated tiers; everything described here ships free.
