#!/usr/bin/env bash
#MISE description="Store Arc notarization credentials in the login keychain"
set -euo pipefail

if [[ -z "${ARC_NOTARY_APPLE_ID:-}" ]]; then
    read -r -p "Apple Account email: " ARC_NOTARY_APPLE_ID
fi

xcrun notarytool store-credentials "$ARC_NOTARY_KEYCHAIN_PROFILE" \
    --apple-id "$ARC_NOTARY_APPLE_ID" \
    --team-id C2K3864N2N
