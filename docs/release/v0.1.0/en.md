## English

TailDesk `0.1.0` is the first stable release for Apple silicon Macs running macOS 26 or later. It focuses on reliable cross-network connectivity over Tailscale and NATs, faster and more reliable startup on static displays, smoother WAN streaming, and a cleaner viewer interface with ready-to-use defaults.

### Highlights

- **Fixed UDP port, NAT traversal, and Tailscale reliability:** The host now listens on a configurable fixed UDP media port (default `7789`, adjustable in Settings or `0` for automatic) alongside TCP `7788` for straightforward firewall and tunnel rules. Authenticated UDP peer latching and AES-256-GCM mid-session NAT hot-migration keep sessions alive through port-rewriting NATs and local Tailscale proxies. Dynamic Path MTU Discovery (DPLPMTUD) and an initial `1172 B` Tailscale/proxy payload clamp prevent WireGuard packet fragmentation, while direct POSIX HTTP `/health` probing avoids macOS ATS and system proxy interference.
- **Reliable first-frame startup and faster connections:** Fixed a macOS 26 VideoToolbox XPC startup deadlock and static-display black screen when connecting to an idle primary display, adding one-shot `SCScreenshotManager` fallback and a client startup keyframe watchdog. Repeat connections to pinned trusted devices skip redundant Tailscale status queries, `/taillink/connect` carries initial quality and cursor preferences for immediate frame-1 alignment, and remote display lists appear without an extra round-trip.
- **Smoother WAN streaming and live telemetry:** Added adaptive WAN render pacing (bounded 2-slot jitter smoothing on WAN, zero extra buffering on LAN), faster `25 ms` receiver feedback on WAN links (`RTT >= 20 ms`), adaptive idle `kqueue` timeouts to reduce background wakeups, and zero-wire-overhead receiver latency telemetry so cross-Mac sessions report real decode and presentation timing.
- **Streamlined viewer interface and input fixes:** Added multi-display switcher tabs (`⌃⌥1–9`) to the viewer titlebar, isolated toolbar menus so submenus stay open without flickering during live streaming, and simplified the titlebar and menus with out-of-the-box defaults (automatic shortcut passthrough, bidirectional clipboard sync, local zero-latency cursor, auto text sharpening, and Wi-Fi burst pacing). Also fixed discrete mouse scroll wheels so single notches register reliably.

### Compatibility and limitations

- Requires two Apple silicon Macs running macOS 26 or later. Updating both Macs to `0.1.0` is recommended to get the full handshake, MTU discovery, NAT migration, and static-display fixes (older clients and hosts remain compatible with optional new handshake fields).
- If you forward TailDesk through a firewall or Tailscale inbound proxy, allow both TCP `7788` and UDP `7789` (or your custom ports in **Settings**).
- Keep a backup way to reach your host when using unattended remote access, and avoid exposing host ports directly to the public internet.

### Install or update

1. On both Macs, open **Settings → Software Updates** to update automatically (choose GitHub, `ghfast.top`, or `gh-proxy.com` as your update source), or download `TailDesk-0.1.0-macOS-arm64.zip` from this release. The adjacent `.sha256` file is available for checksum verification.
2. For manual installation, quit TailDesk, unzip `TailDesk-0.1.0-macOS-arm64.zip`, move **TailDesk.app** to **Applications**, and open it.
3. On the host Mac, grant **Screen Recording** and **Accessibility** permissions (and **Local Network** when prompted), start hosting, and connect from your other Mac over a trusted LAN or your own Tailscale network.

If you run into issues, please [report them on GitHub](https://github.com/tyuan511/TailDesk/issues) with both Mac models, macOS versions, network type, display setup, and reproduction steps. Omit pairing codes and private data.
