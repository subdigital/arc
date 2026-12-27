#!/usr/bin/env bash
#MISE description="Build with Development signing (Development CloudKit) and install on a connected iPhone"
set -euo pipefail

cd "${MISE_PROJECT_ROOT:-$(git rev-parse --show-toplevel)}"
. scripts/ios.sh

arc_ios_require_signing
arc_ios_generate
auth=()
while IFS= read -r flag; do auth+=("$flag"); done < <(arc_ios_auth_flags)

device="${ARC_IOS_DEVICE:-}"
if [[ -z "$device" ]]; then
    device="$(xcrun devicectl list devices --hide-headers --hide-default-columns --columns Identifier --filter "State == 'available (paired)' AND Platform == 'iOS'" 2>/dev/null | head -n 1 | awk '{print $1}')"
fi
if [[ -z "$device" ]]; then
    echo "No connected iPhone found. Connect one, or set ARC_IOS_DEVICE to its identifier (xcrun devicectl list devices)." >&2
    exit 1
fi

xcodebuild build \
    -workspace "$ARC_IOS_WORKSPACE" \
    -scheme "$ARC_IOS_SCHEME" \
    -configuration Debug \
    -destination "generic/platform=iOS" \
    -derivedDataPath "$ARC_IOS_BUILD_DIR/DerivedData" \
    FIDDLESTICKS_GIT_COMMIT="$(git describe --always --dirty --abbrev=12)" \
    -allowProvisioningUpdates ${auth[@]+"${auth[@]}"} \
    -quiet

app="$ARC_IOS_BUILD_DIR/DerivedData/Build/Products/Debug-iphoneos/ArciOS.app"
xcrun devicectl device install app --device "$device" "$app"
xcrun devicectl device process launch --device "$device" "$ARC_BUNDLE_ID"
