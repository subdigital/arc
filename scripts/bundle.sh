#!/bin/sh
# Builds build/Arc.app for local development and signs it with Apple Development.
# A matching installed profile is discovered unless an explicit override is supplied.
set -eu
cd "$(dirname "$0")/.."
. scripts/signing.sh

ARC_DEVELOPMENT_SIGNING_IDENTITY="${ARC_DEVELOPMENT_SIGNING_IDENTITY:-Apple Development}"
if ARC_DEVELOPMENT_PROVISIONING_PROFILE="$(arc_resolve_development_profile)"; then
    :
else
    exit 1
fi

echo "Using development provisioning profile: $ARC_DEVELOPMENT_PROVISIONING_PROFILE"
swift build -c release
BIN="$(swift build -c release --show-bin-path)"
APP="build/Arc.app"
arc_assemble_app "$BIN" "$APP"
arc_sign_app \
    "$APP" \
    "$ARC_DEVELOPMENT_SIGNING_IDENTITY" \
    "$ARC_DEVELOPMENT_PROVISIONING_PROFILE" \
    Resources/ArcApp.Development.entitlements \
    development

codesign -d --entitlements - --xml "$APP"
echo "Built Apple Development-signed $APP"
