#!/bin/sh

# Entry points source this after changing to the repository root.
if [ -f .local/signing.env ]; then
    . ./.local/signing.env
fi

ARC_NOTARY_KEYCHAIN_PROFILE="${ARC_NOTARY_KEYCHAIN_PROFILE:-ARC_NOTARY}"
ARC_RELEASE_PROVISIONING_PROFILE="${ARC_RELEASE_PROVISIONING_PROFILE:-.local/signing/ArcDeveloperID.provisionprofile}"

ARC_SECURITY_TOOL="${ARC_SECURITY_TOOL:-security}"
ARC_PLISTBUDDY_TOOL="${ARC_PLISTBUDDY_TOOL:-/usr/libexec/PlistBuddy}"
ARC_PLUTIL_TOOL="${ARC_PLUTIL_TOOL:-plutil}"
ARC_DATE_TOOL="${ARC_DATE_TOOL:-date}"

arc_require_file() {
    if [ ! -f "$1" ]; then
        echo "Required file not found: $1" >&2
        return 1
    fi
}

arc_plist_value_is() {
    value="$1"
    expected="$2"

    printf '%s\n' "$value" |
        sed 's/^[[:space:]]*//; s/[[:space:]]*$//' |
        grep -Fxq "$expected"
}

arc_plist_array_has_value() {
    value="$1"
    expected="$2"

    printf '%s\n' "$value" |
        sed 's/^[[:space:]]*//; s/[[:space:]]*$//' |
        grep -Fxq "$expected"
}

# Shell tests replace this function after sourcing; public bundle/dev entry points always use this definition.
_arc_system_profiler() {
    /usr/sbin/system_profiler "$@"
}

arc_host_provisioning_udid() (
    host_udid="$(
        _arc_system_profiler SPHardwareDataType 2>/dev/null |
            awk -F ':' '/^[[:space:]]*Provisioning UDID:/ && !found { value=$2; sub(/^[[:space:]]*/, "", value); sub(/[[:space:]]*$/, "", value); print value; found=1 }'
    )"
    if [ -z "$host_udid" ]; then
        echo "Could not determine this Mac's Provisioning UDID with system_profiler." >&2
        return 1
    fi
    printf '%s\n' "$host_udid"
)

arc_validate_profile() (
    profile="$1"
    environment="$2"
    distribution="${3:-any}"
    profile_plist="$(mktemp -t arc-profile)"
    trap 'rm -f "$profile_plist"' EXIT

    if [ ! -f "$profile" ]; then
        echo "Provisioning profile not found: $profile" >&2
        return 1
    fi
    if ! "$ARC_SECURITY_TOOL" cms -D -i "$profile" > "$profile_plist" 2>/dev/null; then
        echo "Could not decode provisioning profile: $profile" >&2
        return 1
    fi

    team_id="$("$ARC_PLISTBUDDY_TOOL" -c 'Print :TeamIdentifier:0' "$profile_plist" 2>/dev/null || true)"
    application_identifier="$("$ARC_PLISTBUDDY_TOOL" -c 'Print :Entitlements:com.apple.application-identifier' "$profile_plist" 2>/dev/null || true)"
    containers="$("$ARC_PLISTBUDDY_TOOL" -c 'Print :Entitlements:com.apple.developer.icloud-container-identifiers' "$profile_plist" 2>/dev/null || true)"
    services="$("$ARC_PLISTBUDDY_TOOL" -c 'Print :Entitlements:com.apple.developer.icloud-services' "$profile_plist" 2>/dev/null || true)"
    environments="$("$ARC_PLISTBUDDY_TOOL" -c 'Print :Entitlements:com.apple.developer.icloud-container-environment' "$profile_plist" 2>/dev/null || true)"
    provisioned_devices="$("$ARC_PLISTBUDDY_TOOL" -c 'Print :ProvisionedDevices' "$profile_plist" 2>/dev/null || true)"
    provisions_all_devices="$("$ARC_PLISTBUDDY_TOOL" -c 'Print :ProvisionsAllDevices' "$profile_plist" 2>/dev/null || true)"
    expiration_date="$("$ARC_PLUTIL_TOOL" -extract ExpirationDate raw -o - "$profile_plist" 2>/dev/null || true)"

    case "$expiration_date" in
        ????-??-??T??:??:??Z) ;;
        *)
            echo "Provisioning profile has no valid expiration date." >&2
            return 1
            ;;
    esac
    case "$expiration_date" in
        *[!0-9TZ:-]*)
            echo "Provisioning profile has no valid expiration date." >&2
            return 1
            ;;
    esac

    current_date="$("$ARC_DATE_TOOL" -u '+%Y-%m-%dT%H:%M:%SZ')"
    first_date="$(printf '%s\n%s\n' "$expiration_date" "$current_date" | LC_ALL=C sort | sed -n '1p')"
    if [ "$expiration_date" = "$current_date" ] || [ "$first_date" = "$expiration_date" ]; then
        echo "Provisioning profile expired at $expiration_date." >&2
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
    if ! arc_plist_array_has_value "$containers" "$ARC_CONTAINER_ID"; then
        echo "Provisioning profile does not include CloudKit container '$ARC_CONTAINER_ID'." >&2
        return 1
    fi
    if ! arc_plist_value_is "$services" CloudKit && ! arc_plist_value_is "$services" '*'; then
        echo "Provisioning profile does not permit CloudKit." >&2
        return 1
    fi
    if ! arc_plist_array_has_value "$environments" "$environment"; then
        echo "Provisioning profile does not permit the '$environment' CloudKit environment." >&2
        return 1
    fi
    if [ "$distribution" = "development" ]; then
        if ! host_udid="$(arc_host_provisioning_udid)"; then
            return 1
        fi
        if ! arc_plist_array_has_value "$provisioned_devices" "$host_udid"; then
            echo "Provisioning profile does not authorize this Mac's Provisioning UDID '$host_udid'." >&2
            return 1
        fi
    fi
    if [ "$distribution" = "release" ] && [ "$provisions_all_devices" != "true" ]; then
        echo "Provisioning profile is not a Developer ID direct-distribution profile." >&2
        return 1
    fi
)

arc_require_cloudkit_config() {
    : "${ARC_TEAM_ID:?Set ARC_TEAM_ID in .local/signing.env or the environment.}"
    : "${ARC_BUNDLE_ID:?Set ARC_BUNDLE_ID in .local/signing.env or the environment.}"
    : "${ARC_CONTAINER_ID:?Set ARC_CONTAINER_ID in .local/signing.env or the environment.}"
}

arc_configure_development_signing() {
    case "${ARC_DEVELOPMENT_SIGNING:-adhoc}" in
        adhoc)
            ARC_DEV_SIGN_MODE=adhoc
            ARC_DEV_IDENTITY=-
            ARC_DEV_PROFILE=
            ;;
        cloudkit)
            ARC_DEV_SIGN_MODE=development
            ARC_DEV_IDENTITY="${ARC_DEVELOPMENT_SIGNING_IDENTITY:-Apple Development}"
            arc_require_cloudkit_config
            ARC_DEV_PROFILE="$(arc_resolve_development_profile)" || return 1
            ;;
        *)
            echo 'ARC_DEVELOPMENT_SIGNING must be adhoc or cloudkit.' >&2
            return 1
            ;;
    esac
}

arc_resolve_development_profile() {
    if [ -n "${ARC_DEVELOPMENT_PROVISIONING_PROFILE:-}" ]; then
        if arc_validate_profile "$ARC_DEVELOPMENT_PROVISIONING_PROFILE" Development development >/dev/null 2>&1; then
            printf '%s\n' "$ARC_DEVELOPMENT_PROVISIONING_PROFILE"
            return 0
        fi
        echo "ARC_DEVELOPMENT_PROVISIONING_PROFILE is not a valid Arc development profile:" >&2
        echo "  $ARC_DEVELOPMENT_PROVISIONING_PROFILE" >&2
        arc_validate_profile "$ARC_DEVELOPMENT_PROVISIONING_PROFILE" Development development >&2
        return 1
    fi

    selected="$(
        for directory in \
            "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" \
            "$HOME/Library/MobileDevice/Provisioning Profiles"
        do
            for candidate in "$directory"/*.provisionprofile "$directory"/*.mobileprovision; do
                [ -f "$candidate" ] || continue
                if arc_validate_profile "$candidate" Development development >/dev/null 2>&1; then
                    printf '%s\n' "$candidate"
                fi
            done
        done | LC_ALL=C sort | sed -n '1p'
    )"
    if [ -n "$selected" ]; then
        printf '%s\n' "$selected"
        return 0
    fi

    cat >&2 <<EOF
No valid Arc Apple Development provisioning profile was found.

Install a macOS development profile for $ARC_BUNDLE_ID through Xcode, or set
ARC_DEVELOPMENT_PROVISIONING_PROFILE explicitly. The profile must be unexpired,
belong to team $ARC_TEAM_ID, authorize this Mac, include $ARC_CONTAINER_ID,
and permit the Development CloudKit environment.
EOF
    return 1
}

# Prints an entitlements file from macOS/ with its $(...) values filled in, like Xcode does.
arc_expand_entitlements() {
    sed -e "s/\$(ARC_TEAM_ID)/$ARC_TEAM_ID/g" -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/$ARC_BUNDLE_ID/g" \
        -e "s/\$(ARC_CONTAINER_ID)/$ARC_CONTAINER_ID/g" "$1"
}

# Signs a built Mac app for CloudKit. Signing is development or release.
#   arc_sign_mac_app <app> <identity> <profile> <signing>
arc_sign_mac_app() (
    app="$1"
    identity="$2"
    profile="$3"
    case "$4" in
        development) source=macOS/Development.entitlements; set -- --timestamp=none ;;
        release) source=macOS/Production.entitlements; set -- --options runtime --timestamp ;;
        *) echo "Unknown signing mode: $4" >&2; return 1 ;;
    esac

    arc_require_cloudkit_config
    arc_require_file "$profile" || return 1
    entitlements="$(mktemp -t arc-entitlements)" || return 1
    trap 'rm -f "$entitlements"' EXIT
    arc_expand_entitlements "$source" > "$entitlements" || return 1
    cp "$profile" "$app/Contents/embedded.provisionprofile" || return 1
    # Inside out: the app's signature covers the tool. The tool gets no entitlements, because macOS kills a
    # tool that has them without a profile.
    codesign --force "$@" --sign "$identity" "$app/Contents/Helpers/arc" &&
        codesign --force "$@" --entitlements "$entitlements" --sign "$identity" "$app"
)

arc_plist_string() {
    "$ARC_PLUTIL_TOOL" -extract "$1" raw -o - "$2" 2>/dev/null || true
}

arc_expect() {
    if [ "$2" != "$3" ]; then
        echo "The built app has the wrong $1: '$2'; expected '$3'." >&2
        return 1
    fi
}

# Checks what a built Mac app is really signed with, before anything uses or notarizes it.
# Signing is adhoc, development or release.
arc_verify_mac_app() (
    app="$1"
    signing="$2"
    profile="$3"
    info="$app/Contents/Info.plist"
    helper="$app/Contents/Helpers/arc"

    codesign --verify --strict "$helper" && codesign --verify --deep --strict "$app" || return 1
    if [ -n "${ARC_BUNDLE_ID:-}" ]; then
        arc_expect 'bundle ID' "$(arc_plist_string CFBundleIdentifier "$info")" "$ARC_BUNDLE_ID" || return 1
    fi

    entitlements="$(mktemp -t arc-entitlements)" || return 1
    trap 'rm -f "$entitlements"' EXIT
    codesign -d --entitlements - --xml "$helper" > "$entitlements" 2>/dev/null || return 1
    if [ -s "$entitlements" ]; then
        echo "The arc command-line tool must not have entitlements." >&2
        return 1
    fi
    codesign -d --entitlements - --xml "$app" > "$entitlements" 2>/dev/null || return 1

    if [ "$signing" = adhoc ]; then
        # macOS refuses to launch an ad hoc app with iCloud entitlements.
        if [ -s "$entitlements" ] || [ -e "$app/Contents/embedded.provisionprofile" ]; then
            echo "An ad hoc build must not have entitlements or a provisioning profile." >&2
            return 1
        fi
        arc_expect 'CloudKit container' "$(arc_plist_string ArcCloudKitContainerIdentifier "$info")" ''
        return
    fi

    case "$signing" in
        development) environment=Development; debugging=true ;;
        release) environment=Production; debugging= ;;
        *) echo "Unknown signing mode: $signing" >&2; return 1 ;;
    esac
    cmp "$profile" "$app/Contents/embedded.provisionprofile" || return 1
    arc_expect 'CloudKit container' "$(arc_plist_string ArcCloudKitContainerIdentifier "$info")" "$ARC_CONTAINER_ID" &&
        arc_expect 'application entitlement' "$(arc_plist_string 'com\.apple\.application-identifier' "$entitlements")" "$ARC_TEAM_ID.$ARC_BUNDLE_ID" &&
        arc_expect 'team entitlement' "$(arc_plist_string 'com\.apple\.developer\.team-identifier' "$entitlements")" "$ARC_TEAM_ID" &&
        arc_expect 'container entitlement' "$(arc_plist_string 'com\.apple\.developer\.icloud-container-identifiers.0' "$entitlements")" "$ARC_CONTAINER_ID" &&
        arc_expect 'service entitlement' "$(arc_plist_string 'com\.apple\.developer\.icloud-services.0' "$entitlements")" CloudKit &&
        arc_expect 'environment entitlement' "$(arc_plist_string 'com\.apple\.developer\.icloud-container-environment' "$entitlements")" "$environment" &&
        arc_expect 'debugging entitlement' "$(arc_plist_string 'com\.apple\.security\.get-task-allow' "$entitlements")" "$debugging" || return 1
    if [ "$signing" = release ]; then
        for code in "$app" "$helper"; do
            if ! codesign -dv --verbose=4 "$code" 2>&1 | grep -E 'flags=.*runtime' >/dev/null; then
                echo "The release signature of $code does not enable the hardened runtime." >&2
                return 1
            fi
        done
    fi
)
