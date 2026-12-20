#!/usr/bin/env bash
# Submit the app, staple its ticket, then package the stapled bundle.
set -euo pipefail
: "${ASC_KEY_PATH:?}" "${ASC_KEY_ID:?}" "${ASC_ISSUER_ID:?}" "${APPLE_TEAM_ID:?}"
cd "$(dirname "$0")/.."
version="$(scripts/version.sh)"
cd dist
app=TailDesk.app
zip="TailDesk-$version-macOS-arm64.zip"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
credentials=(--key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
ditto -c -k --keepParent "$app" "$work/submit.zip"
xcrun notarytool submit "$work/submit.zip" "${credentials[@]}" --wait --timeout 40m \
    --output-format json > "$work/result.json"
id="$(plutil -extract id raw "$work/result.json")"
status="$(plutil -extract status raw "$work/result.json")"
echo "Apple notarization: $id ($status)"
if [[ "$status" != Accepted ]]; then
    xcrun notarytool log "$id" "${credentials[@]}" || true
    exit 1
fi
xcrun stapler staple "$app"
xcrun stapler validate "$app"
ditto -c -k --keepParent "$app" "$work/$zip"
ditto -x -k "$work/$zip" "$work/unpacked"
final="$work/unpacked/$app"
xcrun stapler validate "$final"
codesign --verify --deep --strict --verbose=2 "$final"
spctl --assess --type execute --verbose=2 "$final"
mv "$work/$zip" "$zip"
shasum -a 256 "$zip" > "$zip.sha256"
shasum -a 256 -c "$zip.sha256"
