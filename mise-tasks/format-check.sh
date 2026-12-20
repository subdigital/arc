#!/usr/bin/env bash
#MISE description="Check Swift style without modifying files (optionally pass paths)"
set -euo pipefail

cd "${MISE_PROJECT_ROOT:-$(git rev-parse --show-toplevel)}"
exec scripts/format.sh --check "$@"
