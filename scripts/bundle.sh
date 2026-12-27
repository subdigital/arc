#!/bin/sh
# Builds a local release bundle, or refreshes the development bundle with --debug.
set -eu
cd "$(dirname "$0")/.."
. scripts/project.sh

case "$#:${1:-}" in
    0:) CONFIG=Release; APP=build/Arc.app ;;
    1:--debug) CONFIG=Debug; APP=build/Arc-dev.app ;;
    *) echo "Usage: $0 [--debug]" >&2; exit 1 ;;
esac

arc_configure_development_signing
arc_generate
arc_build_mac_app "$CONFIG" "$APP" "$ARC_DEV_IDENTITY" "$ARC_DEV_PROFILE" "$ARC_DEV_SIGN_MODE"
echo "Built $APP ($CONFIG, $ARC_DEV_SIGN_MODE signing)"
