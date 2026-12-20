#!/usr/bin/env bash
#MISE description="Format Swift sources (optionally pass file or directory paths)"
set -euo pipefail

cd "${MISE_PROJECT_ROOT:-$(git rev-parse --show-toplevel)}"
exec scripts/format.sh "$@"
