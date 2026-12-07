#!/bin/sh
# Xcode Cloud pre-build: stamp a unique build number so every TestFlight
# upload is accepted (Apple rejects re-uploaded build numbers).
# Locally this is a no-op (CI_BUILD_NUMBER only exists in Xcode Cloud).
#
# DollarDen upload set: the single app target ONLY (app.dollarden).
# No extensions, no watch — nothing else to stamp.
set -e

if [ -z "${CI_BUILD_NUMBER:-}" ]; then
  echo "No CI_BUILD_NUMBER (local build) — leaving build number alone."
  exit 0
fi

echo "Stamping build number ${CI_BUILD_NUMBER}"

# Primary mechanism: project-level CURRENT_PROJECT_VERSION (project.yml
# `settings:`) lands in the pbxproj after `xcodegen generate`. One global
# sed covers the single DollarDen target.
ROOT="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/../../.." && pwd)}"
PBX=""
for candidate in "$ROOT/apps/ios/DollarDen.xcodeproj/project.pbxproj" \
                 "$ROOT/DollarDen.xcodeproj/project.pbxproj"; do
  if [ -f "$candidate" ]; then
    PBX="$candidate"
    break
  fi
done

STAMPED=0
if [ -n "$PBX" ]; then
  # shellcheck disable=SC2016
  if grep -q 'CURRENT_PROJECT_VERSION = [0-9]*;' "$PBX"; then
    sed -i '' 's/CURRENT_PROJECT_VERSION = [0-9]*;/CURRENT_PROJECT_VERSION = '"${CI_BUILD_NUMBER}"';/g' "$PBX"
    STAMPED=1
    echo "Stamped CURRENT_PROJECT_VERSION=${CI_BUILD_NUMBER} in $PBX"
  else
    echo "WARNING: no CURRENT_PROJECT_VERSION in $PBX (regen pending?) — using plist fallback."
  fi
else
  echo "WARNING: project.pbxproj not found under $ROOT — using plist fallback."
fi

# Fallback (pre-regen layouts where the build setting has not landed in the
# pbxproj yet): stamp CFBundleVersion directly in the app Info plist.
if [ "$STAMPED" -eq 0 ]; then
  plist="$ROOT/apps/ios/Config/Info-App.plist"
  if [ -f "$plist" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${CI_BUILD_NUMBER}" "$plist" \
      || /usr/libexec/PlistBuddy -c "Add :CFBundleVersion string ${CI_BUILD_NUMBER}" "$plist"
    echo "Stamped CFBundleVersion=${CI_BUILD_NUMBER} in $plist"
  else
    echo "ERROR: plist not found: $plist — cannot stamp build number." >&2
    exit 1
  fi
fi
