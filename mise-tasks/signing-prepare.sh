#!/usr/bin/env bash
#MISE description="Resolve a valid Developer ID provisioning profile into the local signing cache"
set -euo pipefail

cd "${MISE_PROJECT_ROOT:-$(git rev-parse --show-toplevel)}"
. scripts/signing.sh

arc_require_cloudkit_config
profile="$ARC_RELEASE_PROVISIONING_PROFILE"
profile_name="${ARC_RELEASE_PROFILE_NAME:-}"
mkdir -p "$(dirname "$profile")"

if [[ -f "$profile" ]] && arc_validate_profile "$profile" Production release >/dev/null 2>&1; then
    echo "Using cached Developer ID provisioning profile: $profile"
    exit 0
fi

shopt -s nullglob
installed_profiles=(
    "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/"*.provisionprofile
    "$HOME/Library/MobileDevice/Provisioning Profiles/"*.provisionprofile
)

for candidate in "${installed_profiles[@]}"; do
    if arc_validate_profile "$candidate" Production release >/dev/null 2>&1; then
        cp "$candidate" "$profile"
        echo "Cached installed Developer ID provisioning profile at: $profile"
        exit 0
    fi
done

tmp_list="$(mktemp -t arc-profiles)"
tmp_profile="$(mktemp -t arc-profile).provisionprofile"
trap 'rm -f "$tmp_list" "$tmp_profile"' EXIT

if [[ -n "$profile_name" ]] && command -v asc >/dev/null 2>&1 && \
    asc profiles list --profile-type MAC_APP_DIRECT --profile-state ACTIVE --paginate --output json > "$tmp_list"; then
    while IFS= read -r profile_id; do
        [[ -n "$profile_id" ]] || continue
        if asc profiles download --id "$profile_id" --output "$tmp_profile" >/dev/null && \
            arc_validate_profile "$tmp_profile" Production release >/dev/null 2>&1; then
            mv "$tmp_profile" "$profile"
            echo "Downloaded '$profile_name' to: $profile"
            exit 0
        fi
    done < <(jq -r --arg name "$profile_name" '.data[]? | select(.attributes.name == $name) | .id' "$tmp_list")
fi

cat >&2 <<EOF
No valid Developer ID provisioning profile was found.

Install a matching profile, place it at $profile, or set ARC_RELEASE_PROFILE_NAME
for automatic download of a matching active ASC MAC_APP_DIRECT profile.

The profile must belong to team $ARC_TEAM_ID, use $ARC_BUNDLE_ID, include
$ARC_CONTAINER_ID, and permit the Production CloudKit environment.
EOF
exit 1
