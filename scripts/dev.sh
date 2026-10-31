#!/bin/sh
# Rebuilds and relaunches build/Arc-dev.app whenever a source file changes.
# /Applications/Arc.app can point at this bundle, so Dock/Finder launches always use the latest debug build.
# The app restores the screen you were on, so a change is a short blink rather than a restart.
#
#   scripts/dev.sh        watch, rebuild, relaunch
#   Ctrl-C                stop (also quits the app)
set -u
cd "$(dirname "$0")/.."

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
    BIN="$1"
    TEMP="$APP.tmp"
    rm -rf "$TEMP"
    mkdir -p "$TEMP/Contents/MacOS" "$TEMP/Contents/Helpers" "$TEMP/Contents/Resources"

    cp "$BIN/ArcApp" "$TEMP/Contents/MacOS/ArcApp"
    cp "$BIN/arc" "$TEMP/Contents/Helpers/arc"
    cp Resources/Info.plist "$TEMP/Contents/Info.plist"
    cp Resources/AppIcon.icns "$TEMP/Contents/Resources/AppIcon.icns"
    for bundle in "$BIN"/*.bundle; do
        [ -e "$bundle" ] && cp -R "$bundle" "$TEMP/Contents/Resources/"
    done

    codesign --force --sign - "$TEMP/Contents/Helpers/arc" >/dev/null
    codesign --force --sign - "$TEMP" >/dev/null
    rm -rf "$APP"
    mv "$TEMP" "$APP"
}

build_and_run() {
    touch "$STAMP"
    if OUTPUT="$(swift build 2>&1)"; then
        BIN="$(swift build --show-bin-path)"
        stop_app
        if assemble_app "$BIN"; then
            "$APP/Contents/MacOS/ArcApp" &
            PID=$!
            echo "[dev] launched $APP ($(date +%H:%M:%S))"
        else
            echo "[dev] could not assemble $APP"
        fi
    else
        echo "$OUTPUT" | grep -E "error:" | head -20
        echo "[dev] build failed; keeping the running app"
    fi
}

changed() {
    find Sources Package.swift -type f \( -name '*.swift' -o -name 'Package.swift' -o -name '*.md' \) -newer "$STAMP" 2>/dev/null | head -1
}

build_and_run
while :; do
    sleep 1
    if [ -n "$(changed)" ]; then
        build_and_run
    fi
done
