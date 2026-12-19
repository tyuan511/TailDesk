<div align="center">

<img src="assets/logo.svg" width="96" height="96" alt="TailDesk logo" />

# TailDesk

**Native macOS Liquid Glass remote desktop powered by Rust WebRTC (HEVC) and zero-copy Metal.**

[English](README.md) · [简体中文](README.zh-CN.md)

[![macOS](https://img.shields.io/badge/macOS-26%2B-000000?logo=apple&logoColor=white)](https://developer.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Rust](https://img.shields.io/badge/Rust-str0m%200.26-DEA584?logo=rust&logoColor=black)](https://github.com/algesten/str0m)
[![HEVC](https://img.shields.io/badge/Codec-HEVC%208%2F10--bit-2563EB)](#video--color-pipeline)

</div>

---

TailDesk is a lightweight, low-latency remote desktop app built for Apple Silicon Macs connected over a LAN or [Tailscale](https://tailscale.com/). It combines a native SwiftUI Liquid Glass interface with a pure-Rust `str0m` WebRTC core—delivering hardware-accelerated HEVC streaming, accurate 8/10-bit color, stereo audio, clipboard sync, and SHA-256 verified file transfers with no relay server required.

## Preview

> [!NOTE]
> The images below are mock UI previews illustrating TailDesk's layout, metrics bar, and controls.

### Remote Viewer Window

Each connection opens in its own resizable window (preserving per-device window size) with a native title bar showing live **FPS**, **Resolution**, **Bitrate**, and **RTT**—without obstructing the remote macOS menu bar.

![TailDesk Remote Viewer mock screenshot](assets/mock-viewer.png)

### Devices & Active Host Banner

Auto-discovers TailDesk-ready Macs over Bonjour (`_taildesk._tcp`) and Tailscale. Multiple remote sessions can run side by side while the main window stays available—and clearly shows when your Mac is being remotely controlled.

![TailDesk Devices mock screenshot](assets/mock-devices.png)

### Settings

Direct controls for bitrate, resolution, frame rate (up to 120 FPS), 10-bit color, Wi-Fi burst pacing, stereo audio, clipboard sync, and unattended host behavior.

![TailDesk Settings mock screenshot](assets/mock-settings.png)

## Features

| Category | Capabilities |
| :--- | :--- |
| **Video & Color** | Zero-copy `ScreenCaptureKit` → `VideoToolbox` HEVC (`4:2:0`) → `Metal` (`CAMetalLayer`) pipeline. Supports **8-bit (BT.709)** and **10-bit Main10 (BT.601 matrix-matched)**, HiDPI / 1x scaling, and **30 / 60 / 90 / 120 FPS**. |
| **Network & Adaptive Control** | Pure-Rust `str0m 0.26.0` WebRTC (DTLS-SRTP, ICE, SCTP) with RFC 7798 MTU-safe H.265 packetization (1140–1200 B for Tailscale), TWCC adaptive bitrate, token-bucket **Wi-Fi Burst Pacing**, and exponential-backoff auto-reconnect (`1s → 15s`). |
| **Input & Cursor** | `CGEvent` injection with sanitized modifiers, left/right/middle drag, precise trackpad scroll calibration, shortcut passthrough, anti-stuck key release on blur/disconnect, and local zero-latency native cursor rendering. |
| **Audio** | 48 kHz 16-bit stereo PCM capture via `ScreenCaptureKit` over an unreliable, unordered `audio` DataChannel, plus optional host speaker muting during remote sessions. |
| **Clipboard & Files** | Bidirectional text and PNG clipboard sync with SHA-256 loop prevention. Drag-and-drop or `⌘C / ⌘V` transfers for files and folders (auto-zipped via `ditto`), chunked at 48 KB with SHA-256 verification, cancel, and retry. |
| **Unattended & Privacy** | Host service starts automatically on `:7788`, stays resident via `MenuBarExtra`, holds IOKit sleep assertions while active, supports saved per-device PINs, auto-lock on disconnect, and a **Privacy Screen** (`sharingType = .none`, exit by pressing `Esc` twice). |

## Architecture

```text
TailDesk.app (Swift 6.2 / SwiftUI Liquid Glass, macOS 26+)
 ├── Media & Input
 │    ├── ScreenCaptureEngine     Multi-display zero-copy capture (HiDPI / 1x) + audio
 │    ├── HEVCCodec               Hardware VideoToolbox H.265 (8-bit BT.709 / 10-bit BT.601)
 │    ├── MetalVideoView          CVMetalTextureCache NV12 / P010 shader renderer
 │    ├── AudioEngine             48 kHz stereo PCM capture / playback + host mute
 │    ├── InputInjector           CGEvent mouse, drag, scroll & anti-stuck keyboard control
 │    ├── CursorMonitor           Remote cursor shape channel + local native rendering
 │    └── ClipboardSync           Bidirectional text / PNG sync with SHA-256 dedup
 │
 ├── App & Reliability
 │    ├── RemoteSession           Independent multi-session windows & size persistence
 │    ├── LANDiscovery            Bonjour (_taildesk._tcp) discovery filtered to macOS hosts
 │    ├── PrivacyShield           Blackout privacy overlay (double-tap Esc to dismiss)
 │    ├── PowerAssertionManager   IOKit display & system sleep prevention
 │    └── PreferencesStore        Persistent settings, saved PINs & launch-at-login
 │
 └── CTailDeskCore (C ABI FFI)
      └── taildesk-core (Rust staticlib)
           ├── str0m 0.26.0       DTLS-SRTP (apple-crypto), ICE, SCTP DataChannels
           ├── TxPacer            Inline token-bucket UDP pacing for Wi-Fi bursts
           ├── AdaptiveBitrate    TWCC BWE + loss/RTT hysteresis controller
           ├── Direct Signaling   Embedded HTTP/JSON server (default TCP :7788 + PIN)
           ├── Protocol           48 KB chunked file transfer with SHA-256 verification
           └── Store              Tailscale discovery (`tailscale status --json`) + persistence
```

## Prerequisites

- **macOS 26.0+** (Apple Silicon recommended)
- **Xcode / Swift 6.2** command-line tools
- **Rust toolchain** (supports Edition 2024)
- **Tailscale** *(optional)* for connecting across networks outside your LAN

## Quick Start

### 1. Build & Package

```bash
git clone https://github.com/tyuan511/TailDesk.git
cd TailDesk
./scripts/build.sh
```

This builds the Rust static library (`taildesk-core`), compiles the SwiftUI app in release mode, packages `TailDesk.app`, and signs it.

> [!TIP]
> `scripts/build.sh` automatically selects a `Developer ID Application` or `Apple Development` identity from your keychain so macOS **Screen Recording** and **Accessibility** permissions survive rebuilds. If none is found, it falls back to ad-hoc signing. You can override this with `TAILDESK_CODESIGN_IDENTITY="..."`.

### 2. Run Core Tests

```bash
cargo test --manifest-path taildesk-core/Cargo.toml
```

Runs unit and integration tests including an end-to-end WebRTC loopback test covering H.265 transport, DataChannels, and SHA-256 file transfers.

### 3. Connect Two Macs

1. Launch `TailDesk.app` on the **host** Mac. The host service starts automatically on TCP `:7788`.
2. Open **Settings** and grant **Screen Recording** and **Accessibility** permissions (optionally set a connection PIN).
3. Launch `TailDesk.app` on the **client** Mac. Nearby Macs running TailDesk appear automatically under **Devices** via Bonjour or Tailscale (or click **+** to add `<IP>:7788` manually).
4. Click **Connect**. A dedicated remote desktop window opens while keeping the main window accessible.

### Same-Mac Loopback Testing

For local development without a second Mac, launch a secondary host instance on a different port:

```bash
./TailDesk.app/Contents/MacOS/TailDesk --dev-host 7799 --allow-input
```

Then connect to `127.0.0.1:7799` from your primary TailDesk window.

## Keyboard Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `⌃⌥1` – `⌃⌥9` | Switch remote display |
| `⌃⌘F` | Toggle remote viewer fullscreen |
| `⌘C` / `⌘V` *(with files)* | Send copied Finder files directly to the remote Mac |
| `Esc` *(double-tap)* | Dismiss the Privacy Screen blackout overlay on the host |

## Video & Color Pipeline

- **Bitrate presets:** Auto Adaptive (up to 40 Mbps), `10`, `20`, `35`, `50`, or `80 Mbps`
- **Resolution presets:** `HiDPI 100%`, `HiDPI 75%`, `1x 100%`, `1x 75%`
- **Frame rate:** `30`, `60`, `90`, or `120 FPS` (capped by host display refresh rate)
- **Color accuracy:** `ScreenCaptureKit` outputs **BT.709** for 8-bit `420v` buffers, but ignores `colorMatrix` and outputs **BT.601** without attachments for 10-bit `x420` buffers. TailDesk detects the pixel format per frame and preserves or tags the exact matching matrix (`ITU_R_709_2` for 8-bit, `ITU_R_601_4` for 10-bit) so `MetalVideoView` renders identical colors in both modes.

## Current Limitations

- **Audio codec:** Stereo audio currently streams as uncompressed 48 kHz 16-bit PCM (~1.5 Mbps) over an unreliable WebRTC DataChannel for minimal latency and zero extra dependencies. Opus compression is not yet enabled.
- **Public relay:** No built-in STUN/TURN relay server; connectivity relies on LAN or Tailscale mesh networking.
- **File transfers:** Supports single/multiple files and folders (auto-zipped), cancellation, and retry, but not resumable transfers yet.
- **Codec scope:** Hardware HEVC (`4:2:0`) only. `4:4:4` and software AV1 are intentionally disabled to avoid chroma corruption and high CPU load.
