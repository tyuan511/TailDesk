#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
sdk="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
swiftc -swift-version 6 -sdk "$sdk" -target "$(uname -m)-apple-macosx26.0" \
    TailDeskApp/Sources/TailDeskApp/Core/{UpdateChecker,UpdateInstaller,SoftwareUpdater,Localization}.swift \
    benchmarks/realworld_v2/update_tests.swift -o "$tmp/update-tests"
"$tmp/update-tests" "$@"
