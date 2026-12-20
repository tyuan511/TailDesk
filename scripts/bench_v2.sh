#!/usr/bin/env bash
# Build the standalone replay from current sources, never a stale bench_v2 binary.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
sdk="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
src=TailDeskApp/Sources/TailDeskApp
swiftc -O -sdk "$sdk" "$src"/Media/{AudioEngine,ClipboardSync}.swift \
    "$src"/Transport/TailLink{RS,Security,Crypto,Signaling,Engine}.swift \
    "$src/Core/BenchMetrics.swift" benchmarks/realworld_v2/bench_v2.swift -o "$tmp/bench_v2"
"$tmp/bench_v2" "$@"
