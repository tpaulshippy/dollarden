# Dollar Den sync worker (Phase 1)

Minimal Cloudflare Worker replacing `actual-server` for the free tier: one
Worker + one D1 + one R2. The unmodified upstream Actual web client syncs
against it (same `/sync/*` + `/account/*` routes, same
`application/actual-sync` protobuf, same `X-ACTUAL-SYNC-METHOD: simple`
semantics). All CRDT merge, rules engine, schedule eval, E2E crypto, and bank
normalization stay in the client (plan.md §4).

## Layout

| Path | What |
|---|---|
| `src/worker.js` | Router + all route handlers (zero dependencies) |
| `src/proto.js` | Minimal protobuf codec for `sync.proto` (requests/responses/envelopes) |
| `src/sync.js` | D1 port of `sync-simple.ts` (indexed SELECT-since + batched INSERTs) |
| `src/email.js` | Phase 1.5 email-alert sync: regex parser engine (Fidelity first), Gmail fetch, stage → dedup → sync-insert, hourly cron fan-out |
| `src/auth.js` | Salted SHA-256 passwords (WebCrypto) + HS256 JWT sessions |
| `src/deviceAuth.js` | Ed25519 device signatures (WebCrypto) + millis skew + strict per-device ts replay guard (stored ts never capped) |
| `src/devices.js` | Household-bound enrollment (atomic claim + binding) + signed self-revocation + server invite minting |
| `src/e2e.js` | Blind envelope schema: strict b64, canonical millis `updatedAt`, batch cap |
| `src/validation.js` | Port of `app-sync/validation.ts` + file/group id checks |
| `src/merkle.js`, `src/timestamp.js`, `src/murmur.js` | Ports of the crdt trie/clock/hash (must match upstream bit-for-bit) |
| `migrations/0001_init.sql` | D1 schema: `users, sessions, files, messages, merkle_nodes, server_prefs` |
| `migrations/0002_email_sync.sql` | Phase 1.5 D1 schema: `email_parsers, email_transactions, email_transaction_flags, email_accounts` (mirrors upstream `spending.db`) + seeded Fidelity parsers |
| `migrations/0003_e2e.sql` | Blind-sync D1 schema: `devices` (incl. `last_seen_ts` replay cursor) + `e2e_envelopes` |
| `migrations/0004_household_binding.sql` | Household binding D1 schema: `device_households` (logical `devices.household_hash`) + `household_invites` (single-use 24h server codes). New tables only (no ALTER) so the deploy replay-everything rule holds |
| `test/` | `node:test` suites (no dev dependencies) |
| `wrangler.toml` | Worker config (D1 + R2 bindings) |

Reference implementations (read-only, never modified): `packages/sync-server/src/app-sync.ts`,
`packages/sync-server/src/app-sync/`, `packages/sync-server/src/account-db.js`,
`packages/sync-server/src/db.ts`, `packages/sync-server/src/accounts/password.js`,
`packages/loot-core/src/server/sync/`, `packages/crdt/src/`.

## Deliberate deviations from upstream

- **Passwords: salted SHA-256, not argon2id/bcrypt.** Argon2/bcrypt cost
  50–300 ms of CPU; the Workers Free budget is 10 ms per request and
  `exceededCpu` (1102) kills the isolate. Login is rate-limited (5 attempts /
  15 min / IP, successes reset) and hashes are versioned (`nn1$…`), so a
  future pass can upgrade to a heavier KDF via the `users.password_hash`
  column without invalidating sessions.
- **Sessions: HS256 JWT + D1 row.** Upstream uses opaque uuid tokens;
  verifying a JWT per request costs microseconds (no KDF), while login stays
  the only hashing operation. The D1 `sessions` row preserves logout/expiry
  revocation. Tokens live 1 year by default (`SESSION_TTL_SECONDS`).
- **CORS: `Access-Control-Allow-Origin: *`** on every response, plus an
  `OPTIONS` preflight handler. Auth rides on headers, never cookies, so the
  wildcard is safe -- and it is what lets a browser-hosted unmodified web
  client call the worker cross-origin. `X-ACTUAL-SYNC-METHOD` is exposed for
  the sync client's response-header check.
- **No per-group SQLite files.** `group-*.sqlite` changelogs become D1
  `messages(group_id, timestamp, content)` with a PK range scan; `file-*.blob`
  snapshots become R2 `files/<fileId>.blob`. No full-log read/write anywhere
  (D1 2 MB row / 50 MB result caps): reads are `timestamp > ?` indexed scans,
  writes are ≤100-statement batches.
- **Out of scope for Phase 1:** `/api-keys/*`, `/secret/*`, `/admin/*`,
  `/openid/*`, `/cors-proxy`, and aggregator bank-provider routes
  (`/simplefin`, `/gocardless`, `/pluggyai`, `/akahu`, `/enablebanking`) return
  `404 not-found`. Phase 1.5 adds only the email-sync cron + `/email/*`
  (below); aggregators follow later reusing the same pipeline.

## Deploy

Prerequisites: a Cloudflare account + `wrangler` logged in (`wrangler login`).

```bash
cd api

# 1. Create the database and bucket (note the printed IDs/names)
wrangler d1 create dollarden
wrangler r2 bucket create dollarden-blobs

# 2. Point wrangler.toml at them: set database_id and bucket_name.

# 3. Apply the schema (local first, then remote)
wrangler d1 execute dollarden --file migrations/0001_init.sql
wrangler d1 execute dollarden --remote --file migrations/0001_init.sql

# 4. Set the JWT signing secret (required -- bootstrap, login,
# change-password, and every session-authenticated route return 500 without
# it; needs-bootstrap and login-methods stay public)
wrangler secret put JWT_SECRET

# 4b. Phase 1.5 email sync: apply the second migration, then set the Gmail
# REST token the hourly cron fetches alert emails with (never log it, never
# commit it). No token = cron ticks over zero files/emails and no-ops.
wrangler d1 execute dollarden --file migrations/0002_email_sync.sql
wrangler d1 execute dollarden --remote --file migrations/0002_email_sync.sql
wrangler secret put GMAIL_API_TOKEN
# Optional informational var (plain env, not secret):
# wrangler deploy --var GMAIL_ADDRESS:"you@gmail.com"

# 4c. Blind E2E sync (keep-cooking style): apply the third and fourth
# migrations (idempotent; safe to replay) for the `devices` +
# `e2e_envelopes` tables and the `device_households` + `household_invites`
# household-binding tables.
wrangler d1 execute dollarden --file migrations/0003_e2e.sql
wrangler d1 execute dollarden --remote --file migrations/0003_e2e.sql
wrangler d1 execute dollarden --file migrations/0004_household_binding.sql
wrangler d1 execute dollarden --remote --file migrations/0004_household_binding.sql

# 5. Sanity-check the bundle without uploading
wrangler deploy --dry-run

# 6. Deploy
wrangler deploy
```

Point the web client at the worker URL as its server URL (the client appends
`/sync` and `/account` itself), then use the normal Bootstrap screen to set
the password.

## Custom domain (`dollarden.app/api`)

The worker is routed at `dollarden.app/api/*`; the apex (`dollarden.app`)
stays free for a future marketing site:

| Route | Destination |
|---|---|
| `dollarden.app/api/*` | This worker (route in `wrangler.toml`) |
| `dollarden.app` (apex) | Marketing site — configure separately (e.g. Pages); nothing here claims it |

Prerequisite: the `dollarden.app` zone must exist on the Cloudflare account
(it is already active). The route deploys with the normal `wrangler deploy`
— no extra deploy steps, and `workers.dev` stays enabled for dev.

Clients (iOS, web) use `https://dollarden.app/api` as the base server URL
(the worker strips the single leading `/api` segment, so `/api/sync`,
`/api/account/*`, `/api/health` behave exactly like their root forms; root
paths keep working for tests, `wrangler dev`, and localhost clients).

## CI

PR checks (`.github/workflows/nickel-note-api.yml`, job `test`) run the
zero-dependency unit suite (`npm test --prefix api`) plus a
`wrangler deploy --dry-run` bundle gate. The same `test` job runs on
`master` pushes and gates the `deploy` job (`needs: test`): production only
deploys from `refs/heads/master` after tests and the dry-run pass. The
deploy job resolves (creating on first run) the D1 `dollarden` by name and
injects `database_id`, creates the `dollarden-blobs` R2 bucket if missing,
applies `migrations/*.sql` to the remote DB (every migration file must be
idempotent -- each deploy replays all of them), then `wrangler deploy`s.

Two repo secrets are required before the first deploy succeeds (repo
Settings → Secrets and variables → Actions); until they exist the deploy job
fails at the D1 step:

- `CLOUDFLARE_API_TOKEN` — API token with Workers + D1 + R2 permissions.
- `CLOUDFLARE_ACCOUNT_ID` — Cloudflare account ID.

`JWT_SECRET` is deliberately NOT set by CI — secret material must never live
in git. A maintainer runs it once per environment (see Deploy step 4 above):

```bash
wrangler secret put JWT_SECRET
```

## Verify

```bash
cd api

# Unit + round-trip tests (zero deps, node >= 22): 164 tests, exit 0
node --test test/*.test.js

# Wire-compat against the real @actual-app/crdt protobuf implementation
# (scratch install only -- never a dependency of api/). Run from api/ (a
# relative test/*.test.js glob from the scratch dir matches nothing):
mkdir -p /tmp/crdt-check && cd /tmp/crdt-check && npm i @actual-app/crdt
cd /path/to/dollarden/api
NODE_PATH=/tmp/crdt-check/node_modules node --test test/proto-compat.test.js

# Static checks
for f in src/*.js test/*.js; do node --check "$f"; done
npx -y wrangler@4.171.0 deploy --dry-run
```

Manual smoke test against a deployment (replace `$BASE`):

```bash
# Bootstrap + capture token
TOKEN=$(curl -s $BASE/account/bootstrap -d '{"password":"pw"}' \
  | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["token"])')
curl -s $BASE/account/validate -H "X-ACTUAL-TOKEN: $TOKEN" | head -c 200
curl -s $BASE/health
curl -s $BASE/metrics
```

## Email-alert bank sync (Phase 1.5, opt-in)

First bank sync is email parsing, ported from
`tpaulshippy/actual-email-sync` (MIT, same owner): one hourly cron
(`0 * * * *` in `wrangler.toml`, a single trigger fanning out over opted-in
files) fetches transaction-alert emails, runs them through the regex parser
engine (Fidelity parsers seeded; per-file rows shadow the shared library),
stages results in D1, dedups, and inserts confirmed transactions through the
shim's **own `POST /sync` message path** -- never direct ledger writes, so
the changelog/merkle + E2E stay correct.

Pipeline per tick: `handleEmailCron` → per-account Gmail REST fetch (`to:`
scoped to the file's mailbox, tick-wide ≤20-email cap) → per-file
`loadParsers` (same-name globals shadowed, one indexed query) → `stageEmail`
(idempotency key `UNIQUE(file_id, key)` + ±2d amount/payee window) →
`syncInsertStaged` (opaque `email-transaction` JSON envelope into the file's
dedicated `:email` message group + `merkle_nodes`). The Phase 2 client syncs
the `:email` group explicitly; unmodified clients syncing the file's own
group never see the envelopes (their decoders expect protobuf `Message`
payloads applied to client tables, which opaque JSON is not).

Setup per budget file (after deploy + secrets above):

```bash
# Opt in (authenticated; fileId must belong to your user; gmailAddress is
# required -- it scopes the Gmail fetch to this file's mailbox so one
# file's alerts can never stage into another file):
curl -s $BASE/email/opt-in -H "X-ACTUAL-TOKEN: $TOKEN" \
  -d '{"fileId":"<file-id>","gmailAddress":"you@gmail.com"}'
# Status (counts only -- the transaction subjects merchants live in the
# sync envelopes the file's own clients fetch, never in this endpoint):
curl -s $BASE/email/status -H "X-ACTUAL-TOKEN: $TOKEN" \
  -H "X-ACTUAL-FILE-ID: <file-id>"
```

Parser setup: the three seeded Fidelity rows (`fidelity_card`,
`fidelity_card_posted`, `fidelity_direct_debit`) are globals (`file_id NULL`)
and apply to every opted-in file. A per-file `INSERT INTO email_parsers`
with the same shape (`PARSER_TEMPLATE` in `src/email.js` documents every
column -- set `file_id` to the target file id) shadows the same-name global
for that file; map `account` to the file's Actual account id. Invalid regexes
fail closed (parser skipped, cron continues).

Deliberate limits:

- **Gmail REST only.** Workers have no raw TCP, so upstream's IMAP path
  cannot run here (it stays a local-script option upstream). Provide
  `GMAIL_API_TOKEN`; without it the cron no-ops.
- **LLM parser wizard stays BYO-key and on-demand only.** It never runs in
  the cron hot path (free-tier CPU); wire your own OpenRouter/OpenCode Zen
  key into a client-side tool later. Parser CRUD/test UI lives in the
  Phase 2 client.
- **Aggregators are the follow-up, not this phase.** SimpleFIN/Enable Banking
  passthrough reuses the same stage → dedup → sync-insert pipeline when it
  lands; nothing in `email.js` assumes email-only envelopes.

## Blind E2E sync + device enrollment (v2, additive)

Keep-cooking-style opaque outbox sync for the Dollar Den budget client. The
server is blind: it validates routing shape only, binds each device to one
household at enrollment (`device_households.household_hash`, migration
0004), checks `householdHash === :hash`, and stores
`(header, nonce, ciphertext)`. Reads are open (the 64-hex household hash is
the capability); PUT writes require an Ed25519 device signature
(`x-device-id` / `x-device-ts` unix millis / `x-device-sig` over
`METHOD\npath+query\nts\nhex(SHA256(body))`, 5-min skew, strictly increasing
per-device ts as a replay guard; the stored ts is never capped so a consumed
ts can never be replayed) **and** a binding for the target household (`403
household-mismatch` otherwise). Hash disclosure is therefore read access
only: an enrolled device that learns another household's hash can GET its
(opaque) envelopes but can never PUT there. There is no one-call bucket
wipe: `DELETE /v2/sync/:hash` is gone (`410 gone-tombstone-via-put`);
deleting now takes one tombstone PUT per envelope (`PUT
[{...deleted:true}]`), which costs N requests instead of one and stays
auditable per id — and the binding check scopes even those tombstones to
the device's own household. All
`/sync/*` + `/account/*` + `/email/*` routes are untouched.

Enrollment is invite-gated once a household is occupied. The first device
claims a household openly (no one exists to mint an invite); every later
join — and every household switch — consumes a single-use 24h server invite
code minted by a device already bound to that household
(`POST /v2/sync/:hash/invites`). This is separate from the client-side kc3
file-key invites (which wrap the ChaChaPoly file key): the server code
authorizes *enrollment* and carries no key material.

Rollout: this is breaking for pre-binding clients — they send no
`householdHash`, so enroll 400s and their writes 403 as legacy-unbound.
Ship the server and the app update together; old installs recover by
updating and re-syncing (same `deviceId` re-enrolls and binds, no invite
needed unless another device is already bound).

| Route | Auth | What |
|---|---|---|
| `POST /v2/devices` | open shape, invite-gated | Enroll `{deviceId UUIDv4, publicKey b64-32B, displayName? ≤64, householdHash 64-hex, inviteCode? 32-hex}` → 201 first-claim-or-join / 200 rejoin-or-switch / 409 key-mismatch / 410 revoked / 403 `invite-required` (occupied, no code) or `invite-invalid` (unknown/used/expired/wrong-household) / 400 / 429 per-IP rate limited |
| `POST /v2/devices/:id/revoke` | device sig | Self-revoke → 404 unknown / 401 bad sig / 403 cross-device / 200. Revocation keeps the binding row; a revoked device re-enrolling gets 410 even with a fresh invite — recovery means a new `deviceId`. When the last active device of a household is revoked the claim re-opens (first-claim rules again). |
| `POST /v2/sync/:hash/invites` | device sig + bound to `:hash` | Mint a single-use 24h invite → 201 `ok({code, expiresAt})` / 401 bad sig-or-revoked / 403 `household-mismatch` (signer bound elsewhere, or legacy unbound — re-enroll first) / 429 per-IP rate limited or household live-invite cap reached |
| `GET /v2/sync/:hash[?since=ISO][?afterSeq=N&limit=M]` | open | Envelopes (`ORDER BY rowid`, `limit` default 500 cap 1000): `since` and `afterSeq` are alternatives — `afterSeq` wins and `since` is ignored when `afterSeq` is present. Every effective write mints a fresh rowid, so edits to already-seen envelopes re-appear (no stale reads). `hasMore` continuation is only usable via `afterSeq` (resume with the returned `lastSeq`; a `since` scan has no stable cursor). An empty page returns `lastSeq` equal to the requested `afterSeq` (not 0) so the client keeps its cursor → `ok({envelopes, lastSeq, hasMore})` |
| `PUT /v2/sync/:hash` | device sig + bound to `:hash` | Batch ≤500, 1 MiB body cap, validate-first, atomic LWW per id (canonical millis `updatedAt`) → `ok({stored:[ids]})` / 403 `household-mismatch` (legacy devices enrolled before the binding migration re-enroll with the same `deviceId` to bind — openly if no device is bound yet, else with an invite) |
| `DELETE /v2/sync/:hash` | — | Gone (`410 gone-tombstone-via-put`): no one-call wipe; delete per envelope via `PUT [{...deleted:true}]` |

## Free-tier budget notes

- Per `/sync`: 1 HMAC verify + 1 indexed D1 lookup (session) + 1 file lookup
  + 1 range scan + batched writes. No scans, no KDF, no crypto beyond SHA/HMAC.
- D1 billed rows ≈ messages returned + messages written (never the full log).
- Group-size ceiling: one `timestamp > ?` scan must fit D1's 50 MB result
  cap (hundreds of thousands of messages per group). Household budgets are
  orders of magnitude below; the Actual sync protocol has no pagination or
  response cursor, so this matches upstream `sync-simple.ts`, which runs the
  same unbounded SELECT.
- Rate limiting is isolate-local (best effort); sessions/JWT expiry is global.
- Email cron per tick: 1 enabled-accounts probe + 1 file lookup and 1 parser
  query per processed file, ≤20 Gmail fetches total (network wait, no CPU),
  indexed stage/dedup writes, ≤5 changelog inserts per email, one watermark
  write per account per run. Per-file work is scoped over covering indexes
  (ready/auth/flags/status probes); two queries are tick-wide by design --
  the enabled-accounts probe (indexed) and the stranded-`syncing`-claim
  reclaim (indexed on `(sync_state, claimed_at)`). Malformed parsers fail
  closed.
```

(Plan §4 target: `POST /sync` does verify-JWT → indexed `SELECT since` →
`INSERT batch` → return `{merkle, messages}`. That is exactly `handleSync`.)
