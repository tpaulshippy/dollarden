# Plans

Implementation plans for DollarDen. Each file is a self-contained, shippable
lane. Lanes ship incrementally against `master`; every lane keeps the
contracts in `plans/00-cloudflare-backend.md` (thin shim, never fork
`loot-core`, web-client compat).

| Plan | Scope | Status |
|---|---|---|
| [00 — Cloudflare backend](00-cloudflare-backend.md) | Worker shim + blind E2E + iOS build order | Landed (phases 1–2 shipped) |
| [05 — Planned income](05-planned-income.md) | Expected paychecks: expected vs received per month | Proposed |
| [06 — Funds + balancer](06-assignment-ledger.md) | Fund flag/target + fund→account map + per-account balancer | Proposed |

Conventions for new plans:

- Do not touch `packages/` (upstream stays pristine for cheap rebases).
  DollarDen-native behavior lives in `apps/ios/` + additive `api/` routes.
- Blind sync stays blind: new state is a new opaque envelope entity with
  LWW + tombstones, never a server-side schema the Worker decrypts.
- Each plan lists phases, validation, and open questions.
- DollarDen has no gated tiers; everything described here ships free.
