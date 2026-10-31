#!/bin/sh
# Rebuilds, Apple Development-signs, and relaunches build/Arc-dev.app when source files change.
# /Applications/Arc.app can point at this bundle, so Dock/Finder launches use the latest debug build.
#
#   scripts/dev.sh        watch, rebuild, relaunch
#   Ctrl-C                stop (also quits the app)
set -u
cd "$(dirname "$0")/.."
. scripts/signing.sh

: "${ARC_DEVELOPMENT_PROVISIONING_PROFILE:?Set ARC_DEVELOPMENT_PROVISIONING_PROFILE to the CloudKit-enabled Mac development profile.}"
ARC_DEVELOPMENT_SIGNING_IDENTITY="${ARC_DEVELOPMENT_SIGNING_IDENTITY:-Apple Development}"
arc_validate_profile "$ARC_DEVELOPMENT_PROVISIONING_PROFILE" Development || exit 1

STAMP="$(mktemp -t arc-dev)"
APP="build/Arc-dev.app"
PID=""

stop_app() {
    if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
        kill "$PID" 2>/dev/null
        wait "$PID" 2>/dev/null
    fi
    PID=""
}

cleanup() { stop_app; rm -f "$STAMP"; exit 0; }
trap cleanup INT TERM

assemble_app() {
    bin="$1"
    temp="$APP.tmp"
    arc_assemble_app "$bin" "$temp"
    if ! arc_sign_app \
        "$temp" \
        "$ARC_DEVELOPMENT_SIGNING_IDENTITY" \
        "$ARC_DEVELOPMENT_PROVISIONING_PROFILE" \
        Resources/ArcApp.Development.entitlements \
        development >/dev/null 2>&1
    then
        rm -rf "$temp"
        return 1
    fi
    rm -rf "$APP"
    mv "$temp" "$APP"
}

build_and_run() {
    touch "$STAMP"
    if output="$(swift build 2>&1)"; then
        bin="$(swift build --show-bin-path)"
        stop_app
        if assemble_app "$bin"; then
            "$APP/Contents/MacOS/ArcApp" &
            PID=$!
            echo "[dev] launched $APP ($(date +%H:%M:%S))"
        else
            echo "[dev] could not assemble and sign $APP"
        fi
    else
        echo "$output" | grep -E "error:" | head -20
        echo "[dev] build failed; keeping the running app"
    fi
}

changed() {
    find Sources Resources Package.swift -type f \( -name '*.swift' -o -name '*.plist' -o -name '*.entitlements' -o -name 'Package.swift' \) -newer "$STAMP" 2>/dev/null | head -1
}

build_and_run
while :; do
    sleep 1
    if [ -n "$(changed)" ]; then
        build_and_run
    fi
done
