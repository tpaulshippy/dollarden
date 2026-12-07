# DollarDen — TestFlight via Xcode Cloud

Minimal single-target SwiftUI app. Mirrors the Keep Cooking lane, simplified
(no extensions, no watch, no share sheet).

## Identity

- **Bundle ID:** `app.dollarden` (reverse-DNS for the `dollarden.app` domain — confirmed correct)
- **Team:** `KRF39C6NC9` (same as Keep Cooking)
  - TODO: verify `KRF39C6NC9` in the Apple Developer portal before first upload.
- **Display name:** DollarDen · **Version:** 1.0.0 (build stamped per upload)

## Generate the project

Do NOT hand-write `.xcodeproj`. From `apps/ios`:

```sh
xcodegen generate   # produces DollarDen.xcodeproj
```

(`xcodegen` 2.48.0 — `DollarDen.xcodeproj` IS committed, generated from
`project.yml` via `xcodegen generate`. Unsigned Debug validation build
passed: `xcodebuild -project DollarDen.xcodeproj -scheme DollarDen
-configuration Debug -destination 'generic/platform=iOS'
CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build` → BUILD SUCCEEDED.)

WARNING: `xcodegen generate` rewrites `Config/Info-App.plist` from scratch.
Custom keys (`DollarDenShimURL`, `UILaunchScreen`) are mirrored in
`project.yml` `info.properties` as the source of truth — re-apply by hand
after any regen.

## Xcode Cloud workflow settings

Create the workflow in App Store Connect (browser step — cannot be done from
here):

- **Repo:** `tpaulshippy/dollarden`
- **Project:** `apps/ios/DollarDen.xcodeproj` · **Scheme:** `DollarDen`
- **Start condition:** Manual (keep a dummy "any branch" condition — Xcode requires one)
- **Action:** Archive, `Release` configuration
- **Environment:** latest stable Xcode; clean build
- **Deploy:** TestFlight (internal first), `APP_STORE_ELIGIBLE`-style readiness
- The `ci_scripts/ci_pre_xcodebuild.sh` hook stamps `CURRENT_PROJECT_VERSION`
  from `CI_BUILD_NUMBER` so every upload has a unique build number.

## App Store Connect record (browser step)

The ASC app record + Xcode Cloud workflow must be created in the App Store
Connect UI:

1. App Store Connect → Apps → **+** → New App → bundle `app.dollarden`, name DollarDen.
2. Xcode Cloud → New Workflow → point at `tpaulshippy/dollarden`, project/scheme above.
3. First archive → TestFlight internal testers.

## Files

| File | Purpose |
|---|---|
| `project.yml` | XcodeGen spec (single `DollarDen` target, iOS 17, automatic signing) |
| `Config/Info-App.plist` | Bundle metadata + `DollarDenShimURL` (`$(DOLLAR_DEN_SHIM_URL)`) seam |
| `Config/PrivacyInfo.xcprivacy` | Privacy manifest (no tracking; declares User ID + financial info synced to the user's shim) |
| `ExportOptions.plist` | App Store export (automatic, team `KRF39C6NC9`) |
| `ci_scripts/ci_pre_xcodebuild.sh` | Build-number stamp (executable, Xcode Cloud hook) |

`Sources/` is untouched by this scaffold.
