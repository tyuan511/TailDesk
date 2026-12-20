#!/usr/bin/env bash
# Sign only the SwiftPM app built by this isolated GitHub-hosted macOS job.
set -euo pipefail
set +x
: "${RUNNER_TEMP:?}" "${APPLE_TEAM_ID:?}" "${DEVELOPER_ID_P12_BASE64:?}" "${DEVELOPER_ID_P12_PASSWORD:?}"
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_OS:-}" == macOS && "$APPLE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || exit 1
cd "$(dirname "$0")/.."
version="$(scripts/version.sh)"
app=TailDesk.app
plist="$app/Contents/Info.plist"
[[ "$(plutil -extract CFBundleIdentifier raw "$plist")" == dev.fastvibe.taildesk ]]
[[ "$(plutil -extract TailDeskVersion raw "$plist")" == "$version" ]]
lipo "$app/Contents/MacOS/TailDesk" -verify_arch arm64

work="$(mktemp -d "$RUNNER_TEMP/signing.XXXXXXXX")"
keychain="$work/build.keychain-db"
cleanup() {
    security delete-keychain "$keychain" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
(umask 077; printf '%s' "$DEVELOPER_ID_P12_BASE64" | /usr/bin/base64 -D > "$work/identity.p12")
unset DEVELOPER_ID_P12_BASE64
password="$(openssl rand -hex 32)"
printf '::add-mask::%s\n' "$password"
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 900 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$work/identity.p12" -k "$keychain" -f pkcs12 -P "$DEVELOPER_ID_P12_PASSWORD" -T /usr/bin/codesign
unset DEVELOPER_ID_P12_PASSWORD
rm -f "$work/identity.p12"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
unset password
# The runner is disposable. Only the newly created keychain participates in signing.
security list-keychains -d user -s "$keychain"
identity="$(security find-identity -v -p codesigning "$keychain" | awk -v team="($APPLE_TEAM_ID)" '/"Developer ID Application: / && index($0,team) {print $2}')"
if ! [[ "$identity" =~ ^[A-Fa-f0-9]{40}$ ]]; then
    echo 'Expected exactly one valid Developer ID Application identity for the release team.' >&2
    exit 1
fi
codesign --force --timestamp --options runtime --keychain "$keychain" --sign "$identity" \
    --entitlements scripts/TailDesk.entitlements "$app"
requirement="anchor apple generic and identifier \"dev.fastvibe.taildesk\" and certificate leaf[subject.OU] = \"$APPLE_TEAM_ID\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
codesign --verify --deep --strict --verbose=2 -R="${requirement}" "$app"
info="$(codesign -dvvv "$app" 2>&1)"
grep -q '^Authority=Developer ID Application:' <<< "$info"
grep -qx "TeamIdentifier=$APPLE_TEAM_ID" <<< "$info"
grep -q 'flags=.*runtime' <<< "$info"
grep -q '^Timestamp=' <<< "$info"
mkdir -p dist
rm -rf dist/TailDesk.app
ditto "$app" dist/TailDesk.app
