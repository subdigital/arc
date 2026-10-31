#!/bin/sh

ARC_TEAM_ID="C2K3864N2N"
ARC_BUNDLE_ID="com.ficklebits.arc"
ARC_CONTAINER_ID="iCloud.com.ficklebits.arc"

arc_require_file() {
    if [ ! -f "$1" ]; then
        echo "Required file not found: $1" >&2
        return 1
    fi
}

arc_validate_profile() (
    profile="$1"
    environment="$2"
    distribution="${3:-any}"
    profile_plist="$(mktemp -t arc-profile)"

    if ! security cms -D -i "$profile" > "$profile_plist" 2>/dev/null; then
        echo "Could not decode provisioning profile: $profile" >&2
        rm -f "$profile_plist"
        return 1
    fi

    team_id="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$profile_plist" 2>/dev/null || true)"
    application_identifier="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$profile_plist" 2>/dev/null || true)"
    containers="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.icloud-container-identifiers' "$profile_plist" 2>/dev/null || true)"
    services="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.icloud-services' "$profile_plist" 2>/dev/null || true)"
    environments="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.icloud-container-environment' "$profile_plist" 2>/dev/null || true)"
    provisions_all_devices="$(/usr/libexec/PlistBuddy -c 'Print :ProvisionsAllDevices' "$profile_plist" 2>/dev/null || true)"
    expiration_date="$(plutil -extract ExpirationDate raw -o - "$profile_plist" 2>/dev/null || true)"
    rm -f "$profile_plist"

    if [ -z "$expiration_date" ] || [ "$expiration_date" \< "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" ]; then
        echo "Provisioning profile is expired or has no expiration date." >&2
        return 1
    fi
    if [ "$team_id" != "$ARC_TEAM_ID" ]; then
        echo "Provisioning profile team is '$team_id'; expected '$ARC_TEAM_ID'." >&2
        return 1
    fi
    if [ "$application_identifier" != "$ARC_TEAM_ID.$ARC_BUNDLE_ID" ]; then
        echo "Provisioning profile application identifier is '$application_identifier'; expected '$ARC_TEAM_ID.$ARC_BUNDLE_ID'." >&2
        return 1
    fi
    if ! printf '%s\n' "$containers" | grep -Fq "$ARC_CONTAINER_ID"; then
        echo "Provisioning profile does not include CloudKit container '$ARC_CONTAINER_ID'." >&2
        return 1
    fi
    if ! printf '%s\n' "$services" | grep -Eq 'CloudKit|\*'; then
        echo "Provisioning profile does not permit CloudKit." >&2
        return 1
    fi
    if ! printf '%s\n' "$environments" | grep -Fq "$environment"; then
        echo "Provisioning profile does not permit the '$environment' CloudKit environment." >&2
        return 1
    fi
    if [ "$distribution" = "release" ] && [ "$provisions_all_devices" != "true" ]; then
        echo "Provisioning profile is not a Developer ID direct-distribution profile." >&2
        return 1
    fi
)

arc_assemble_app() {
    bin="$1"
    app="$2"

    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
    cp "$bin/ArcApp" "$app/Contents/MacOS/ArcApp"
    cp "$bin/arc" "$app/Contents/Helpers/arc"
    cp Resources/Info.plist "$app/Contents/Info.plist"
    cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
    for bundle in "$bin"/*.bundle; do
        [ -e "$bundle" ] && cp -R "$bundle" "$app/Contents/Resources/"
    done
}

arc_sign_app() {
    app="$1"
    identity="$2"
    profile="$3"
    entitlements="$4"
    mode="$5"

    arc_require_file "$profile"
    arc_require_file "$entitlements"
    cp "$profile" "$app/Contents/embedded.provisionprofile"

    if [ "$mode" = "release" ]; then
        codesign --force --options runtime --timestamp --sign "$identity" "$app/Contents/Helpers/arc"
        codesign --force --options runtime --timestamp --sign "$identity" --entitlements "$entitlements" "$app"
    else
        codesign --force --timestamp=none --sign "$identity" "$app/Contents/Helpers/arc"
        codesign --force --timestamp=none --sign "$identity" --entitlements "$entitlements" "$app"
    fi

    codesign --verify --strict --verbose=2 "$app/Contents/Helpers/arc"
    codesign --verify --deep --strict --verbose=2 "$app"
}
