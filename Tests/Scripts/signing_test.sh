#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d -t arc-signing-tests)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/security" <<'SCRIPT'
#!/bin/sh
[ "$1" = cms ] && [ "$2" = -D ] && [ "$3" = -i ]
cat "$4"
SCRIPT
chmod +x "$TMP/security"

cat > "$TMP/date" <<'SCRIPT'
#!/bin/sh
printf '%s\n' '2026-01-01T00:00:00Z'
SCRIPT
chmod +x "$TMP/date"

ARC_SECURITY_TOOL="$TMP/security"
ARC_DATE_TOOL="$TMP/date"
export ARC_SECURITY_TOOL ARC_DATE_TOOL
cd "$TMP"
unset ARC_DEVELOPMENT_SIGNING ARC_DEVELOPMENT_PROVISIONING_PROFILE ARC_TEAM_ID ARC_BUNDLE_ID ARC_CONTAINER_ID
. "$ROOT/scripts/signing.sh"

fail() {
    echo "signing_test: $*" >&2
    exit 1
}

assert_contains() {
    haystack="$1"
    needle="$2"
    printf '%s\n' "$haystack" | grep -Fq "$needle" || fail "expected output to contain: $needle"
}

app="$TMP/Arc.app"
mkdir -p "$app/Contents/Helpers"
cp "$ROOT/Resources/Info.plist" "$app/Contents/Info.plist"

# Capture the entitlements passed to codesign without requiring an Apple certificate.
codesign() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --entitlements ]; then
            cp "$2" "$TMP/signed.entitlements"
            return
        fi
        shift
    done
}

arc_configure_development_signing
[ "$ARC_DEV_SIGN_MODE:$ARC_DEV_IDENTITY:$ARC_DEV_PROFILE" = 'adhoc:-:' ] || fail 'expected ad hoc signing by default'
arc_sign_app "$app" "$ARC_DEV_IDENTITY" "$ARC_DEV_PROFILE" "$ARC_DEV_SIGN_MODE"
[ ! -e "$TMP/signed.entitlements" ] || fail 'ad hoc signing unexpectedly passed entitlements'
[ ! -e "$app/Contents/embedded.provisionprofile" ] || fail 'ad hoc signing embedded a profile'
if plutil -extract ArcCloudKitContainerIdentifier raw -o - "$app/Contents/Info.plist" >/dev/null 2>&1; then
    fail 'ad hoc bundle unexpectedly configured CloudKit'
fi

if output="$(ARC_DEVELOPMENT_SIGNING=cloudkit arc_configure_development_signing 2>&1)"; then
    fail 'CloudKit signing unexpectedly succeeded without a team ID'
fi
assert_contains "$output" 'Set ARC_TEAM_ID'

mkdir .local
printf '%s\n' 'ARC_TEAM_ID=TESTTEAM01' 'ARC_BUNDLE_ID=org.example.arc' \
    'ARC_CONTAINER_ID=iCloud.org.example.arc' 'ARC_DEVELOPMENT_SIGNING=cloudkit' > .local/signing.env
. "$ROOT/scripts/signing.sh"

system_profiler_output="$TMP/system-profiler-output"
printf '%s\n' '      Provisioning UDID: TEST-MAC' > "$system_profiler_output"
_arc_system_profiler() {
    cat "$system_profiler_output"
}

write_profile() {
    path="$1"
    expiration="$2"
    container="$3"
    environment="$4"
    devices="$5"

    mkdir -p "$(dirname "$path")"
    cat > "$path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>ExpirationDate</key>
    <date>$expiration</date>
    <key>TeamIdentifier</key>
    <array><string>$ARC_TEAM_ID</string></array>
    <key>Entitlements</key>
    <dict>
        <key>com.apple.application-identifier</key>
        <string>$ARC_TEAM_ID.$ARC_BUNDLE_ID</string>
        <key>com.apple.developer.icloud-container-identifiers</key>
        <array><string>$container</string></array>
        <key>com.apple.developer.icloud-services</key>
        <string>CloudKit</string>
        <key>com.apple.developer.icloud-container-environment</key>
        <array><string>$environment</string></array>
    </dict>
    $devices
</dict>
</plist>
EOF
}

device_list='<key>ProvisionedDevices</key><array><string>TEST-MAC</string></array>'
other_device_list='<key>ProvisionedDevices</key><array><string>OTHER-MAC</string></array>'

ARC_HOST_PROVISIONING_UDID="DEFINITELY-NOT-THIS-MAC"
export ARC_HOST_PROVISIONING_UDID

HOME="$TMP/override-home"
export HOME
mkdir -p "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
valid_override="$TMP/valid override.provisionprofile"
write_profile "$valid_override" '2027-01-01T00:00:00Z' "$ARC_CONTAINER_ID" Development "$device_list"
ARC_DEVELOPMENT_PROVISIONING_PROFILE="$valid_override"
export ARC_DEVELOPMENT_PROVISIONING_PROFILE
resolved="$(arc_resolve_development_profile)"
[ "$resolved" = "$valid_override" ] || fail "valid override was not preserved"
[ "$(arc_host_provisioning_udid)" = "TEST-MAC" ] || fail "inherited ARC_HOST_PROVISIONING_UDID changed public host resolution"

arc_configure_development_signing
[ "$ARC_DEV_SIGN_MODE:$ARC_DEV_PROFILE" = "development:$valid_override" ] || fail 'local config did not enable CloudKit signing'
for mode in development release; do
    cp "$ROOT/Resources/Info.plist" "$app/Contents/Info.plist"
    case "$mode" in
        development) environment=Development; signing_profile="$valid_override" ;;
        release)
            environment=Production
            signing_profile="$TMP/release.provisionprofile"
            write_profile "$signing_profile" '2027-01-01T00:00:00Z' "$ARC_CONTAINER_ID" Production '<key>ProvisionsAllDevices</key><true/>'
            arc_validate_profile "$signing_profile" Production release
            ;;
    esac
    arc_sign_app "$app" 'Test Identity' "$signing_profile" "$mode"
    cmp "$signing_profile" "$app/Contents/embedded.provisionprofile" || fail 'wrong embedded profile'
    [ "$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist")" = "$ARC_BUNDLE_ID" ] || fail 'wrong bundle ID'
    [ "$(plutil -extract ArcCloudKitContainerIdentifier raw -o - "$app/Contents/Info.plist")" = "$ARC_CONTAINER_ID" ] || fail 'wrong bundle container'
    [ "$(plutil -extract 'com\.apple\.application-identifier' raw -o - "$TMP/signed.entitlements")" = "$ARC_TEAM_ID.$ARC_BUNDLE_ID" ] || fail 'wrong application entitlement'
    [ "$(plutil -extract 'com\.apple\.developer\.team-identifier' raw -o - "$TMP/signed.entitlements")" = "$ARC_TEAM_ID" ] || fail 'wrong team entitlement'
    [ "$(plutil -extract 'com\.apple\.developer\.icloud-container-identifiers.0' raw -o - "$TMP/signed.entitlements")" = "$ARC_CONTAINER_ID" ] || fail 'wrong container entitlement'
    [ "$(plutil -extract 'com\.apple\.developer\.icloud-container-environment' raw -o - "$TMP/signed.entitlements")" = "$environment" ] || fail 'wrong environment entitlement'
    if debug_entitlement="$(plutil -extract 'com\.apple\.security\.get-task-allow' raw -o - "$TMP/signed.entitlements" 2>/dev/null)"; then
        [ "$mode:$debug_entitlement" = 'development:true' ] || fail 'unexpected debugging entitlement'
    elif [ "$mode" = development ]; then
        fail 'missing development debugging entitlement'
    fi
done

installed_fallback="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/valid.provisionprofile"
write_profile "$installed_fallback" '2027-01-01T00:00:00Z' "$ARC_CONTAINER_ID" Development "$device_list"
expired_override="$TMP/expired.provisionprofile"
write_profile "$expired_override" '2025-01-01T00:00:00Z' "$ARC_CONTAINER_ID" Development "$device_list"
ARC_DEVELOPMENT_PROVISIONING_PROFILE="$expired_override"
if output="$(arc_resolve_development_profile 2>&1)"; then
    fail "expired explicit override unexpectedly fell back to an installed profile"
fi
assert_contains "$output" 'ARC_DEVELOPMENT_PROVISIONING_PROFILE is not a valid Arc development profile'
assert_contains "$output" 'Provisioning profile expired at 2025-01-01T00:00:00Z'

other_mac_override="$TMP/other-mac.provisionprofile"
write_profile "$other_mac_override" '2027-01-01T00:00:00Z' "$ARC_CONTAINER_ID" Development "$other_device_list"
ARC_DEVELOPMENT_PROVISIONING_PROFILE="$other_mac_override"
if output="$(arc_resolve_development_profile 2>&1)"; then
    fail "other-Mac explicit override unexpectedly fell back to an installed profile"
fi
assert_contains "$output" 'ARC_DEVELOPMENT_PROVISIONING_PROFILE is not a valid Arc development profile'
assert_contains "$output" "does not authorize this Mac's Provisioning UDID 'TEST-MAC'"

unset ARC_DEVELOPMENT_PROVISIONING_PROFILE
HOME="$TMP/discovery-home"
export HOME
profiles="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
write_profile "$profiles/z-valid.provisionprofile" '2028-01-01T00:00:00Z' "$ARC_CONTAINER_ID" Development "$device_list"
write_profile "$profiles/a-other-mac.provisionprofile" '2028-01-01T00:00:00Z' "$ARC_CONTAINER_ID" Development "$other_device_list"
write_profile "$profiles/b-valid.provisionprofile" '2027-01-01T00:00:00Z' "$ARC_CONTAINER_ID" Development "$device_list"
write_profile "$profiles/0-wrong-container.provisionprofile" '2029-01-01T00:00:00Z' "$ARC_CONTAINER_ID.extra" Development "$device_list"
write_profile "$profiles/1-distribution.provisionprofile" '2029-01-01T00:00:00Z' "$ARC_CONTAINER_ID" Development ''
resolved="$(arc_resolve_development_profile)"
[ "$resolved" = "$profiles/b-valid.provisionprofile" ] || fail "discovery did not skip the other-Mac profile or was not deterministic: $resolved"

malformed="$TMP/malformed.provisionprofile"
printf '%s\n' 'not a plist' > "$malformed"
if output="$(arc_validate_profile "$malformed" Development development 2>&1)"; then
    fail "malformed profile unexpectedly passed validation"
fi
assert_contains "$output" 'Provisioning profile has no valid expiration date'

_arc_system_profiler() {
    return 1
}
if output="$(arc_validate_profile "$valid_override" Development development 2>&1)"; then
    fail "profile validation unexpectedly passed when system_profiler was unavailable"
fi
assert_contains "$output" "Could not determine this Mac's Provisioning UDID with system_profiler"

_arc_system_profiler() {
    printf '%s\n' '      Hardware UUID: NOT-A-PROVISIONING-UDID'
}
if output="$(arc_validate_profile "$valid_override" Development development 2>&1)"; then
    fail "profile validation unexpectedly passed with malformed system_profiler output"
fi
assert_contains "$output" "Could not determine this Mac's Provisioning UDID with system_profiler"

HOME="$TMP/empty-home"
export HOME
if output="$(arc_resolve_development_profile 2>&1)"; then
    fail "profile discovery unexpectedly succeeded in an empty home"
fi
assert_contains "$output" 'No valid Arc Apple Development provisioning profile was found'
assert_contains "$output" 'authorize this Mac'

printf '%s\n' 'signing_test: all checks passed'
