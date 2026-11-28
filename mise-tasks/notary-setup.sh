#!/usr/bin/env bash
#MISE description="Store Arc notarization credentials in the login keychain"
set -euo pipefail

cd "${MISE_PROJECT_ROOT:-$(git rev-parse --show-toplevel)}"
. scripts/signing.sh
: "${ARC_TEAM_ID:?Set ARC_TEAM_ID in .local/signing.env or the environment.}"

if [[ -z "${ARC_NOTARY_APPLE_ID:-}" ]]; then
    read -r -p "Apple Account email: " ARC_NOTARY_APPLE_ID
fi

xcrun notarytool store-credentials "$ARC_NOTARY_KEYCHAIN_PROFILE" \
    --apple-id "$ARC_NOTARY_APPLE_ID" \
    --team-id "$ARC_TEAM_ID"
