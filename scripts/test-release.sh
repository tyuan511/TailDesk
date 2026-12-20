#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/release-notes.sh "$@" >/dev/null
plutil -lint scripts/TailDesk.entitlements
scripts/test-updater.sh
if grep -REn --include='*.swift' 'systemImage:|Image\(systemName:' TailDeskApp/Sources; then
    echo "Use Hugeicons instead of SF Symbols." >&2
    exit 1
fi
sdk="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
src=TailDeskApp/Sources/TailDeskApp
tests=benchmarks/realworld_v2
swiftc -swift-version 6 -sdk "$sdk" -target "$(uname -m)-apple-macosx26.0" \
    "$src"/Core/{BenchMetrics,BenchHarness}.swift "$tests/metrics_tests.swift" -o "$tmp/metrics"
"$tmp/metrics"
swiftc -O -sdk "$sdk" "$src"/Media/{AudioEngine,ClipboardSync}.swift \
    "$src"/Transport/TailLink{RS,Security,Crypto,Signaling,Engine}.swift \
    "$tests/phase1_tests.swift" -o "$tmp/phase1"
"$tmp/phase1"
swiftc -O -sdk "$sdk" "$src/Media/VideoCadence.swift" "$tests/cadence_tests.swift" -o "$tmp/cadence"
"$tmp/cadence"
if [[ -f "$tests/preferences_tests.swift" ]]; then
    swiftc -O -sdk "$sdk" "$src"/Core/{PreferencesStore,Localization}.swift \
        "$src/Models/TailDeskModels.swift" "$src/Views/HugeIcon.swift" \
        "$tests/preferences_tests.swift" -o "$tmp/preferences"
    "$tmp/preferences"
fi
