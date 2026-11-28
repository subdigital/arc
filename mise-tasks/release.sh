#!/usr/bin/env bash
#MISE description="Build, Developer ID-sign, notarize, and staple Arc"
#MISE depends=["signing-prepare"]
set -euo pipefail

cd "${MISE_PROJECT_ROOT:-$(git rev-parse --show-toplevel)}"
. scripts/signing.sh

arc_require_cloudkit_config
: "${ARC_RELEASE_SIGNING_IDENTITY:?Set ARC_RELEASE_SIGNING_IDENTITY to your Developer ID Application certificate.}"

arc_validate_profile "$ARC_RELEASE_PROVISIONING_PROFILE" Production release
swift build -c release
BIN="$(swift build -c release --show-bin-path)"
APP="build/Arc-release.app"
ARCHIVE="build/Arc-release.zip"
arc_assemble_app "$BIN" "$APP"
arc_sign_app \
    "$APP" \
    "$ARC_RELEASE_SIGNING_IDENTITY" \
    "$ARC_RELEASE_PROVISIONING_PROFILE" \
    release

if ! codesign -dv --verbose=4 "$APP" 2>&1 | grep -F '(runtime)' >/dev/null; then
    echo "The release app signature does not enable the hardened runtime." >&2
    exit 1
fi

rm -f "$ARCHIVE"
ditto -c -k --keepParent "$APP" "$ARCHIVE"
xcrun notarytool submit "$ARCHIVE" --keychain-profile "$ARC_NOTARY_KEYCHAIN_PROFILE" --wait
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
spctl --assess --type execute --verbose=2 "$APP"

echo "Built, notarized, and stapled $APP"
