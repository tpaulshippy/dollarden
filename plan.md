# Dollar Den — Plan: Actual Budget backend rewritten for 100% Cloudflare free tier

Fork of `actualbudget/actual` (MIT). Goal: keep the Actual web client + envelope UX, replace `actual-server` with a Cloudflare-native backend that fits entirely in Workers Free + D1 Free + R2 Free + Pages Free.

Related assessment: `../everydollar-alternatives-assessment.md` §§6–7.

## 1. Why this fork

- EveryDollar Premium ($79.99/yr) wins on simple zero-based + coaching; loses on automation, investing, sync reliability.
- Only permissive-license (MIT/Apache/BSD/ISC/MPL) open-source app with genuine EveryDollar/YNAB UX is Actual Budget (MIT). Everything comparable (Maybe/Sure, Firefly III, Wealthfolio, Ghostfolio, OpenBudgeteer, BudgetZero, Paisa, hledger, Monekin) is AGPL/GPL and disqualified.
- `actual-server` needs a stateful Node + persistent `/data` (port 5006). It cannot run on Workers/Pages (stateless, no Docker, no disk). Hence a re-platform, not a lift-and-shift.
- Reference pattern for E2E + free-tier ops: `tpaulshippy/keep-cooking` (MIT) — one Worker + one D1 + one R2, blind E2E blobs, invite-code device enrollment.

## 2. Verified free-tier constraints (Dec 2026, developers.cloudflare.com/workers/platform/limits)

- Workers Free: **100k req/day**, **10ms CPU per HTTP/Cron invocation** (Paid: 30s default, 5min max), 128MB/isolate, 50 subrequests, 6 simultaneous outbound, 64 env vars × 5KB, 5 crons/account, 100 Workers.
- CPU time excludes network wait (`fetch`/D1/R2). Avg worker ~2.2ms; heavy auth/SSR/parse 10–20ms → Error 1102 `exceededCpu` if hit consistently.
- Pages: static hits free/unlimited, 20k files, 25MiB/file.
- D1 Free: 5M rows read + 100k rows written/day, 5GB total, **max 500MB/DB**, 10 DBs, single-threaded per DB, 2MB row/BLOB, 50MB result, 100 params/query, 30s query cap. Scanned rows = billed rows.
- R2 Free (Standard only): 10GB-mo, 1M Class-A + 10M Class-B req/mo, egress free, 1 write/s per key.
- KV Free: 100k reads but **1k writes/day** — unusable as session store / source of truth.
- Queues Free: 10k ops/day (~3.3k msgs), 24h retention. Workflows Free: 3k steps/day.
- No static egress IP, no raw TCP listen, no filesystem. Secrets: use Workers env (64×5KB); Secrets Store beta has no pricing/SLA — do not budget on it.

## 3. What `actual-server` assumes today (blockers)

- Local-first CRDT: full SQLite per client, `POST /sync` protobuf (`application/actual-sync`), `since` cursor, 4MB `SYNC_BATCH_MAX` batches, merkle `diffTime` loop, short-poll only (no WS/SSE).
- Storage in `/data`: `server-files/account.sqlite` (auth/sessions/files/secrets/api_keys) + `user-files/file-<id>.blob` (snapshot) + `user-files/group-<id>.sqlite` (changelog `messages_binary`, `messages_merkles`). `better-sqlite3` + POSIX locks + singleton process. 20–50MB body caps. COOP/COEP/SAB headers (secure context required).
- Bank sync is **client-initiated, server-proxied**: `loot-core/.../sync.ts` → `POST /simplefin|gocardless|pluggyai|akahu|enablebanking/*` with server-stored creds (60–300s timeouts, SSRF allowlist). **No server cron.** Auto-sync OFF by default; runs only while app open (12h/daily/weekly/15min-min). Headless today = external cron + `@actual-app/api` containers.
- E2E: optional per-file key from second password; server stores `encryptMeta/keyId/salt/test` but cannot read budget. **Bank tokens explicitly excluded from E2EE.**
- Auth: password/header/openid + bcrypt sessions (`X-ACTUAL-TOKEN`) + `actual_<43>` API keys, budget-scoped.

## 4. Target architecture (client-heavy to stay under 10ms)

Keep the Actual web client + sync protocol (`X-ACTUAL-SYNC-METHOD: simple`, `invalid-timestamp`/`clock-drift 5min` semantics). Replace the server:

| Today | Dollar Den (Cloudflare) |
|---|---|
| `account.sqlite` | Single shared D1 (`users, sessions, files, secrets-encrypted, api_keys`), indexed `tenantId/fileId`. No per-tenant DB (10-DB cap). |
| `group-*.sqlite` changelog | D1 `messages(groupId, timestamp, content)` + `merkle_nodes`. Incremental only — never full-log read/write (2MB/50MB caps). Reuse 4MB client batches + `batch()`. |
| `file-*.blob` | R2 Standard, `tenant/file/timestamp` sharded keys (1 write/s per key). |
| Frontend | Pages static + COOP/COEP/SAB preserved. API Worker for `/sync/*`, `/account/*`, `/secret/*`, provider routes. |
| Sessions | D1 long-TTL + in-memory cache. JWT verify per request; bcrypt at login only. |
| Bank secrets | Workers env (global) + D1 encrypted column (per-file). |
| E2E | Client-side only; server stores opaque blobs (can't index/search server-side). |

Worker per `POST /sync` does: verify JWT → indexed `SELECT since` → `INSERT batch` → return `{merkle, messages}`. All CRDT merge, rules engine (`pre/default/post`), schedule eval, E2E crypto, and bank normalization stay in the client.

## 5. Cron — what needs it and what doesn't

Stock Actual has no cron. Cron (≤5 defs; realistic: one hourly `0 * * * *` fanning out via Queue) buys EveryDollar-style background freshness:

- Needs cron: background bank pull while closed; OAuth/PSD2 90-day re-consent upkeep + revoked-link detection; scheduled autopost + bill-due/overspend/low-balance alerts; price/snapshot janitor; session cleanup; DLQ retries.
- No cron needed: open-and-sync, manual import, budgeting, rules, reports, E2E merge — all on-demand.
- If "syncs when I open it" is acceptable, ship without cron first — free-tier fit gets much easier (no Queue/Workflow CPU pressure).

## 6. Multi-tenant optimizations (required on Free)

1. One shared D1 with covering indexes; `batch()` writes; never full scans.
2. Request budget: 100k req/day ÷ tenants (100 tenants → ~1 sync/86s max). Client debounce (1s coalesce), merkle-check fast path, `304`/empty-diff, backoff on `out-of-sync`, no idle polling.
3. One cron for all tenants → Queue → Workflow. 15-min per-tenant polling × N tenants blows 10k Queue ops + 3k Workflow steps/day; plan on hourly/daily background per tenant.
4. R2 key sharding; 20MB caps enforced; per-tenant rate limits + `groupId` isolation.
5. Envelope math: ~50 light tenants at ~20 syncs/day ≈ fits. 500 active tenants with frequent polling = Paid ($5/mo unlocks 30s CPU, 1M queue ops, 1k crons).

## 7. Encryption model (keep-cooking pattern)

- Budget content: zero-knowledge like keep-cooking — household/file data key generated client-side, never leaves devices; server stores blind blobs at `sync` endpoints; new devices join via short-lived invite code / QR (wrapped key transfer, server sees only ciphertext); Ed25519 device signatures + RBAC owner/member/viewer.
- Bank tokens: fork in the road. Blind (server never sees plaintext) = sync-only-on-open. Background cron refresh = Worker must decrypt → envelope encryption with server-held key (confidential, not zero-knowledge). Per-tenant choice; default blind, opt-in to background.
- Never log plaintext payees/notes; signed R2 URLs <15min for attachments; rotate wrapping keys per file reset (`reset-user-file` semantics preserved).

## 8. iOS

All iOS paths require the sync server behind them: official PWA to Home Screen (supported today, offline-capable); official native iOS in beta (App Store, connects to own server); community SwiftUI (`BearTS/actual-budget-app` + widget/Intents). Dollar Den keeps protocol compat so existing clients work; a thin SwiftUI client can reuse the blind-blob + invite-code sync from keep-cooking.

## 9. Bank providers (Cloudflare-safe subset)

First integration is NOT an aggregator — it is `tpaulshippy/actual-email-sync` (MIT): free bank sync by parsing transaction-alert emails (Gmail via gog-style fetch / IMAP), regex parsers + LLM-assisted parser wizard (BYO OpenRouter/OpenCode key), staging DB + dedup, then insert. MVP parses Fidelity alerts; web UI for parser CRUD + split-view testing is in progress upstream.

Aggregator fallback stays second: US/CA SimpleFIN ($15/yr flat, ~daily refresh). EU: Enable Banking (free restricted, own-accounts, 90-day re-consent; GoCardless closed to new accounts since Jul 2025 — ignore pre-2025 guides). BR: Pluggy.ai. NZ: Akahu. No native Plaid (pay-as-you-go + months-long OAuth approval, no EU prod for self-hosters). CSV/QIF/OFX/CAMT fallback always.

## 10. Work breakdown

1. Port `sync-simple` + `messages` to D1/R2 with protobuf compat + merkle semantics.
2. Port `account-db`/migrations/auth/API-keys/secrets to D1; JWT sessions; bcrypt-at-login.
3. Reimplement provider routers as `fetch`-only passthrough + Queue/Workflow fan-out; per-file vs global creds (`X-Actual-File-Id`).
4. Headless cron (opt-in) + idempotent duplicate handling (`cleared`, `±2d` schedule match).
5. Pages deploy + HTTPS/redirect/SSRF-allowlist rework; `HEALTH`/`METRICS` endpoints.
6. Load test vs 50k-tx budget: CPU/rows-billed per sync; tune indexes + batch sizes.
7. Docs: self-host deploy (`wrangler d1 create + r2 bucket create + deploy`), invite-code E2E onboarding, bank provider setup per region.

## 11. Definition of done

- `wrangler deploy` from clean checkout; zero VPS/Docker.
- Web + PWA + community iOS sync against the Worker with E2E on.
- Single-user free-tier budgets green for 30 days (req/CPU/D1/R2 dashboards linked in README).
- Multi-tenant mode flagged experimental until Paid-tier load test passes.

## 12. Build order (decided 2026-12-06 — shipped incrementally since)

- Full native iOS build with sync, backend = the dollarden Worker shim in this repo (not upstream `actual-server`, not local-only-first).
- Phase 1 — Worker shim (`api/` only, do not touch `packages/`): Hono/plain Worker, D1 (`users, sessions, files, messages, merkle`) + R2 (`file-*.blob`), `POST /sync` protobuf compat + JWT sessions (bcrypt at login only), `wrangler.toml` + migrations + deploy README. Contract: unmodified upstream Actual web client syncs against it. Validate: `wrangler deploy --dry-run` + sync round-trip tests.
- Phase 1.5 — First bank sync = email alerts (opt-in): port `tpaulshippy/actual-email-sync` to the shim instead of starting with aggregators. Single hourly cron fetches alert emails (Gmail API/IMAP creds in Worker env secrets) → regex parser engine (ported parsers: Fidelity first, then parser-template library) → stage in D1 (`email_parsers`, `transactions`, `transaction_flags` tables mirroring upstream `spending.db`) → dedup → insert via the shim's own `POST /sync` message path (never direct-SQLite writes; keeps changelog/merkle + E2E correct). LLM parser wizard stays BYO-key and runs on-demand outside the free-tier hot path, with parser CRUD/test UI living in the iOS/web client later. Adaptation is pre-authorized (same owner, MIT both sides) — port freely, upstream improvements back to `actual-email-sync` where they make sense standalone. Aggregator passthrough (SimpleFIN/Enable Banking) follows as the second sync source reusing the same stage → dedup → sync-insert pipeline.
- Phase 2 — Native iOS app (`apps/ios/` only): SwiftUI iOS 17+, EveryDollar-style zero-based UX (monthly plan: income → assign every dollar → track → cover overspending), offline-first store, no-login local identity + blind E2E sync against the shim's `/v2` routes, kc3 invite-code device enrollment + opaque E2E blobs mirroring `tpaulshippy/keep-cooking`. No PWA wrapper, no Electron, no changes to `packages/` (the `/v2` blind-sync addition to `api/` is additive and keeps web-client compat).
- Repo layout mirrors keep-cooking: `api/` (Worker) + `apps/ios/` (SwiftUI). Upstream `packages/` stays pristine so monthly Actual rebases stay a small tax (plan §"stay current": thin shim, never fork `loot-core`).
- Blind E2E lane landed in `api/` (additive, web-client compat kept): `POST /v2/devices` + self-revoke, `GET/PUT/DELETE /v2/sync/:hash` (opaque envelopes, Ed25519 device sigs, LWW; migration `0003_e2e.sql`).
