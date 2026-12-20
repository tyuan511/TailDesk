# TailDesk Repository Guidelines

Pure-Swift, zero-third-party-dependency macOS 26+ (Liquid Glass) remote desktop app.
Swift 6.2 / strict concurrency. Transport is the in-house **TailLink** protocol (UDP, X25519 + AES-256-GCM, RS FEC, HEVC video, AAC-ELD audio).

## Repository Layout

| Path | Purpose |
| --- | --- |
| `TailDeskApp/Sources/TailDeskApp/Core/` | App state & host/client logic: `AppState` (host role + app-wide state), `RemoteSession` (one outgoing viewer connection), privacy shield, input blocker, file browser, virtual display, LAN discovery, preferences, localization |
| `TailDeskApp/Sources/TailDeskApp/Media/` | Capture (ScreenCaptureKit), HEVC encode/decode, Metal renderer, audio, input injection, clipboard sync, gamepad bridge, recorder |
| `TailDeskApp/Sources/TailDeskApp/Transport/` | `TailLinkEngine` (UDP session, lanes, ABR, files), crypto/security/signaling/RS-FEC, `TailDeskTransport` facade |
| `TailDeskApp/Sources/TailDeskApp/Models/` | Shared models (`TailDeskModels.swift`) |
| `TailDeskApp/Sources/TailDeskApp/Views/` | SwiftUI views, `HugeIcon.swift` (icon set), `GlassStyles.swift` |
| `benchmarks/realworld_v2/` | Standalone tests (`phase1_tests.swift`, `cadence_tests.swift`) and benches |
| `scripts/` | `build.sh` (release build + package + sign), `local_bench.sh` |

Two roles live side by side: `AppState` = **host** (being controlled) and the owner of `sessions: [String: RemoteSession]`; each `RemoteSession` = one **client** viewer with its own `TailDeskTransport`.

## UI Icons (Mandatory)

- **All UI icons MUST use Hugeicons** via `HugeIcon`, `HugeIconView`, or `HugeLabel` defined in `TailDeskApp/Sources/TailDeskApp/Views/HugeIcon.swift`.
- **Do NOT use SF Symbols** (`Image(systemName:)` or `Label(..., systemImage:)`), including toolbar items, menus, and context menus. Do not use Unicode glyphs (`★`, `✓`…) as icons either.
- When adding a new icon, fetch the official `hugeicons` `stroke-rounded` SVG (e.g. `https://api.iconify.design/hugeicons/<name>.svg?color=%23000000`), normalize to `viewBox="0 0 24 24"`, `stroke-width="1.5"`, `stroke="#000000"`, `width="24" height="24"`, and add a case to `HugeIcon` (enum case + `svgString`). Icons render as template `NSImage` instances so light/dark vibrancy and `.foregroundStyle` tinting stay consistent.
- Verify before finishing UI work: `rg -n "systemImage:|Image\(systemName:" TailDeskApp/Sources/` → **expected: no matches**.

## UI & Layout Conventions

- All user-visible strings must use `L10n.t("English", "中文")` (never hard-code a single language, including toasts, logs shown to users, and `help(...)` tooltips).
- Keep card layouts in grids uniform in height: identical thumbnail/placeholder heights, single-line (`lineLimit(1)`) titles/subtitles, `GridItem(..., alignment: .top)`, `.top` content alignment.
- **Hit-testing**: for custom pill/chip/icon buttons put padding, background and `.contentShape(...)` **inside** the `Button` label (with `.buttonStyle(.plain)`), otherwise only the text/glyph is clickable. Icon-only buttons need a ≥ 24×24 hit area.
- Prefer glass styles from `GlassStyles.swift` (`GlassCard`, `.glassEffect`, `.buttonStyle(.glass / .glassProminent)`) over hand-rolled blur/materials.
- Anything the user can toggle should apply **live** to already-open windows/sessions (e.g. propagate via `AppState` `didSet` → `RemoteSession`), not only on next connect.

## Swift & Concurrency Rules

- `AppState` and `RemoteSession` are `@MainActor @Observable`. Transport callbacks arrive on background threads → hop with `Task { @MainActor in ... }` and capture `[weak self]`.
- State read from non-main threads (input/audio callbacks) must go through a lock-protected, `@unchecked Sendable` gate (see `HostGateState`, `StatsOverlayThrottle`, `PeerByeState`), never read `@MainActor` properties directly.
- `Identifiable` `@MainActor` classes use `let id`.
- Resources released in `deinit` of `@MainActor` types need `nonisolated(unsafe)` storage (e.g. `NotificationCenter` observers in `GamepadBridge`).
- Keep **zero warnings** in `./scripts/build.sh` output from our own code (SDK deprecation warnings in `AudioEngine.swift` are known/accepted).
- No third-party dependencies. Keep everything pure Swift + system frameworks.

## Transport / Protocol Rules

- **`TailLinkEngine.swift` must stay standalone-compilable**: `phase1_tests.swift` compiles it together with `AudioEngine.swift`, `ClipboardSync.swift`, `TailLinkRS.swift`, `TailLinkSecurity.swift`, `TailLinkCrypto.swift`, `TailLinkSignaling.swift` **without** `TailDeskModels.swift`. Do not reference app-only Swift types there — use primitives / JSON dictionaries and callbacks, and expose new behavior through `TailDeskTransport`.
- Control/input/file messages are JSON over reliable lanes (Lane 0 = control & input, Lane 1 = files). Add new control messages as `{"type": "...", ...}` and handle them on **both** `AppState.handleControlJSON` (host) and `RemoteSession.handleControlJSON` (client) as appropriate; ignore unknown types.
- **Disconnect semantics**: an authenticated `.bye` packet (or JSON `{"type":"bye"}`) means the peer ended the session intentionally → the viewer must close **without** auto-reconnect. Only transport timeouts/unexpected loss may trigger `scheduleReconnect()`.
- Resumable file transfers: receiver keeps `<sha32>.part`, reports the exact flushed offset via `file_resume_ready`; sender resumes only from that confirmed offset (`FileTransferItem.confirmedResumeOffset`).
- Host-side privileged actions (input injection, file browser, power actions, privacy shield, input lock, clipboard) must check the session is **not view-only** and that the host role is active.

## Security Rules

- Never weaken pairing: unpaired LAN peers require SAS / one-time-code pairing; only pinned-trusted peers, verified own-account Tailscale peers, or explicit `--dev-host` loopback may skip prompts.
- Remote file operations are confined by `RemoteFileBrowserHost.resolveSafePath` (symlink-resolved, root-bounded, blocked subtrees). Any new file path from the network must go through it.
- Synthetic events injected by the app must carry `kTailDeskInjectedEventTag` (so `HostInputBlocker` does not swallow them).
- Never log or persist secrets (PINs, pairing codes, private keys).

## Build & Testing

- **Package & sign Release app**: `./scripts/build.sh` (outputs signed `TailDesk.app` at repo root, signs with the local Developer ID identity).
- **SDK path**: if invoking `swift` / `swiftc` directly on this machine, pass
  `SDK="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"` (`-sdk "$SDK"`).
- **Standalone transport tests** (must pass after any transport / crypto / audio / clipboard change):
  ```bash
  SDK="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
  swiftc -O -sdk "$SDK" \
    TailDeskApp/Sources/TailDeskApp/Media/AudioEngine.swift \
    TailDeskApp/Sources/TailDeskApp/Media/ClipboardSync.swift \
    TailDeskApp/Sources/TailDeskApp/Transport/TailLinkRS.swift \
    TailDeskApp/Sources/TailDeskApp/Transport/TailLinkSecurity.swift \
    TailDeskApp/Sources/TailDeskApp/Transport/TailLinkCrypto.swift \
    TailDeskApp/Sources/TailDeskApp/Transport/TailLinkSignaling.swift \
    TailDeskApp/Sources/TailDeskApp/Transport/TailLinkEngine.swift \
    benchmarks/realworld_v2/phase1_tests.swift -o /tmp/taildesk_phase1 && /tmp/taildesk_phase1
  ```
- **Cadence tests**: `swiftc -O -sdk "$SDK" TailDeskApp/Sources/TailDeskApp/Media/VideoCadence.swift benchmarks/realworld_v2/cadence_tests.swift -o /tmp/taildesk_cadence && /tmp/taildesk_cadence`
- Remove `/tmp/taildesk_*` test binaries when done.

## Local Dual-Instance Testing

- Main app: `open -n TailDesk.app` (listens on `7788`).
- Second isolated host on the same Mac: `TailDesk.app/Contents/MacOS/TailDesk --dev-host 7789` (ephemeral Ed25519 identity + loopback auto-pair on `127.0.0.1`; `/health` on the port confirms readiness).
- Input injection on `--dev-host` is disabled by default to avoid same-Mac pointer feedback loops; pass `--allow-input` only when explicitly testing remote input injection.
- Same-Mac loopback shows the host's overlays (laser annotation, privacy shield, control bar) on top of the viewer — expected; judge those features on two machines when in doubt.
- Always restart **both** instances after rebuilding (`pkill -f "TailDesk.app/Contents/MacOS/TailDesk"` first) so you test the new binary.
- `scripts/local_bench.sh` runs the automated single-Mac bench (`--scene`, `--bench-connect`).

## Workflow Checklist (before reporting done)

1. `./scripts/build.sh` succeeds with no new warnings.
2. Hugeicons check: `rg -n "systemImage:|Image\(systemName:" TailDeskApp/Sources/` returns nothing.
3. New strings use `L10n.t`; grid cards keep uniform heights; buttons have proper hit areas.
4. Transport-touching changes: `phase1_tests` (and `cadence_tests` for cadence code) pass.
5. Behavior that users toggle applies live to open sessions.
6. Do **not** commit or push unless the user asks; when asked, use Conventional Commit style (`fix(scope): ...`, `feat(scope): ...`, `perf(scope): ...`).
