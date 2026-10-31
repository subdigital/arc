#!/bin/sh
# Builds build/Arc.app for local development and signs it with Apple Development.
# The CloudKit-enabled Mac development provisioning profile must be supplied explicitly.
set -eu
cd "$(dirname "$0")/.."
. scripts/signing.sh

: "${ARC_DEVELOPMENT_PROVISIONING_PROFILE:?Set ARC_DEVELOPMENT_PROVISIONING_PROFILE to the CloudKit-enabled Mac development profile.}"
ARC_DEVELOPMENT_SIGNING_IDENTITY="${ARC_DEVELOPMENT_SIGNING_IDENTITY:-Apple Development}"

arc_validate_profile "$ARC_DEVELOPMENT_PROVISIONING_PROFILE" Development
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
