#!/usr/bin/env bash
# Re-sign the ad-hoc SwiftPM bundle with Xcode's cloud-managed Developer ID.
set -euo pipefail
: "${APPLE_TEAM_ID:?}" "${ASC_KEY_ID:?}" "${ASC_ISSUER_ID:?}" "${ASC_KEY_PATH:?}"
[[ "$APPLE_TEAM_ID" =~ ^[A-Z0-9]{10}$ && -s "$ASC_KEY_PATH" ]] || exit 1
cd "$(dirname "$0")/.."
version="$(scripts/version.sh)"
app=TailDesk.app
plist="$app/Contents/Info.plist"
[[ "$(plutil -extract TailDeskVersion raw "$plist")" == "$version" ]] || exit 1
build="$(plutil -extract CFBundleVersion raw "$plist")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
archive="$work/TailDesk.xcarchive"
mkdir -p "$archive/Products/Applications"
ditto "$app" "$archive/Products/Applications/$app"
# SwiftPM produces a binary, not an Xcode archive. Supply the metadata used
# by the Developer ID export pipeline without maintaining a second project.
cat > "$archive/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>ArchiveVersion</key><integer>2</integer>
  <key>CreationDate</key><date>$(date -u +%FT%TZ)</date>
  <key>Name</key><string>TailDesk</string>
  <key>SchemeName</key><string>TailDesk</string>
  <key>ApplicationProperties</key><dict>
    <key>ApplicationPath</key><string>Applications/TailDesk.app</string>
    <key>CFBundleIdentifier</key><string>dev.fastvibe.taildesk</string>
    <key>CFBundleShortVersionString</key><string>${version%%-*}</string>
    <key>CFBundleVersion</key><string>$build</string>
    <key>Team</key><string>$APPLE_TEAM_ID</string>
  </dict>
</dict></plist>
PLIST
cat > "$work/export.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>$APPLE_TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$archive" -exportPath "$work/export" \
    -exportOptionsPlist "$work/export.plist" -allowProvisioningUpdates \
    -authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" \
    -authenticationKeyIssuerID "$ASC_ISSUER_ID"
signed="$work/export/$app"
codesign --verify --deep --strict --verbose=2 "$signed"
info="$(codesign -dvvv "$signed" 2>&1)"
grep -q '^Authority=Developer ID Application:' <<< "$info"
grep -qx "TeamIdentifier=$APPLE_TEAM_ID" <<< "$info"
grep -q 'flags=.*runtime' <<< "$info"
grep -q '^Timestamp=' <<< "$info"
[[ "$(plutil -extract TailDeskVersion raw "$signed/Contents/Info.plist")" == "$version" ]]
lipo -verify_arch arm64 "$signed/Contents/MacOS/TailDesk"
mkdir -p dist
rm -rf dist/TailDesk.app
ditto "$signed" dist/TailDesk.app
