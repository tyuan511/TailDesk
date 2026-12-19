#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="${SDKROOT:-/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk}"
export SDKROOT="$SDK"

echo "==> [1/3] Building Rust core (taildesk-core release)..."
(cd "$ROOT/taildesk-core" && cargo build --release)

echo "==> [2/3] Building SwiftUI Liquid Glass app (TailDeskApp release)..."
(cd "$ROOT/TailDeskApp" && swift build -c release --sdk "$SDK")

BIN="$ROOT/TailDeskApp/.build/release/TailDesk"
APP="$ROOT/TailDesk.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

echo "==> [3/3] Packaging $APP..."
rm -rf "$APP"
mkdir -p "$MACOS" "$RESOURCES"
cp "$BIN" "$MACOS/TailDesk"

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>TailDesk</string>
    <key>CFBundleIdentifier</key>
    <string>com.taildesk.mac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>TailDesk</string>
    <key>CFBundleDisplayName</key>
    <string>TailDesk</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>TailDesk 需要访问局域网或 Tailscale 网络以建立 WebRTC 远程桌面连接。</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>TailDesk 需要屏幕录制权限以通过 ScreenCaptureKit 捕获并串流本机画面。</string>
    <key>NSAccessibilityUsageDescription</key>
    <string>TailDesk 需要辅助功能权限以注入远程鼠标、滚轮与键盘控制事件。</string>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
echo "==> Done: $APP"
