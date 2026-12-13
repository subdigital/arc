#!/bin/sh
# Builds a local release bundle, or refreshes the development bundle with --debug.
set -eu
cd "$(dirname "$0")/.."
. scripts/signing.sh

case "$#:${1:-}" in
    0:) CONFIG=release; APP=build/Arc.app ;;
    1:--debug) CONFIG=debug; APP=build/Arc-dev.app ;;
    *) echo "Usage: $0 [--debug]" >&2; exit 1 ;;
esac

arc_configure_development_signing
swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)"
mkdir -p build
STAGING="$(mktemp -d build/.arc-bundle.XXXXXXXX)"
trap 'rm -rf "$STAGING"' EXIT
STAGED_APP="$STAGING/${APP##*/}"
arc_assemble_app "$BIN" "$STAGED_APP"
arc_sign_app \
    "$STAGED_APP" \
    "$ARC_DEV_IDENTITY" "$ARC_DEV_PROFILE" "$ARC_DEV_SIGN_MODE"

# Keep the previous usable bundle if compilation, assembly, or signing fails.
rm -rf "$APP"
mv "$STAGED_APP" "$APP"
echo "Built $APP ($CONFIG, $ARC_DEV_SIGN_MODE signing)"
