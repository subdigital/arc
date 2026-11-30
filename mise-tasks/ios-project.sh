#!/usr/bin/env bash
#MISE description="Regenerate iOS/ArcMobile.xcodeproj from iOS/project.yml (needs xcodegen)"
set -euo pipefail

cd "${MISE_PROJECT_ROOT:-$(git rev-parse --show-toplevel)}"
xcodegen generate --spec iOS/project.yml
