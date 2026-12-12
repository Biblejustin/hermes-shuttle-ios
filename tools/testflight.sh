#!/bin/bash
# Archive a Release build and upload it to App Store Connect for TestFlight
# (app record "Hermes Shuttle", internal testing only; nothing goes to App Review).
#
#     tools/testflight.sh
#
# The build number is the date and time (YYYYMMDD.HHMM), so every upload is higher than
# the last. TestFlight builds expire after 90 days: upload a new one before then.
# Signing is automatic with the team in Xcode's accounts; the export swaps the
# development push entitlement for production, and the app registers with the relay
# as "production" on its own.
set -euo pipefail
cd "$(dirname "$0")/.."
BUILD="$(date +%Y%m%d).$(date +%H%M)"
OUT="build-testflight/$BUILD"
mkdir -p "$OUT"
echo "Archiving build $BUILD"
xcodebuild -project Hermes.xcodeproj -scheme Hermes -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$OUT/Hermes.xcarchive" \
  -allowProvisioningUpdates CURRENT_PROJECT_VERSION="$BUILD" archive -quiet
echo "Uploading build $BUILD"
# System PATH only: Xcode runs /usr/bin/rsync, whose other end would otherwise be
# Homebrew's rsync 3.x, and the two disagree ("--extended-attributes: unknown option").
env PATH=/usr/bin:/bin:/usr/sbin:/sbin xcodebuild -exportArchive -archivePath "$OUT/Hermes.xcarchive" \
  -exportOptionsPlist tools/ExportOptions-testflight.plist -exportPath "$OUT/export" \
  -allowProvisioningUpdates
echo "Uploaded build $BUILD. App Store Connect processes it for a few minutes before TestFlight shows it."
