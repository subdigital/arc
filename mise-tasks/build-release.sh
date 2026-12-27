#!/usr/bin/env bash
#MISE description="Build, Developer ID-sign, notarize, and staple Arc"
#MISE depends=["signing-prepare"]
set -euo pipefail

cd "${MISE_PROJECT_ROOT:-$(git rev-parse --show-toplevel)}"
. scripts/project.sh

arc_require_cloudkit_config
: "${ARC_RELEASE_SIGNING_IDENTITY:?Set ARC_RELEASE_SIGNING_IDENTITY to your Developer ID Application certificate.}"

arc_validate_profile "$ARC_RELEASE_PROVISIONING_PROFILE" Production release
APP="build/Arc-release.app"
ARCHIVE="build/Arc-release.zip"
arc_generate
arc_build_mac_app \
    Release \
    "$APP" \
    "$ARC_RELEASE_SIGNING_IDENTITY" \
    "$ARC_RELEASE_PROVISIONING_PROFILE" \
    release

rm -f "$ARCHIVE"
ditto -c -k --keepParent "$APP" "$ARCHIVE"
xcrun notarytool submit "$ARCHIVE" --keychain-profile "$ARC_NOTARY_KEYCHAIN_PROFILE" --wait
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
spctl --assess --type execute --verbose=2 "$APP"

echo "Built, notarized, and stapled $APP"
