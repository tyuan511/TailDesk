#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
VERSION="$("$ROOT/scripts/version.sh")"
BUILD="${TAILDESK_BUILD_NUMBER:-1}"
[[ "$BUILD" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid build number" >&2; exit 1; }
export SDKROOT="$SDK"

echo "==> [1/2] Building SwiftUI Liquid Glass app (TailDeskApp release)..."
(cd "$ROOT/TailDeskApp" && swift build -c release --sdk "$SDK")

BIN="$ROOT/TailDeskApp/.build/release/TailDesk"
APP="$ROOT/TailDesk.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

echo "==> [2/2] Packaging $APP..."
rm -rf "$APP"
mkdir -p "$MACOS" "$RESOURCES"
cp "$BIN" "$MACOS/TailDesk"
if [[ -f "$ROOT/assets/AppIcon.icns" ]]; then
    cp "$ROOT/assets/AppIcon.icns" "$RESOURCES/AppIcon.icns"
fi

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
    </array>
    <key>CFBundleExecutable</key>
    <string>TailDesk</string>
    <key>CFBundleIdentifier</key>
    <string>dev.fastvibe.taildesk</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>TailDesk</string>
    <key>CFBundleDisplayName</key>
    <string>TailDesk</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION%%-*}</string>
    <key>TailDeskVersion</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>TailDesk 需要访问局域网或 Tailscale 网络以建立 TailLink 远程桌面连接。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_taildesk._tcp</string>
    </array>
    <key>NSScreenCaptureUsageDescription</key>
    <string>TailDesk 需要屏幕录制权限以通过 ScreenCaptureKit 捕获并串流本机画面。</string>
    <key>NSAccessibilityUsageDescription</key>
    <string>TailDesk 需要辅助功能权限以注入远程鼠标、滚轮与键盘控制事件。</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>TailDesk uses System Events for a requested Mac restart. TailDesk 通过系统事件执行重启操作。</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>TailDesk 需要麦克风权限以在开启双向语音时将声音透传至远端设备。</string>
</dict>
</plist>
PLIST

# Prefer a real signing identity (preserves macOS Screen Recording / Accessibility TCC across rebuilds).
# Override with TAILDESK_CODESIGN_IDENTITY="..." or pass "-" for ad-hoc.
SIGN_ID="${TAILDESK_CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_ID" ]]; then
    SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p; s/.*"\(Apple Development: [^"]*\)".*/\1/p' \
        | head -n 1 || true)"
fi
if [[ -z "$SIGN_ID" ]]; then
    SIGN_ID="-"
fi
echo "==> Signing with: $SIGN_ID"
plutil -lint "$CONTENTS/Info.plist"
codesign --force --options runtime --entitlements "$ROOT/scripts/TailDesk.entitlements" --sign "$SIGN_ID" "$APP"
codesign --verify --strict --verbose=2 "$APP"
echo "==> Done: $APP"
