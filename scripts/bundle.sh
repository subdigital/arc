#!/bin/sh
# Builds and signs build/Arc.app for local development.
set -eu
cd "$(dirname "$0")/.."
. scripts/signing.sh

arc_configure_development_signing
swift build -c release
BIN="$(swift build -c release --show-bin-path)"
APP="build/Arc.app"
arc_assemble_app "$BIN" "$APP"
arc_sign_app \
    "$APP" \
    "$ARC_DEV_IDENTITY" "$ARC_DEV_PROFILE" "$ARC_DEV_SIGN_MODE"

echo "Built $APP ($ARC_DEV_SIGN_MODE signing)"
