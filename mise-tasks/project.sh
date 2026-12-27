#!/usr/bin/env bash
#MISE description="Generate Arc.xcworkspace from Project.swift (add --open to open it in Xcode)"
set -euo pipefail

cd "${MISE_PROJECT_ROOT:-$(git rev-parse --show-toplevel)}"
. scripts/project.sh

arc_generate
if [[ "${1:-}" == "--open" ]]; then open "$ARC_WORKSPACE"; fi
