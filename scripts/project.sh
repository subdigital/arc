#!/bin/sh

# Generates and builds the Xcode workspace. Entry points source this after changing to the repository root.
. scripts/signing.sh

ARC_WORKSPACE="Arc.xcworkspace"
ARC_LSREGISTER_TOOL="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# Generates the Xcode workspace from Project.swift. It isn't checked in, so every task that uses it
# calls this first. The IDs from .local/signing.env go into the generated project; without them it uses
# placeholders. ARC_MAC_ONLY=1 leaves out the iPhone app, which needs the private Fiddlesticks package.
arc_generate() {
    if ! command -v tuist >/dev/null 2>&1; then
        echo "Tuist is required. Install the pinned version with: mise install" >&2
        return 1
    fi
    set --
    if [ -n "${ARC_TEAM_ID:-}" ]; then set -- "$@" "TUIST_ARC_TEAM_ID=$ARC_TEAM_ID"; fi
    if [ -n "${ARC_BUNDLE_ID:-}" ]; then set -- "$@" "TUIST_ARC_BUNDLE_ID=$ARC_BUNDLE_ID"; fi
    if [ -n "${ARC_CONTAINER_ID:-}" ]; then set -- "$@" "TUIST_ARC_CONTAINER_ID=$ARC_CONTAINER_ID"; fi
    if [ -n "${ARC_MAC_ONLY:-}" ]; then set -- "$@" "TUIST_ARC_MAC_ONLY=$ARC_MAC_ONLY"; fi
    env "$@" tuist generate --no-open
}

# Builds the Mac app and puts it at the output path. Signing is adhoc, development or release.
# Project.swift signs ad hoc unless these ARC_MAC_* settings override it.
#   arc_build_mac_app <Debug|Release> <output.app> <identity> <profile> <signing>
arc_build_mac_app() (
    configuration="$1"
    output="$2"
    identity="$3"
    profile="$4"
    signing="$5"

    set --
    if [ "$signing" != adhoc ]; then
        arc_require_cloudkit_config
        uuid="$(arc_install_profile "$profile")" || return 1
        set -- "ARC_MAC_CODE_SIGN_IDENTITY=$identity" "ARC_MAC_PROVISIONING_PROFILE=$uuid" \
            "ARC_MAC_TEAM_ID=$ARC_TEAM_ID" "ARC_MAC_CONTAINER_ID=$ARC_CONTAINER_ID"
    fi
    case "$signing" in
        adhoc) ;;
        development) set -- "$@" ARC_MAC_ENTITLEMENTS=macOS/Development.entitlements ;;
        release)
            set -- "$@" ARC_MAC_ENTITLEMENTS=macOS/Production.entitlements \
                ARC_MAC_HARDENED_RUNTIME=YES ARC_MAC_CODE_SIGN_FLAGS=--timestamp
            ;;
        *) echo "Unknown signing mode: $signing" >&2; return 1 ;;
    esac

    derived="${ARC_DERIVED_DATA:-build/DerivedData}"
    xcodebuild build \
        -workspace "$ARC_WORKSPACE" \
        -scheme Arc \
        -configuration "$configuration" \
        -destination "platform=macOS,arch=$(uname -m)" \
        -derivedDataPath "$derived" \
        ONLY_ACTIVE_ARCH=YES \
        "$@" \
        -quiet || return 1
    built="$derived/Build/Products/$configuration/Arc.app"
    # Xcode registers this copy with macOS, which could then open it for arc:// links.
    "$ARC_LSREGISTER_TOOL" -u "$built" >/dev/null 2>&1 || true

    # Keep the previous usable bundle if compilation or signing fails.
    mkdir -p "$(dirname "$output")"
    staging="$(mktemp -d "$(dirname "$output")/.arc-bundle.XXXXXXXX")" || return 1
    trap 'rm -rf "$staging"' EXIT
    staged="$staging/${output##*/}"
    ditto "$built" "$staged" || return 1
    arc_verify_mac_app "$staged" "$signing" "$profile" || return 1
    rm -rf "$output"
    mv "$staged" "$output"
)
