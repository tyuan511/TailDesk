<div align="center">

<img src="assets/AppIcon-1024.png" width="96" height="96" alt="TailDesk icon" />

# TailDesk

**Native macOS Liquid Glass remote desktop powered by pure-Swift TailLink (UDP), hardware HEVC, and zero-copy Metal.**

[English](README.md) · [简体中文](README.zh-CN.md)

[![macOS](https://img.shields.io/badge/macOS-26%2B-000000?logo=apple&logoColor=white)](https://developer.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Protocol](https://img.shields.io/badge/Protocol-TailLink%20(UDP)-0EA5E9)](#why-taillink-instead-of-webrtc)
[![HEVC](https://img.shields.io/badge/Codec-HEVC%208%2F10--bit%20%7C%204%3A4%3A4-2563EB)](#video--color-pipeline)
[![License](https://img.shields.io/badge/License-MIT-10B981)](LICENSE)

</div>

---

> [!NOTE]
> Signed and notarized Apple Silicon builds are available on [GitHub Releases](https://github.com/tyuan511/TailDesk/releases) with built-in automatic updates. See the [bilingual release notes](docs/release/) for version history, or [build from source](#build-from-source) below.

TailDesk is a lightweight, ultra-low-latency remote desktop app built for Apple Silicon Macs over a LAN or [Tailscale](https://tailscale.com/). Written entirely in **Swift 6.2** with zero third-party dependencies, it pairs a native SwiftUI Liquid Glass interface with **TailLink**—a custom UDP transport protocol built for interactive remote desktop workloads—delivering hardware-accelerated HEVC (8/10-bit & optional YUV 4:4:4), VSync-aligned Metal rendering, AAC-ELD stereo audio & microphone passthrough, bidirectional clipboard sync, resumable file transfers, remote file browsing, and Keychain-backed remote lock-screen unlock with no relay server required.

## Preview

### Remote Viewer Window

Each connection opens in its own resizable window (or native macOS tabs) with per-device size persistence, floating Liquid Glass controls, multi-display tabs, and live **FPS**, **Resolution**, **Bitrate**, and **RTT** telemetry—without obstructing the remote macOS menu bar.

![TailDesk Remote Viewer screenshot](assets/mock-viewer.png)

### Devices & Active Host Banner

Auto-discovers TailDesk hosts over Bonjour (`_taildesk._tcp`) and Tailscale. Supports multiple concurrent sessions, favorites, groups, Wake-on-LAN, alternate-host failover, and an active host banner with guided macOS permission status.

![TailDesk Devices screenshot](assets/mock-devices.png)

### Settings

Live-applied controls for scene quality presets, bitrate, resolution, frame rate (up to 120 FPS), 10-bit / YUV 4:4:4 / CAS sharpening, audio, clipboard, modifier remapping, pairing security, system background service, permissions, and automatic updates.

![TailDesk Settings screenshot](assets/mock-settings.png)

## Features

| Category | Capabilities |
| :--- | :--- |
| **Video, Color & Display** | Zero-copy `ScreenCaptureKit` → `VideoToolbox` HEVC → `Metal` (`CVMetalTextureCache`) with hardware VSync phase alignment (`presentedTime`). Supports **8-bit (BT.709)**, **10-bit Main10 (P010)**, opt-in **YUV 4:4:4 Chroma**, **CAS text sharpening**, **30 / 60 / 90 / 120 FPS**, HiDPI / 1x scaling, **Gigabit LAN auto-boost up to 120–150 Mbps**, in-place multi-display switching (`⌃⌥1–9`), and **headless / preset Virtual Displays** (`CGVirtualDisplay`). |
| **TailLink Transport (UDP)** | Pure-Swift UDP with 16-byte header, always-on **X25519 + AES-256-GCM**, **GF(2⁸) Cauchy RS FEC** + Fast NACK, separate `motion` / `input` / `media` / `bulk` lanes, configurable fixed UDP port (default `7789`), **DPLPMTUD** + Tailscale `1172 B` initial clamp, **mid-session NAT hot-migration**, adaptive LAN/Wi-Fi/WAN pacing, and live E2E **Latency HUD**. |
| **Security & Access Governance** | Persistent Keychain **Ed25519** identity. Unpaired LAN peers require **Pairing A** (6-digit SAS approval or single-use 8-char Crockford Base32 code); verified same-account Tailscale peers pair automatically via `tailscale status --json`. Host access policies (**Allow Full Control**, **View-Only**, **Ask Before Allowing**), takeover confirmation, floating local **Host Control Bar**, and **Connection Audit Log**. |
| **Unattended Access & Privacy** | **System Background Service** (`LoginWindow` + `Aqua` LaunchAgents with config-drift detection), **Keychain-backed Remote Lock-Screen & Login Window Auto-Unlock** (passwords stay strictly in the client's local macOS Keychain), **Wake-on-LAN** (with ARP MAC lookup), IOKit sleep assertions, auto-lock on disconnect, **Privacy Screen** (`sharingType = .none`), and **Host Physical Input Lock** (emergency local unlock: double-tap `Esc` or `⌃⌥⌘L`). |
| **Input, Cursor & Gamepad** | `CGEvent` injection with sanitized modifiers, discrete scroll-wheel line preservation, automatic shortcut passthrough (`⌘Tab`, `⌘Space`, etc., exit via `⌃⌥Esc`), **Modifier Key Remap** (`⌘↔⌃`, `⌘↔⌥`), **Custom Shortcut Macros**, **Relative Mouse Lock**, trackpad pinch & two-finger double-tap zoom, local zero-latency native cursor, and driverless **Gamepad Bridge** (Xbox / DualSense / Switch Pro / MFi). |
| **Audio & Collaboration** | Hardware **AAC-ELD** (48 kHz stereo, 10 ms frames), host speaker mute, **bidirectional Microphone Passthrough**, built-in **Quick Chat & Clipboard History** drawer, **Laser Pointer & Screen Annotation**, lossless **PNG Screenshots**, and hardware **HEVC MP4 Session Recording**. |
| **Clipboard & File Transfers** | Bidirectional text and PNG clipboard sync (SHA-256 loop prevention, bulk-lane isolation). Dedicated **Transfers Workbench** with drag-and-drop or `⌘C / ⌘V` file/folder sending (`ditto` auto-zip), **resumable transfers** (`file_resume_ready`), SHA-256 verification, Gigabit LAN decoupled throughput, status filters, search, ETA, inline rename, Move to Trash, plus a sandboxed **Remote File Browser**. |
| **Updates & macOS Polish** | Automatic multi-source update racing & failover (`GitHub`, `gh-proxy.com`, `ghproxy.net`) with pinned Ed25519, SHA-256, Developer ID, and Apple notarization verification; LaunchServices relaunch to preserve TCC permissions; guided host & viewer Screen Recording / Accessibility diagnostics; optional **menu-bar-only mode** (hide Dock icon) and live English / 简体中文 switching. |

## Why TailLink Instead of WebRTC?

While WebRTC excels for cross-platform browsers and generic video conferencing, interactive remote desktop over LAN / Tailscale has very different constraints: **tiny control packets, strict input priority, huge bursty keyframes, Wi-Fi micro-freezes, and direct host-to-host reachability**.

TailLink is built from scratch in pure Swift around those constraints, keeping every transport layer lean and tuned for desktop responsiveness.

### Architectural Comparison

| Dimension | Standard WebRTC | TailLink (Pure-Swift UDP) |
| :--- | :--- | :--- |
| **Header & Protocol Stack** | Layered ICE / DTLS / SRTP / RTP / RTCP / SCTP stack | Single native Swift UDP socket with a compact **16-byte header** (`magic = 0xD5`), `poll`/`kqueue` wake-pipe loop, zero cross-layer bloat |
| **Encryption & Auth** | DTLS-SRTP handshake + SDP exchange + optional PIN | Always-on **X25519 + HKDF-SHA256 + hardware AES-256-GCM** (16-byte header AAD) + **SipHash-2-4** MACs on control packets; **Ed25519** device identity with zero SDP/ICE overhead |
| **Input vs. Bulk Isolation** | Shared SCTP association; large screenshots or files can contend with mouse/keyboard | Dedicated lanes: **`motion`** (latest-position overwrite, never retried), reliable ordered **`input`/`control`** (Lane 0), real-time **`video`/`audio`**, and paced bulk **`clipboard`/`file`** (Lane 1) |
| **Loss Recovery** | Primarily 1-RTT NACK / RTX and PLI full-keyframe resets | **0-RTT GF(2⁸) Cauchy Reed-Solomon FEC** (`SIMD16<UInt8>` NEON XOR fast path + 64 KB L1-resident multiply table) + selective Fast NACK + reference-dependency-aware recovery |
| **LAN, Wi-Fi & WAN Adaptation** | Fixed conferencing congestion assumptions; oversized IDRs easily overflow Wi-Fi queues | **Gigabit LAN turbo** (up to 120–150 Mbps + decoupled file lane) on clean links; staged Wi-Fi burst pacing, congestion-aware motion QP, and bounded 2-slot WAN jitter smoothing (`25 ms` WAN / `50 ms` LAN feedback) |
| **NAT & MTU Handling** | Full ICE / STUN / TURN gathering | Configurable fixed UDP port (`7789`), authenticated UDP peer latching, **AES-256-GCM mid-session NAT hot-migration**, and **DPLPMTUD** with `1172 B` Tailscale/proxy initial clamp |
| **Signaling & Pairing** | HTTP SDP offer/answer + ICE candidates + static PIN | Direct POSIX HTTP/JSON signaling on `:7788` with **mandatory LAN Pairing A** (6-digit SAS or 8-char one-time code) and **automatic verified Tailscale pairing** (`UserID` match) |
| **Build & Footprint** | Typically requires third-party WebRTC library / C++ toolchain & wrappers | **Pure Swift 6.2** using only Apple system frameworks (`CryptoKit`, `Network`, `VideoToolbox`, `Metal`, `AudioToolbox`, `GameController`) |

### TailLink Lane Architecture

```mermaid
flowchart LR
    A[Mouse Movement] --> B["motion lane (latest-only overwrite)"]
    C[Clicks & Keys] --> D["input / control (Lane 0 · reliable, ordered)"]
    E[Control Messages] --> D
    F[Large Text & PNG Clipboard] --> G["bulk lane (Lane 1 · paced, reliable)"]
    H[Resumable File Transfers] --> G
    I[HEVC & AAC-ELD Media] --> J["real-time media (RS FEC + Fast NACK)"]

    B --> K["Single UDP Socket (:7789) · AES-256-GCM"]
    D --> K
    J --> K
    G --> K
```

Because `motion` never retries stale cursor coordinates and file/clipboard traffic lives on the paced bulk lane (yielding immediately to queued video), copying large screenshots or transferring gigabytes of files never stalls mouse or keyboard input.

### Verified Transport Optimization Results

Head-to-head 5-run benchmark in the local network emulator (`benchmarks/realworld_v2/bench_v2.swift`) replaying a real coding-desktop frame-size trace under harsh mixed load (**35 Mbps** cap, **100 ms freeze every 1.5 s**, **0.3% random loss**, concurrent screenshot transfer + continuous input):

| Metric | Before Deep Optimization | After Deep Optimization | Change |
| :--- | ---: | ---: | ---: |
| **Input latency P99** | 15.05 ms | **3.87 ms** | **↓ 74.3%** |
| **First complete keyframe arrival** | 502.1 ms | **177.5 ms** | **↓ 64.6%** |
| **Undelivered frame ratio** | 10.9% | **3.9%** | **↓ 64.2%** |
| Video transport P50 | 7.3 ms | **6.8 ms** | ↓ 6.8% |
| Video transport P95 | 72.0 ms | **68.5 ms** | ↓ 4.9% |
| Post-startup video P99 | 101.3 ms | **90.9 ms** | ↓ 10.3% |
| Extra recovery keyframes | 2 | **0** | **↓ 100%** |
| Screenshot chunks delivered | 40 / 40 | **40 / 40** | Intact |
| Frame gaps > 100 ms | 3 | 3 | Flat |
| Video P99 (including startup) | 101.3 ms | 157.2 ms | ↑ 55.2% *(startup tail)* |

> [!NOTE]
> These numbers measure **transport-layer** latency inside the single-Mac link emulator and exclude physical capture, hardware encode/decode, and panel scanout latency. The startup-phase video P99 increase occurs because the scheduler retains more frames waiting on valid reference dependencies instead of dropping them early.

### Where WebRTC Still Wins (Honest Trade-offs)

TailLink is **not** a general-purpose replacement for WebRTC:
- **No browser client:** TailLink runs over raw UDP and cannot run inside web browsers.
- **No built-in STUN/TURN relay:** Cross-network connectivity relies on LAN or Tailscale mesh networking rather than ICE hole-punching and public TURN servers.
- **Apple-focused scope:** TailDesk intentionally targets native macOS-to-macOS sessions, trading universal interoperability for simplicity, speed, and zero extra dependencies.

## Architecture

```text
TailDesk.app (Pure Swift 6.2 / SwiftUI Liquid Glass, macOS 26+)
 ├── Transport (TailLink)
 │    ├── TailDeskTransport       Unified TailLink facade
 │    ├── TailLinkEngine          16-byte UDP engine, lanes, DPLPMTUD, NAT migration, ABR & resumable files
 │    ├── TailLinkRS              GF(2^8) Cauchy Reed-Solomon FEC (NEON SIMD16 fast path)
 │    ├── TailLinkCrypto          X25519 + HKDF-SHA256 + AES-256-GCM + SipHash-2-4 control MAC
 │    ├── TailLinkSecurity        Ed25519 Keychain identity, Pairing A & Tailscale status verifier
 │    └── TailLinkSignaling       Embedded HTTP/JSON signaling & pairing server (default :7788)
 │
 ├── Media & Input
 │    ├── ScreenCaptureEngine     Multi-display zero-copy capture (in-place switching) + system audio
 │    ├── HEVCCodec               Hardware VideoToolbox H.265 (8-bit / 10-bit / 4:4:4 + congestion QP)
 │    ├── MetalVideoView          CVMetalTextureCache renderer (NV12 / P010 / BGRA, CAS, VSync pacing)
 │    ├── VideoCadence            Adaptive LAN/WAN render pacing & hardware VSync alignment
 │    ├── AudioEngine             Hardware AAC-ELD 48 kHz stereo + host mute + mic passthrough
 │    ├── InputInjector           CGEvent mouse, drag, discrete/trackpad scroll & anti-stuck keyboard
 │    ├── ShortcutTap             System shortcut passthrough (⌘Tab, ⌘Space, etc.)
 │    ├── CursorMonitor           Remote cursor shape sync + local zero-latency native rendering
 │    ├── ClipboardSync           Bidirectional text / PNG sync (bulk lane + SHA-256 dedup)
 │    ├── GamepadBridge           Driverless GCController → remote input mapping
 │    └── SessionRecorder         Lossless PNG screenshots & hardware HEVC MP4 recording
 │
 └── Core & Governance
      ├── AppState / RemoteSession Host controller & independent multi-session viewer state
      ├── HostEnvironment         Machine registry, Tailscale discovery & direct POSIX /health probe
      ├── LANDiscovery / WakeOnLAN Bonjour (_taildesk._tcp) discovery & Magic Packet + ARP lookup
      ├── VirtualDisplayManager   Headless & preset HiDPI CGVirtualDisplay management
      ├── RemoteScreenUnlocker    Lock-screen / Login Window monitor & encrypted Keychain unlock
      ├── SystemServiceManager    LoginWindow + Aqua LaunchAgents installer & config drift checker
      ├── RemoteFileBrowser       Symlink-safe sandboxed remote filesystem browser
      ├── PrivacyShield / HostInputBlocker / HostControlBar   Blackout screen, input lock & local HUD
      ├── RemoteAnnotationOverlay Laser pointer & live screen annotation overlay
      ├── SoftwareUpdater         Multi-source racing updater (Ed25519 + SHA-256 + notarization)
      └── PreferencesStore / ConnectionAuditStore / PowerAssertionManager
```

## Video & Color Pipeline

- **Scene presets:** `Auto Adaptive` (up to 60 Mbps; expands to **120–150 Mbps** on clean Gigabit LAN), `Ultra Sharp` (up to 70 Mbps, 10-bit), `Balanced` (up to 28 Mbps), `Low Latency` (up to 16 Mbps, minimal queue)
- **Manual bitrate caps:** Auto Adaptive, `10`, `20`, `35`, `50`, or `80 Mbps`
- **Resolution & Virtual Display:** `HiDPI 100%`, `HiDPI 75%`, `1x 100%`, `1x 75%`, plus one-click Virtual Display presets (`Match Local Screen`, `1920×1080`, `2560×1440`, `1920×1200 HiDPI`, `3840×2160 4K HiDPI`)
- **Frame rate:** `30`, `60`, `90`, or `120 FPS` (capped by host display refresh rate)
- **Color & Sharpness:**
  - **8-bit (`420v`)** uses BT.709; **10-bit (`x420` / Main10)** detects ScreenCaptureKit's BT.601 output and tags `ITU_R_601_4` per frame so colors stay identical across both bit depths.
  - **YUV 4:4:4 Chroma** (opt-in) preserves full color resolution around small colored text and thin UI borders on compatible Apple Silicon hardware.
  - **CAS Sharpness** (`Off`, `Auto`, `Crisp Text`) applies contrast-adaptive luma sharpening in the Metal shader.

## Getting Started

### Prerequisites

- **macOS 26.0+** (Apple Silicon recommended)
- **Tailscale** *(optional)* for connecting across networks outside your LAN
- **Xcode / Swift 6.2** command-line tools *(only if building from source)*

### Install from Release (Recommended)

1. Download the latest `TailDesk-*-macOS-arm64.zip` from [GitHub Releases](https://github.com/tyuan511/TailDesk/releases) on both Macs.
2. Unzip and move **TailDesk.app** to `/Applications`.
3. Open **TailDesk.app** on the **host** Mac, then open **Settings → System Permissions** to grant **Screen & System Audio Recording** and **Accessibility** (and allow **Local Network** access when prompted). Relaunch TailDesk after granting Screen Recording.
4. Open **TailDesk.app** on the **client** Mac. Nearby Macs appear automatically under **Devices** via Bonjour or Tailscale (or press `⇧⌘K` / click **+** to add `<IP>:7788` manually).
5. Click **Connect**:
   - **Verified Tailscale peers** under the same account pair automatically.
   - **LAN peers** complete one-time **Pairing A** (approve the 6-digit SAS code on the host, or enter an 8-character single-use pairing code generated in **Settings**).

> [!TIP]
> **Firewall & Tailscale proxy ports:** Allow **TCP `7788`** (signaling & pairing) and **UDP `7789`** (video, audio, input & file transport), or your custom ports configured in **Settings → Host Service & Pairing**.
>
> **Unattended Macs:** To reach and unlock a Mac after restart or lock screen, move `TailDesk.app` to `/Applications`, enable **Allow Remote Screen Unlock**, and install the **System Background Service** in **Settings → Host Service & Pairing**.

### Build from Source

```bash
git clone https://github.com/tyuan511/TailDesk.git
cd TailDesk
./scripts/build.sh
```

This compiles the pure-Swift app in release mode, embeds the app icon, packages `TailDesk.app`, and signs it.

> [!TIP]
> `scripts/build.sh` automatically selects a `Developer ID Application` or `Apple Development` identity from your keychain so macOS **Screen Recording** and **Accessibility** permissions survive rebuilds. If none is found, it falls back to ad-hoc signing. Override with `TAILDESK_CODESIGN_IDENTITY="..."`.

### Same-Mac Loopback Testing

For local development without a second Mac, launch a secondary isolated host instance on another port (ephemeral Ed25519 identity + loopback auto-pair):

```bash
./TailDesk.app/Contents/MacOS/TailDesk --dev-host 7789
# Add --allow-input only when explicitly testing remote input injection
```

Your primary TailDesk window (`:7788`) automatically discovers the secondary instance over Bonjour.

## Testing & Benchmarks

### Protocol & Cadence Tests

```bash
SDK="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"

# Security, pairing, AAC-ELD roundtrip, replay protection & protocol regression suite
swiftc -O -sdk "$SDK" \
  TailDeskApp/Sources/TailDeskApp/Media/AudioEngine.swift \
  TailDeskApp/Sources/TailDeskApp/Media/ClipboardSync.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkRS.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkSecurity.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkCrypto.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkSignaling.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkEngine.swift \
  benchmarks/realworld_v2/phase1_tests.swift \
  -o /tmp/taildesk_phase1 && /tmp/taildesk_phase1

# Adaptive render cadence & VSync pacing tests
swiftc -O -sdk "$SDK" \
  TailDeskApp/Sources/TailDeskApp/Media/VideoCadence.swift \
  benchmarks/realworld_v2/cadence_tests.swift \
  -o /tmp/taildesk_cadence && /tmp/taildesk_cadence
```

### Frame Pacing, Bandwidth & Resource Benchmarks

```bash
./scripts/build.sh
TAILDESK_BENCH_FPS=60 ./scripts/local_bench.sh code wifi 15 /tmp/td-code.json
./scripts/bench_v2.sh --scenario 7_pause --runs 5 --fps 60
```

Keep the Mac unlocked and the viewer visible. To diagnose jitter, set `TAILDESK_BENCH_STAGES=/tmp/td-stages.csv` to write one row per actual presentation in display order (monotonic nanoseconds: source display, encode completion, transport entry, first/last receive, decode completion, Metal presentation; no image data).

| Field | Meaning |
| :--- | :--- |
| `fps_1pct_low` | `1000` divided by the mean of the slowest 1% of frame intervals in ms (sample count rounded up). Higher is better. |
| `interframe_p99_ms` | Nearest-rank 99th percentile of presentation intervals. Lower is better. Distinct from glass-to-glass latency (`g2g_p99_ms`). |
| `rx_mbps` / `tx_mbps` / `bandwidth_mbps` | Viewer receive, transmit, and combined average Mbps (includes TailLink headers, FEC, and retransmissions; excludes IP/UDP headers). |
| `client_cpu_pct` / `host_cpu_pct` | Mean CPU per process (one fully occupied core = 100%, so values can exceed 100%). |
| `client_rss_mib` / `host_rss_mib` | Time-weighted mean resident memory (~250 ms sampling); `*_peak_rss_mib` reports sampled peaks. |

Unavailable fields are `null`. Transport replay uses recorded frame sizes (`benchmarks/realworld_v2/traces/`) and complete frame arrivals rather than display timestamps, reporting medians across runs.

## Keyboard Shortcuts & Gestures

| Shortcut / Gesture | Action |
| :--- | :--- |
| `⇧⌘K` | Open Quick Connect |
| `⌃⌥1` – `⌃⌥9` | Switch remote display |
| `⌃⌘F` | Toggle remote viewer fullscreen |
| `⌃⌥Esc` | Exit system shortcut capture or release Relative Mouse Lock |
| `⌘C` / `⌘V` *(with Finder files)* | Send copied files directly to the remote Mac |
| Pinch / Two-finger double-tap | Zoom viewer canvas (snaps to `1.0×`; double-tap toggles `1.0× ↔ 2.0×`) |
| `Esc` *(double-tap on host)* | Dismiss Privacy Screen blackout or unlock Host Physical Input Lock |
| `⌃⌥⌘L` *(on host)* | Emergency local unlock for Host Physical Input Lock |

## Current Limitations

- **No public relay:** No built-in STUN/TURN relay server; connectivity relies on LAN or Tailscale mesh networking.
- **Platform scope:** Native macOS 26+ only (Apple Silicon recommended); no browser or non-macOS client.
- **FileVault pre-boot:** Pre-boot FileVault full-disk encryption screens cannot be unlocked remotely by any app because the OS and network stack have not started yet; unlock locally or use `fdesetup authrestart` when rebooting remotely.
- **YUV 4:4:4 requirements:** Requires compatible Apple Silicon hardware and higher bandwidth (best suited for LAN links).
