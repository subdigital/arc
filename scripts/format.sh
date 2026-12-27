#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

mode=format
options=(--in-place)
if [[ "${1:-}" == "--check" ]]; then
    mode=lint
    options=(--strict)
    shift
fi

# Limit traversal to our sources, never .build, build, or downloaded dependencies.
if [[ $# -eq 0 ]]; then
    set -- Package.swift Project.swift Tuist.swift Sources Tests macOS iOS scripts
fi

exec xcrun swift-format "$mode" "${options[@]}" \
    --configuration .swift-format --recursive "$@"
