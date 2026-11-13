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
. "$ROOT/scripts/signing.sh"

system_profiler_output="$TMP/system-profiler-output"
printf '%s\n' '      Provisioning UDID: TEST-MAC' > "$system_profiler_output"
_arc_system_profiler() {
    cat "$system_profiler_output"
}

fail() {
    echo "signing_test: $*" >&2
    exit 1
}

assert_contains() {
    haystack="$1"
    needle="$2"
    printf '%s\n' "$haystack" | grep -Fq "$needle" || fail "expected output to contain: $needle"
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
    <array><string>C2K3864N2N</string></array>
    <key>Entitlements</key>
    <dict>
        <key>com.apple.application-identifier</key>
        <string>C2K3864N2N.com.ficklebits.arc</string>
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
write_profile "$valid_override" '2027-01-01T00:00:00Z' 'iCloud.com.ficklebits.arc' Development "$device_list"
ARC_DEVELOPMENT_PROVISIONING_PROFILE="$valid_override"
export ARC_DEVELOPMENT_PROVISIONING_PROFILE
resolved="$(arc_resolve_development_profile)"
[ "$resolved" = "$valid_override" ] || fail "valid override was not preserved"
[ "$(arc_host_provisioning_udid)" = "TEST-MAC" ] || fail "inherited ARC_HOST_PROVISIONING_UDID changed public host resolution"

installed_fallback="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/valid.provisionprofile"
write_profile "$installed_fallback" '2027-01-01T00:00:00Z' 'iCloud.com.ficklebits.arc' Development "$device_list"
expired_override="$TMP/expired.provisionprofile"
write_profile "$expired_override" '2025-01-01T00:00:00Z' 'iCloud.com.ficklebits.arc' Development "$device_list"
ARC_DEVELOPMENT_PROVISIONING_PROFILE="$expired_override"
if output="$(arc_resolve_development_profile 2>&1)"; then
    fail "expired explicit override unexpectedly fell back to an installed profile"
fi
assert_contains "$output" 'ARC_DEVELOPMENT_PROVISIONING_PROFILE is not a valid Arc development profile'
assert_contains "$output" 'Provisioning profile expired at 2025-01-01T00:00:00Z'

other_mac_override="$TMP/other-mac.provisionprofile"
write_profile "$other_mac_override" '2027-01-01T00:00:00Z' 'iCloud.com.ficklebits.arc' Development "$other_device_list"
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
write_profile "$profiles/z-valid.provisionprofile" '2028-01-01T00:00:00Z' 'iCloud.com.ficklebits.arc' Development "$device_list"
write_profile "$profiles/a-other-mac.provisionprofile" '2028-01-01T00:00:00Z' 'iCloud.com.ficklebits.arc' Development "$other_device_list"
write_profile "$profiles/b-valid.provisionprofile" '2027-01-01T00:00:00Z' 'iCloud.com.ficklebits.arc' Development "$device_list"
write_profile "$profiles/0-wrong-container.provisionprofile" '2029-01-01T00:00:00Z' 'iCloud.com.ficklebits.arc.extra' Development "$device_list"
write_profile "$profiles/1-distribution.provisionprofile" '2029-01-01T00:00:00Z' 'iCloud.com.ficklebits.arc' Development ''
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
