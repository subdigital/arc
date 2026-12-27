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
ln -s "$ROOT/scripts" scripts
ln -s "$ROOT/macOS" macOS
. scripts/project.sh

fail() {
    echo "signing_test: $*" >&2
    exit 1
}

assert_contains() {
    haystack="$1"
    needle="$2"
    printf '%s\n' "$haystack" | grep -Fq "$needle" || fail "expected output to contain: $needle"
}

# A real bundle with real ad hoc signatures, so the checks run against what codesign reports.
app="$TMP/Arc.app"
#   build_app <container> <profile> <entitlements> <codesign options...>
build_app() {
    app_container="$1"
    app_profile="$2"
    app_entitlements="$3"
    shift 3
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers"
    cp /usr/bin/true "$app/Contents/MacOS/ArcApp"
    cp /usr/bin/true "$app/Contents/Helpers/arc"
    plutil -create xml1 "$app/Contents/Info.plist"
    plutil -insert CFBundleExecutable -string ArcApp "$app/Contents/Info.plist"
    plutil -insert CFBundleIdentifier -string "${ARC_BUNDLE_ID:-org.example.local}" "$app/Contents/Info.plist"
    plutil -insert ArcCloudKitContainerIdentifier -string "$app_container" "$app/Contents/Info.plist"
    if [ -n "$app_profile" ]; then cp "$app_profile" "$app/Contents/embedded.provisionprofile"; fi
    codesign --force --sign - "$@" "$app/Contents/Helpers/arc" 2>/dev/null
    if [ -n "$app_entitlements" ]; then set -- "$@" --entitlements "$app_entitlements"; fi
    codesign --force --sign - "$@" "$app" 2>/dev/null
}

assert_rejected() {
    expected="$1"
    shift
    if output="$(arc_verify_mac_app "$@" 2>&1)"; then fail "accepted a bad build: $expected"; fi
    assert_contains "$output" "$expected"
}

arc_configure_development_signing
[ "$ARC_DEV_SIGN_MODE:$ARC_DEV_IDENTITY:$ARC_DEV_PROFILE" = 'adhoc:-:' ] || fail 'expected ad hoc signing by default'
build_app '' '' ''
arc_verify_mac_app "$app" adhoc '' || fail 'rejected a good ad hoc build'
build_app iCloud.org.example.arc '' ''
assert_rejected 'wrong CloudKit container' "$app" adhoc ''

if output="$(ARC_DEVELOPMENT_SIGNING=cloudkit arc_configure_development_signing 2>&1)"; then
    fail 'CloudKit signing unexpectedly succeeded without a team ID'
fi
assert_contains "$output" 'Set ARC_TEAM_ID'

mkdir .local
printf '%s\n' 'ARC_TEAM_ID=TESTTEAM01' 'ARC_BUNDLE_ID=org.example.arc' \
    'ARC_CONTAINER_ID=iCloud.org.example.arc' 'ARC_DEVELOPMENT_SIGNING=cloudkit' > .local/signing.env
. scripts/project.sh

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
    <key>UUID</key>
    <string>TEST-UUID</string>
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
release_profile="$TMP/release.provisionprofile"
write_profile "$release_profile" '2027-01-01T00:00:00Z' "$ARC_CONTAINER_ID" Production '<key>ProvisionsAllDevices</key><true/>'
arc_validate_profile "$release_profile" Production release
arc_expand_entitlements macOS/Development.entitlements > "$TMP/Development.entitlements"
arc_expand_entitlements macOS/Production.entitlements > "$TMP/Production.entitlements"

# The real signing code, with an ad hoc identity in place of a certificate.
build_app "$ARC_CONTAINER_ID" '' ''
arc_sign_mac_app "$app" - "$valid_override" development 2>/dev/null || fail 'could not sign a development build'
arc_verify_mac_app "$app" development "$valid_override" || fail 'signed a development build wrongly'
build_app "$ARC_CONTAINER_ID" '' ''
arc_sign_mac_app "$app" - "$release_profile" release 2>/dev/null || fail 'could not sign a release build'
arc_verify_mac_app "$app" release "$release_profile" || fail 'signed a release build wrongly'
if arc_sign_mac_app "$app" - "$TMP/missing.provisionprofile" release >/dev/null 2>&1; then fail 'signed without a profile'; fi

build_app "$ARC_CONTAINER_ID" "$valid_override" "$TMP/Development.entitlements"
arc_verify_mac_app "$app" development "$valid_override" || fail 'rejected a good development build'
assert_rejected 'must not have entitlements' "$app" adhoc ''
assert_rejected 'wrong environment entitlement' "$app" release "$valid_override"
if arc_verify_mac_app "$app" development "$release_profile" >/dev/null 2>&1; then fail 'accepted the wrong embedded profile'; fi

build_app "$ARC_CONTAINER_ID" "$release_profile" "$TMP/Production.entitlements" --options runtime
arc_verify_mac_app "$app" release "$release_profile" || fail 'rejected a good release build'
build_app "$ARC_CONTAINER_ID" "$release_profile" "$TMP/Production.entitlements"
assert_rejected 'does not enable the hardened runtime' "$app" release "$release_profile"
plutil -insert 'com\.apple\.security\.get-task-allow' -bool true "$TMP/Production.entitlements"
build_app "$ARC_CONTAINER_ID" "$release_profile" "$TMP/Production.entitlements" --options runtime
assert_rejected 'wrong debugging entitlement' "$app" release "$release_profile"
build_app iCloud.org.example.other "$valid_override" "$TMP/Development.entitlements"
assert_rejected 'wrong CloudKit container' "$app" development "$valid_override"

# Xcode signs ad hoc in every mode, and only CloudKit builds name a container.
xcodebuild() {
    printf '%s\n' "$@" > "$TMP/xcodebuild.arguments"
    return 1
}
arc_build_mac_app Debug "$TMP/out/Arc.app" - '' adhoc && fail 'a failed build succeeded'
if grep -q '^ARC_MAC_' "$TMP/xcodebuild.arguments"; then fail 'an ad hoc build named a CloudKit container'; fi
arc_build_mac_app Release "$TMP/out/Arc.app" 'Test Identity' "$release_profile" release && fail 'a failed build succeeded'
grep -Fqx -- "ARC_MAC_CONTAINER_ID=$ARC_CONTAINER_ID" "$TMP/xcodebuild.arguments" || fail 'the release build did not name its CloudKit container'
[ ! -e "$TMP/out/Arc.app" ] || fail 'a failed build left an app'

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
