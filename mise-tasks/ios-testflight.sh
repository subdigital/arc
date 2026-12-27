#!/usr/bin/env bash
#MISE description="Archive the iOS app, upload it with its What to Test notes (iOS/testflight-notes/build-N.md), and add it to the TestFlight group"
set -euo pipefail

cd "${MISE_PROJECT_ROOT:-$(git rev-parse --show-toplevel)}"
. scripts/ios.sh

arc_ios_require_release_sdk
arc_ios_require_signing
: "${ARC_ASC_APP_ID:?Set ARC_ASC_APP_ID (the App Store Connect app ID) in .local/signing.env.}"

build_number="${ARC_IOS_BUILD_NUMBER:-$(asc builds next-build-number --app "$ARC_ASC_APP_ID" --platform IOS --output json | python3 -c 'import json, sys; print(json.load(sys.stdin)["nextBuildNumber"])')}"
notes="iOS/testflight-notes/build-$build_number.md"
if [[ ! -s "$notes" ]]; then
    echo "Write the What to Test notes for build $build_number in $notes first: what changed, and what to test." >&2
    exit 1
fi
if (( $(wc -c < "$notes") > 4000 )); then
    echo "$notes is longer than the 4,000 characters TestFlight allows." >&2
    exit 1
fi
archive="$ARC_IOS_BUILD_DIR/ArcMobile.xcarchive"
export_dir="$ARC_IOS_BUILD_DIR/export"
options="$ARC_IOS_BUILD_DIR/ExportOptions.plist"
rm -rf "$archive" "$export_dir"
mkdir -p "$ARC_IOS_BUILD_DIR"
profile_uuid="$(arc_ios_app_store_profile)"
arc_ios_generate

echo "Archiving build $build_number"
xcodebuild archive \
    -workspace "$ARC_IOS_WORKSPACE" \
    -scheme "$ARC_IOS_SCHEME" \
    -configuration Release \
    -destination "generic/platform=iOS" \
    -derivedDataPath "$ARC_IOS_BUILD_DIR/DerivedData" \
    FIDDLESTICKS_GIT_COMMIT="$(git describe --always --dirty --abbrev=12)" \
    -archivePath "$archive" \
    ARC_CODE_SIGN_STYLE=Manual \
    ARC_CODE_SIGN_IDENTITY="Apple Distribution" \
    ARC_PROVISIONING_PROFILE="$profile_uuid" \
    ARC_APS_ENVIRONMENT=production \
    ARC_ICLOUD_ENVIRONMENT=Production \
    CURRENT_PROJECT_VERSION="$build_number" \
    -quiet

cat > "$options" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>app-store-connect</string>
    <key>destination</key>
    <string>export</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>Apple Distribution</string>
    <key>provisioningProfiles</key>
    <dict>
        <key>$ARC_BUNDLE_ID</key>
        <string>$profile_uuid</string>
    </dict>
    <key>teamID</key>
    <string>$ARC_TEAM_ID</string>
    <key>manageAppVersionAndBuildNumber</key>
    <false/>
</dict>
</plist>
PLIST

xcodebuild -exportArchive \
    -archivePath "$archive" \
    -exportPath "$export_dir" \
    -exportOptionsPlist "$options" \
    -quiet

ipa="$(find "$export_dir" -name '*.ipa' -print -quit)"
asc publish testflight \
    --app "$ARC_ASC_APP_ID" \
    --ipa "$ipa" \
    --group "$ARC_TESTFLIGHT_GROUP" \
    --test-notes "$(cat "$notes")" \
    --locale en-US \
    --wait \
    --output table
