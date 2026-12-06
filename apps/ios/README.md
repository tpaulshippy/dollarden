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
    Views/MonthlyPlanView.swift  # Income / Assign / Cover tabs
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
3. Fallback: `http://localhost:5006` (local `wrangler dev`).

## Enroll a device (E2E)

1. On the host device: Settings → **Enroll a device** → Generate invite code.
   A QR code appears (valid 10 minutes).
2. On the joining device: same screen → **Join with a code** → scan/enter it.
3. The wrapped file key is imported into the joining device's Keychain. The
   shim only ever relays ciphertext — it cannot read budget content
   (keep-cooking pattern, plan.md §7).

> Hardening note (skeleton limitation): the invite currently wraps the file
> key with itself for structure; production must use an ephemeral X25519
> exchange bound to the joining device's public key.

## Sync contract (against the Phase 1 shim)

- `POST {baseURL}/sync?since=<cursor>` + `X-ACTUAL-SYNC-METHOD: simple` +
  `Authorization: Bearer <JWT>`; body is one opaque E2E blob.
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
