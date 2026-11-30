#!/usr/bin/env bash
#MISE description="Build the iOS app for the simulator and run its UI tests"
set -euo pipefail

cd "${MISE_PROJECT_ROOT:-$(git rev-parse --show-toplevel)}"
. scripts/ios.sh

arc_ios_configure_if_possible
simulator="$(arc_ios_simulator_id)"
xcodebuild test \
    -project "$ARC_IOS_PROJECT" \
    -scheme "$ARC_IOS_SCHEME" \
    -destination "platform=iOS Simulator,id=$simulator" \
    -derivedDataPath "$ARC_IOS_BUILD_DIR/DerivedData" \
    FIDDLESTICKS_GIT_COMMIT="$(git describe --always --dirty --abbrev=12)" \
    -quiet
