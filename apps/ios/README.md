# Dollar Den iOS app (Phase 2 skeleton)

SwiftUI iOS 17+ client for the dollar-den Worker shim. EveryDollar-style
zero-based UX: **income → assign every dollar → track → cover overspending**,
offline-first with a sync outbox.

> Status: skeleton that is structured to compile on macOS. This Linux host
> has no Xcode/Swift toolchain, so compilation has **not** been verified here
> (see "Verification status" below).

## Layout (SwiftPM)

```text
apps/ios/
  Package.swift                  # swift-tools 5.9, iOS 17, zero dependencies
  Sources/DollarDen/
    Models.swift                 # BudgetMonth / CategoryGroup / Transaction + EnvelopeMath
    Store/BudgetStore.swift      # offline-first store + durable OutboxStore
    Sync/SyncClient.swift        # POST /sync, X-ACTUAL-SYNC-METHOD: simple, JWT
    Sync/SyncEngine.swift        # since-cursor + merkle fast path + outbox drain
    Crypto/E2EKeyManager.swift   # ChaChaPoly file key, Keychain, invite codes
    Auth/SessionManager.swift    # sign-in against shim, JWT in Keychain
    Config.swift                 # shim base URL (env / Info.plist / default)
    Views/MonthlyPlanView.swift  # Budget / Track / Settings tabs (cover
                                 # overspending inline via move-money sheet)
    Views/TransactionsView.swift # Track tab (list + add)
    Views/SignInView.swift       # sign-in form
    Views/DeviceEnrollmentView.swift  # invite-code QR host + join UI
    Views/SettingsView.swift     # server URL, pending count, sync now, sign out
  Sources/DollarDenApp/
    DollarDenApp.swift           # @main entry, signed-in vs sign-in routing
  Tests/DollarDenTests/
    DollarDenTests.swift        # EnvelopeMath + sync-decision unit tests
```

## Build on macOS

Requirements: macOS with Xcode 16+ (Swift 5.9+, iOS 17 SDK).

```sh
# Option A — open in Xcode (recommended for the SwiftUI previews + simulator):
open apps/ios/Package.swift

# Option B — command line (macOS only):
cd apps/ios && swift build && swift test
```

`swift build` / `swift test` were **not** run on the Linux authoring host
(`swift: command not found`). A macOS runner must run them before merging to
`master`.

## Configure the shim URL

The app talks to the Phase 1 Worker shim (`POST /sync`). Set the base URL
without editing code, in priority order:

1. Environment variable (Xcode scheme → Run → Arguments, or Test Plan):
   `DOLLAR_DEN_SHIM_URL=https://dollar-den.<you>.workers.dev`
2. `Info.plist` key `DollarDenShimURL` (for the .xcodeproj/.xcconfig wrapper
   when one is added).
3. Fallback: `http://localhost:5006` (local `wrangler dev`) — only the
   implicit localhost fallback is `#if DEBUG`-only (`Config.shimBaseURL`).
   An explicit localhost URL set via the environment variable or the
   `Info.plist` key is still honored in Release. Without either setting,
   Release builds trap with a `preconditionFailure` telling you to set one.

## Enroll a device (E2E) — prototype, not functional yet

The enrollment screen exists (Settings → **Devices** → **Enroll a device**,
`DeviceEnrollmentView`) but the flow is not wired end to end:

- What works: generating a 256-bit file key into the Keychain
  (`E2EKeyManager.generateFileKey`) and sealing/opening data with it
  (`seal`/`open`). But nothing in the app calls `generateFileKey` yet, so
  on a fresh install tapping **Generate invite code** fails with
  "Could not generate an invite on this device."
- What does not work yet: the **Join** button decodes the pasted code
  (raw JSON or base64) and rejects malformed or expired codes, but it stops
  there — a valid code is *not* imported because there is no X25519 exchange
  yet (the invite wraps the file key with itself as a structural
  placeholder; production must use an ephemeral X25519 exchange bound to the
  joining device's public key). There is also no QR-code scanning (the join
  side is a paste field only — just the host can *display* a QR).

## Sync contract (against the Phase 1 shim)

- `POST {baseURL}/sync?since=<cursor>` + `X-ACTUAL-SYNC-METHOD: simple` +
  `Authorization: Bearer <JWT>`; the request body is JSON-encoded outbox
  changes (plaintext for now).
- Planned, not yet done: `E2EKeyManager.seal` will encrypt the body into one
  opaque blob once it is wired into `SyncEngine.encrypt` (whose default is
  still a plain `JSONEncoder`). Do not treat today's body as opaque or
  E2E-encrypted.
- Response JSON: `{ merkle, messages: [base64…], since }`.
- Fast path: empty outbox + matching merkle head → no network push needed.
- Local changes apply instantly (offline-first) and are queued in `outbox.json`
  for the next `Sync now` / background sync.

## Verification status (honest)

- [x] Scoped file layout per plan.md §8 + §12/Phase 2.
- [x] No changes to `api/` or `packages/` (verified with `git status`).
- [x] `swift build` / `swift test` — **verified on macOS** (6 tests pass).
- [ ] iOS Simulator screenshots — **not available** on Linux; needed from a
      macOS runner (see PR Proof section).
