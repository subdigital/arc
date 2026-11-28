#!/bin/sh
# Rebuilds, signs, and relaunches build/Arc-dev.app when source files change.
# /Applications/Arc.app can point at this bundle, so Dock/Finder launches use the latest debug build.
#
#   scripts/dev.sh        watch, rebuild, relaunch
#   Ctrl-C                stop (also quits the app)
set -u
cd "$(dirname "$0")/.."
. scripts/signing.sh

arc_configure_development_signing || exit 1

echo "[dev] using $ARC_DEV_SIGN_MODE signing"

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
    if ! arc_assemble_app "$bin" "$temp" ||
        ! arc_sign_app "$temp" "$ARC_DEV_IDENTITY" "$ARC_DEV_PROFILE" "$ARC_DEV_SIGN_MODE" >/dev/null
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
