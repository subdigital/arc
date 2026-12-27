#!/bin/sh

# Shared by the ios-* mise tasks. Entry points source this after changing to the repository root.
. scripts/signing.sh

ARC_IOS_WORKSPACE="iOS/ArcMobile.xcworkspace"
ARC_IOS_SCHEME="ArcMobile"
ARC_IOS_BUILD_DIR="${ARC_IOS_BUILD_DIR:-build/ios}"
ARC_IOS_SIMULATOR="${ARC_IOS_SIMULATOR:-iPhone 17 Pro}"
ARC_TESTFLIGHT_GROUP="${ARC_TESTFLIGHT_GROUP:-Internal}"
ARC_IOS_APP_STORE_PROFILE_NAME="${ARC_IOS_APP_STORE_PROFILE_NAME:-Arc iOS App Store}"

# Generates the Xcode workspace from iOS/Project.swift. It isn't checked in, so every ios-* task calls
# this first. Signing values from .local/signing.env go into the generated project, so Xcode and
# xcodebuild both sign with them. Without them it builds for the simulator only.
arc_ios_generate() {
    TUIST_ARC_TEAM_ID="${ARC_TEAM_ID:-}" \
    TUIST_ARC_BUNDLE_ID="${ARC_BUNDLE_ID:-com.example.arc}" \
    TUIST_ARC_CONTAINER_ID="${ARC_CONTAINER_ID:-iCloud.com.example.arc}" \
        tuist generate --no-open --path iOS
}

arc_ios_require_signing() {
    : "${ARC_TEAM_ID:?Set ARC_TEAM_ID in .local/signing.env or the environment.}"
    : "${ARC_BUNDLE_ID:?Set ARC_BUNDLE_ID in .local/signing.env or the environment.}"
    : "${ARC_CONTAINER_ID:?Set ARC_CONTAINER_ID in .local/signing.env or the environment.}"
}

# iPhone Duo shows an app built with an SDK older than iOS 27.1 in a smaller frame instead of full
# screen. Release builds must use Xcode 27.1 or later: select it with xcode-select or DEVELOPER_DIR.
arc_ios_require_release_sdk() {
    sdk="$(xcrun --sdk iphoneos --show-sdk-version)"
    if [ "$(printf '%s\n' 27.1 "$sdk" | sort -V | head -n 1)" != 27.1 ]; then
        echo "The iOS $sdk SDK predates iPhone Duo. Archive with Xcode 27.1 or later (xcode-select or DEVELOPER_DIR)." >&2
        return 1
    fi
}

# xcodebuild needs an Apple account to create or update provisioning profiles. Without one signed in
# to Xcode, set ARC_ASC_KEY_PATH, ARC_ASC_KEY_ID and ARC_ASC_KEY_ISSUER (an App Store Connect API key
# with the App Manager or Admin role) and the ios-* tasks pass it along.
arc_ios_auth_flags() {
    if [ -n "${ARC_ASC_KEY_PATH:-}" ]; then
        : "${ARC_ASC_KEY_ID:?Set ARC_ASC_KEY_ID with ARC_ASC_KEY_PATH.}"
        : "${ARC_ASC_KEY_ISSUER:?Set ARC_ASC_KEY_ISSUER with ARC_ASC_KEY_PATH.}"
        printf '%s\n' -authenticationKeyPath "$ARC_ASC_KEY_PATH" -authenticationKeyID "$ARC_ASC_KEY_ID" -authenticationKeyIssuerID "$ARC_ASC_KEY_ISSUER"
    fi
}

# Finds the active App Store profile for ARC_BUNDLE_ID (creating it with the newest Apple Distribution
# certificate if there is none), installs it, and prints its UUID. Uses the asc API key, so Xcode
# does not need a signed-in account.
arc_ios_app_store_profile() {
    profile_id="$(asc profiles list --name "$ARC_IOS_APP_STORE_PROFILE_NAME" --profile-type IOS_APP_STORE --profile-state ACTIVE --output json |
        python3 -c 'import json, sys; data = json.load(sys.stdin)["data"]; print(data[0]["id"] if data else "")')"
    if [ -z "$profile_id" ]; then
        bundle="$(asc bundle-ids list --identifier "$ARC_BUNDLE_ID" --output json |
            python3 -c 'import json, sys; print(json.load(sys.stdin)["data"][0]["id"])')"
        certificate="$(asc certificates list --certificate-type DISTRIBUTION --output json |
            python3 -c 'import json, sys; certs = json.load(sys.stdin)["data"]; print(max(certs, key=lambda c: c["attributes"]["expirationDate"])["id"])')"
        profile_id="$(asc profiles create --bundle "$bundle" --certificate "$certificate" --profile-type IOS_APP_STORE \
            --name "$ARC_IOS_APP_STORE_PROFILE_NAME" --output json |
            python3 -c 'import json, sys; print(json.load(sys.stdin)["data"]["id"])')"
    fi
    mkdir -p .local/signing
    profile=".local/signing/ArciOSAppStore.mobileprovision"
    rm -f "$profile"
    asc profiles download --id "$profile_id" --output "$profile" >/dev/null
    uuid="$(security cms -D -i "$profile" | plutil -extract UUID raw -o - -)"
    installed="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
    mkdir -p "$installed"
    cp "$profile" "$installed/$uuid.mobileprovision"
    printf '%s\n' "$uuid"
}

# Prints the identifier of the newest installed simulator named ARC_IOS_SIMULATOR. A name alone
# means OS=latest to xcodebuild, which fails when the newest runtime lacks that device.
arc_ios_simulator_id() {
    xcrun simctl list devices available --json | ARC_IOS_SIMULATOR="$ARC_IOS_SIMULATOR" python3 -c '
import json, os, re, sys
name = os.environ["ARC_IOS_SIMULATOR"]
found = []
for runtime, devices in json.load(sys.stdin)["devices"].items():
    match = re.search(r"iOS-(\d+)-(\d+)", runtime)
    if not match:
        continue
    for device in devices:
        if device["name"] == name:
            found.append(((int(match[1]), int(match[2])), device["udid"]))
if not found:
    sys.exit(f"No available simulator named {name}. Set ARC_IOS_SIMULATOR to one from: xcrun simctl list devices available")
print(max(found)[1])
'
}
