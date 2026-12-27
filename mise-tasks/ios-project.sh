#!/usr/bin/env bash
#MISE description="Generate the iOS Xcode workspace from iOS/Project.swift (add --open to open it)"
set -euo pipefail

cd "${MISE_PROJECT_ROOT:-$(git rev-parse --show-toplevel)}"
. scripts/ios.sh

arc_ios_generate
if [[ "${1:-}" == "--open" ]]; then open "$ARC_IOS_WORKSPACE"; fi
