<div align="center">

<img src="assets/AppIcon-1024.png" width="96" height="96" alt="TailDesk icon" />

# TailDesk

**Native macOS Liquid Glass remote desktop powered by pure-Swift TailLink (UDP), hardware HEVC, and zero-copy Metal.**

[English](README.md) · [简体中文](README.zh-CN.md)

[![macOS](https://img.shields.io/badge/macOS-26%2B-000000?logo=apple&logoColor=white)](https://developer.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Protocol](https://img.shields.io/badge/Protocol-TailLink%20(UDP)-0EA5E9)](#why-taillink-instead-of-webrtc)
[![HEVC](https://img.shields.io/badge/Codec-HEVC%208%2F10--bit-2563EB)](#video--color-pipeline)
[![License](https://img.shields.io/badge/License-MIT-10B981)](LICENSE)

</div>

---

> [!WARNING]
> **Active Development:** TailDesk is still under active development and not yet feature-complete. Test builds for Apple silicon are published as [GitHub pre-releases](https://github.com/tyuan511/TailDesk/releases). See the [bilingual release notes](docs/release/) or build from source below.

TailDesk is a lightweight, ultra-low-latency remote desktop app built for Apple Silicon Macs connected over a LAN or [Tailscale](https://tailscale.com/). It is written entirely in **Swift 6.2**—combining a native SwiftUI Liquid Glass interface with **TailLink**, a custom UDP transport protocol designed specifically for interactive remote desktop workloads—delivering hardware-accelerated HEVC streaming, accurate 8/10-bit color, AAC-ELD stereo audio, bidirectional clipboard sync, and SHA-256 verified file transfers with no relay server and no external runtime dependencies.

## Preview

### Remote Viewer Window

Each connection opens in its own resizable window (preserving per-device window size) with a native title bar showing live **FPS**, **Resolution**, **Bitrate**, and **RTT**—without obstructing the remote macOS menu bar.

![TailDesk Remote Viewer screenshot](assets/mock-viewer.png)

### Devices & Active Host Banner

Auto-discovers TailDesk-ready Macs over Bonjour (`_taildesk._tcp`) and Tailscale. Multiple remote sessions can run side by side while the main window stays available—and clearly shows when your Mac is being remotely controlled.

![TailDesk Devices screenshot](assets/mock-devices.png)

### Settings

Direct controls for bitrate, resolution, frame rate (up to 120 FPS), 10-bit color, Wi-Fi burst pacing, stereo audio, clipboard sync, pairing security, and unattended host behavior.

![TailDesk Settings screenshot](assets/mock-settings.png)

## Why TailLink Instead of WebRTC?

While WebRTC excels for cross-platform browsers and generic video conferencing, interactive remote desktop over LAN / Tailscale has very different constraints: **tiny control packets, strict input priority, huge bursty keyframes, Wi-Fi micro-freezes, and direct host-to-host reachability**.

TailLink is designed from scratch in pure Swift specifically around those constraints, keeping every layer of the transport lean and tuned for remote desktop responsiveness.

### Architectural Comparison

| Dimension | Standard WebRTC | TailLink (Pure-Swift UDP) |
| :--- | :--- | :--- |
| **Header & Protocol Stack** | Layered ICE / DTLS / SRTP / RTP / RTCP / SCTP stack | Single native Swift UDP socket with a compact **16-byte header** (`magic = 0xD5`), `poll` wake-pipe loop, zero cross-layer bloat |
| **Encryption & Auth** | DTLS-SRTP handshake + SDP exchange + optional PIN | Always-on **X25519 + HKDF-SHA256 + hardware AES-256-GCM** (16-byte header AAD) + **SipHash-2-4** MACs on lightweight control packets; **Ed25519** device identity with zero SDP/ICE overhead |
| **Input vs. Bulk Isolation** | Shared SCTP association; large clipboard screenshots or text bursts can contend with mouse/keyboard | Dedicated traffic lanes: **`motion`** (latest-position overwrite, never retried), reliable ordered **`input`/`control`**, real-time **`video`/`audio`**, and paced bulk **`clipboard`/`file*`** |
| **Loss Recovery** | Primarily 1-RTT NACK / RTX and PLI full-keyframe resets | **0-RTT GF(2⁸) Cauchy Reed-Solomon FEC** (`SIMD16<UInt8>` NEON XOR fast path + 64 KB L1-resident multiply table) + selective Fast NACK + reference-dependency-aware recovery |
| **Wi-Fi Keyframe Resilience** | Fixed conferencing congestion assumptions; oversized IDRs easily overflow router/Wi-Fi queues and trigger repeat PLIs | Pace refreshes and restore bitrate in stages. The Wi-Fi bitrate timer only acts on new feedback. Repair known gaps first, coalesce queued retransmissions, and avoid resending unsent tails. Large keyframes also use in-flight link probes. |
| **Congestion Control & Queuing** | Generic TWCC / GCC pacing targeting ~100–300 ms playout buffers | **50 ms** replay-safe encrypted feedback window (delivery rate + pre-FEC loss + OWD + inflight), BBR/GCC hybrid ABR, tight queue budgets (**85 ms** video / **30 ms** droppable enhancement) |
| **Signaling & Pairing** | HTTP SDP offer/answer + ICE candidate exchange + static PIN | Lightweight HTTP/JSON signaling on `:7788` with **mandatory LAN Pairing A** (6-digit SAS or 8-char one-time code) and **automatic verified Tailscale pairing** (`tailscale status --json` `UserID` match) |
| **Build & Footprint** | Typically requires third-party WebRTC library / C++ toolchain & wrappers | **Pure Swift 6.2** using only Apple system frameworks (`CryptoKit`, `Network`, `VideoToolbox`, `Metal`, `AudioToolbox`) |

### TailLink Lane Architecture

```mermaid
flowchart LR
    A[Mouse Movement] --> B["motion lane (latest-only overwrite)"]
    C[Clicks & Keys] --> D["input / control (reliable, ordered)"]
    E[Control Messages] --> D
    F[Large Text & PNG Clipboard] --> G["bulk lane (paced, reliable)"]
    H[File Transfers] --> G
    I[HEVC & AAC-ELD Media] --> J["real-time media (RS FEC + Fast NACK)"]

    B --> K[Single UDP Socket · AES-256-GCM]
    D --> K
    J --> K
    G --> K
```

Because `motion` never retries stale cursor coordinates and large clipboard screenshots live on the paced bulk lane, copying a large screenshot while typing or dragging windows stays snappy instead of stalling behind head-of-line blocking.

### Verified Optimization Results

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
> These numbers measure **transport-layer** latency inside the single-Mac link emulator and exclude physical capture, hardware encode/decode, and panel scanout latency. The startup-phase video P99 regression occurs because the updated scheduler retains more frames waiting on valid reference dependencies instead of dropping them early; reducing that startup tail further is an ongoing focus.

### Where WebRTC Still Wins (Honest Trade-offs)

TailLink is **not** a general-purpose replacement for WebRTC:
- **No browser client:** TailLink runs over raw UDP and cannot run inside web browsers.
- **No built-in STUN/TURN relay:** Cross-network connectivity relies on LAN or Tailscale mesh networking rather than ICE hole-punching and public TURN servers.
- **Apple-focused scope:** TailDesk intentionally targets native macOS-to-macOS sessions, trading universal interoperability for simplicity, speed, and zero extra dependencies.

## Features

| Category | Capabilities |
| :--- | :--- |
| **Video & Color** | Zero-copy `ScreenCaptureKit` → `VideoToolbox` HEVC (`4:2:0`) → `Metal` (`CAMetalLayer`, `displaySyncEnabled = false` for minimal desktop presentation latency). Supports **8-bit (BT.709)** and **10-bit Main10 (BT.601 matrix-matched)**, HiDPI / 1x scaling, and **30 / 60 / 90 / 120 FPS**. |
| **Transport (TailLink)** | Pure-Swift UDP with 16-byte header, always-on X25519 + AES-256-GCM, GF(2⁸) Cauchy RS FEC + Fast NACK, separate motion / input / media / bulk lanes, 50 ms feedback ABR, Wi-Fi burst pacing, and automatic reconnect. |
| **Security & Pairing** | Persistent Keychain Ed25519 device identity. LAN connections require **Pairing A** (in-person 6-digit SAS approval or 8-char single-use Crockford Base32 pairing code); peers verified directly against `tailscale status --json` under the same `UserID` pair seamlessly. |
| **Input & Cursor** | `CGEvent` injection with sanitized modifiers, left/right/middle drag, precise trackpad scroll calibration, shortcut passthrough, anti-stuck key release on blur/disconnect, sequence-protected motion vs. click ordering, and local zero-latency native cursor rendering. |
| **Audio** | Hardware-accelerated **AAC-ELD** (`kAudioFormatMPEG4AAC_ELD`, 48 kHz stereo, 10 ms frames, ~128 kbps, ~80–180 B/packet) via `ScreenCaptureKit` + `AudioToolbox`, plus optional host speaker muting during sessions. |
| **Clipboard & Files** | Bidirectional text and PNG clipboard sync with SHA-256 loop prevention, off-main-thread image reassembly, and bulk-lane isolation so screenshots never stall input. Drag-and-drop or `⌘C / ⌘V` transfers for files and folders (auto-zipped via `ditto`) with 48 KB chunks, SHA-256 verification, cancel, and retry. |
| **Unattended & Privacy** | Host service starts automatically on `:7788`, stays resident via `MenuBarExtra`, holds IOKit sleep assertions while active, supports auto-lock on disconnect, and provides a **Privacy Screen** (`sharingType = .none`, exit by pressing `Esc` twice). |

## Architecture

```text
TailDesk.app (Pure Swift 6.2 / SwiftUI Liquid Glass, macOS 26+)
 ├── Transport (TailLink)
 │    ├── TailDeskTransport       Unified TailLink facade
 │    ├── TailLinkEngine          16-byte UDP engine, lane scheduler, Fast NACK, ABR & pacing
 │    ├── TailLinkRS              GF(2^8) Cauchy Reed-Solomon FEC (NEON SIMD16 fast path)
 │    ├── TailLinkCrypto          X25519 + HKDF-SHA256 + AES-256-GCM + SipHash-2-4 control MAC
 │    ├── TailLinkSecurity        Ed25519 Keychain identity, Pairing A & Tailscale status verifier
 │    └── TailLinkSignaling       Embedded HTTP/JSON signaling & pairing server (default :7788)
 │
 ├── Media & Input
 │    ├── ScreenCaptureEngine     Multi-display zero-copy capture (HiDPI / 1x) + audio
 │    ├── HEVCCodec               Hardware VideoToolbox H.265 (8-bit BT.709 / 10-bit BT.601)
 │    ├── MetalVideoView          CVMetalTextureCache NV12 / P010 shader renderer
 │    ├── AudioEngine             Hardware AAC-ELD 48 kHz stereo 10 ms encode/decode + host mute
 │    ├── InputInjector           CGEvent mouse, drag, scroll & anti-stuck keyboard control
 │    ├── CursorMonitor           Remote cursor shape channel + local native rendering
 │    └── ClipboardSync           Bidirectional text / PNG sync (bulk lane + SHA-256 dedup)
 │
 └── App & Reliability
      ├── HostEnvironment         Pure-Swift local info, machine registry, Tailscale discovery & probe
      ├── RemoteSession           Independent multi-session windows & per-device size persistence
      ├── LANDiscovery            Bonjour (_taildesk._tcp) discovery filtered to macOS hosts
      ├── PrivacyShield           Blackout privacy overlay (double-tap Esc to dismiss)
      ├── PowerAssertionManager   IOKit display & system sleep prevention
      └── PreferencesStore        Persistent settings & launch-at-login
```

## Prerequisites

- **macOS 26.0+** (Apple Silicon recommended)
- **Xcode / Swift 6.2** command-line tools
- **Tailscale** *(optional)* for connecting across networks outside your LAN

## Quick Start

### 1. Build & Package

```bash
git clone https://github.com/tyuan511/TailDesk.git
cd TailDesk
./scripts/build.sh
```

This compiles the pure-Swift app in release mode, embeds the app icon, packages `TailDesk.app`, and signs it.

> [!TIP]
> `scripts/build.sh` automatically selects a `Developer ID Application` or `Apple Development` identity from your keychain so macOS **Screen Recording** and **Accessibility** permissions survive rebuilds. If none is found, it falls back to ad-hoc signing. You can override this with `TAILDESK_CODESIGN_IDENTITY="..."`.

### 2. Run Protocol Tests & Benchmarks

```bash
# Security, pairing, AAC-ELD roundtrip, replay protection & protocol regression suite
swiftc -O -parse-as-library \
  TailDeskApp/Sources/TailDeskApp/Media/AudioEngine.swift \
  TailDeskApp/Sources/TailDeskApp/Media/ClipboardSync.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkRS.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkSecurity.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkCrypto.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkSignaling.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkEngine.swift \
  benchmarks/realworld_v2/phase1_tests.swift \
  -o /tmp/phase1_tests && /tmp/phase1_tests
```

### Frame pacing, bandwidth and process load

```bash
./scripts/build.sh
TAILDESK_BENCH_FPS=60 ./scripts/local_bench.sh code wifi 15 /tmp/td-code.json
./scripts/bench_v2.sh --scenario 7_pause --runs 5 --fps 60
```

Keep the Mac unlocked and the viewer visible. To diagnose jitter, set `TAILDESK_BENCH_STAGES=/tmp/td-stages.csv` to write one row per actual presentation in display order (monotonic nanoseconds: source display, encode completion, transport entry, first/last receive, decode completion, Metal presentation). The CSV is written after sampling and contains no image data. The single-Mac end-to-end harness measures Metal presentations after two seconds of warmup. Additional JSON fields:

| Field | Meaning |
|---|---|
| `fps_1pct_low` | 1000 divided by the mean of the slowest 1% of frame intervals in ms (round sample count up). Higher is better. |
| `interframe_p99_ms` | Nearest-rank 99th percentile of presentation intervals. Lower is better. Not the same as glass-to-glass latency (`g2g_p99_ms`). |
| `rx_mbps` / `tx_mbps` / `bandwidth_mbps` | Viewer receive, transmit and combined average Mbps. Includes TailLink headers, FEC and retransmissions, not IP/UDP headers. This measures usage, not capacity. |
| `client_cpu_pct` / `host_cpu_pct` | Mean CPU per process; one fully occupied core is 100%, so values can exceed 100%. |
| `client_rss_mib` / `host_rss_mib` | Time-weighted mean resident memory sampled about every 250 ms. `client_peak_rss_mib` / `host_peak_rss_mib` are sampled peaks. |

Unavailable new metrics are `null`. Repeat short runs because a single stall can dominate 1% low. Transport replay uses recorded frame sizes (`benchmarks/realworld_v2/traces/`) and complete frame arrivals rather than display timestamps. It reports medians across runs; CPU and RSS include both endpoints and the emulator in one process.

### 3. Connect Two Macs

1. Launch `TailDesk.app` on the **host** Mac. The host service starts automatically on TCP `:7788`.
2. Open **Settings** and grant **Screen Recording** and **Accessibility** permissions.
3. Launch `TailDesk.app` on the **client** Mac. Nearby Macs running TailDesk appear automatically under **Devices** via Bonjour or Tailscale (or click **+** to add `<IP>:7788` manually).
4. Click **Connect**:
   - **Verified Tailscale peers** under the same account pair automatically.
   - **LAN connections** complete one-time **Pairing A** (confirm the 6-digit SAS code on the host, or enter an 8-character pairing code generated in **Settings**).

### Same-Mac Loopback Testing

For local development without a second Mac, launch a secondary host instance with an isolated ephemeral identity on a different port:

```bash
open -n ./TailDesk.app --args --dev-host 7799 --allow-input
```

Your primary TailDesk window (`:7788`) will automatically discover the `:7799` instance over Bonjour so you can test pairing and streaming end to end.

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

- **Public relay:** No built-in STUN/TURN relay server; connectivity relies on LAN or Tailscale mesh networking.
- **File transfers:** Supports single/multiple files and folders (auto-zipped), cancellation, and retry, but not resumable transfers yet.
- **Codec scope:** Hardware HEVC (`4:2:0`) only. `4:4:4` and software AV1 are intentionally disabled to avoid chroma corruption and high CPU load.
- **Platform:** Native macOS 26+ only (Apple Silicon recommended).

## License

[MIT](LICENSE)
