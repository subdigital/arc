#!/bin/sh
# Rebuilds, signs, and relaunches build/Arc-dev.app when source files change.
# /Applications/Arc.app can point at this bundle, so Dock/Finder launches use the latest debug build.
#
#   scripts/dev.sh        watch, rebuild, relaunch
#   Ctrl-C                stop (also quits the app)
set -u
cd "$(dirname "$0")/.."
. scripts/project.sh

arc_configure_development_signing || exit 1

echo "[dev] using $ARC_DEV_SIGN_MODE signing"

STAMP="$(mktemp -t arc-dev)"
APP="build/Arc-dev.app"
NEXT="build/.dev/Arc-dev.app"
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

build_and_run() {
    # Only these need a new project; Xcode picks up changes to the package itself.
    regenerate="$(find Project.swift Tuist.swift macOS -newer "$STAMP" 2>/dev/null | head -1)"
    touch "$STAMP"
    if [ -n "$regenerate" ] && ! output="$(arc_generate 2>&1)"; then
        echo "$output" | tail -20
        echo "[dev] could not generate the project; keeping the running app"
        return
    fi
    # Build beside the running app, then replace and relaunch it.
    if output="$(arc_build_mac_app Debug "$NEXT" "$ARC_DEV_IDENTITY" "$ARC_DEV_PROFILE" "$ARC_DEV_SIGN_MODE" 2>&1)"; then
        stop_app
        rm -rf "$APP"
        mv "$NEXT" "$APP"
        "$APP/Contents/MacOS/ArcApp" &
        PID=$!
        echo "[dev] launched $APP ($(date +%H:%M:%S))"
    else
        echo "$output" | grep -E "error:|wrong|must not" | cut -c1-300 | head -20
        echo "[dev] build failed; keeping the running app"
    fi
}

changed() {
    find Sources Resources macOS Package.swift Project.swift Tuist.swift -type f \( -name '*.swift' -o -name '*.plist' -o -name '*.entitlements' -o -name '*.icns' \) -newer "$STAMP" 2>/dev/null | head -1
}

arc_generate >/dev/null || exit 1
build_and_run
while :; do
    sleep 1
    if [ -n "$(changed)" ]; then
        build_and_run
    fi
done
