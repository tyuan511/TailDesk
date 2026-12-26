## English

TailDesk `0.1.2` is a patch release for Apple silicon Macs running macOS 26 or later. It stabilizes resolution and smoothness on headless Mac minis and LAN connections, fixes virtual display capture switching, and integrates virtual display presets directly into the **Resolution** menu.

### Changes

- **Stable resolution and smoothness on LAN:** Guarded ABR congestion drop logic against low app-limited delivery rates on static/idle desktops so brief RTT jitter no longer collapses bitrate or triggers resolution oscillation. Healthy LAN connections (`< 8 ms` RTT, `< 1%` loss) now stay locked at `100%` native resolution, and Auto mode requires `3 s` of sustained low bandwidth before downscaling.
- **Reliable headless & virtual display capture:** Fixed a stale `SCShareableContent` display-cache match that prevented newly created virtual displays from being captured, refreshed local displays on every session start, waited for the virtual display mode to settle before restarting capture and encoder, advertised a single deterministic mode per virtual display (cleanly recreating on `1x ↔ HiDPI` flips), persisted the selected virtual display preset per device, and kept the virtual display active on headless hosts instead of going black if restore is requested.
- **Unified Resolution menu:** Moved **Virtual Display** presets and **Restore Physical Display** directly into **Video & Display → Resolution** alongside current-display scaling options, with native checkmarks for the active selection.

### Compatibility and notes

- Requires two Apple silicon Macs running macOS 26 or later. Updating both Macs is recommended so both the host virtual-display / ABR fixes and the client unified **Resolution** menu take effect together.
- If forwarding through a firewall or Tailscale inbound proxy, allow TCP `7788` and UDP `7789` (or your configured ports in **Settings**).

### Install or update

1. On both Macs, open **Settings → Software Updates** to update from your selected source (GitHub, `ghfast.top`, or `gh-proxy.com`), or download `TailDesk-0.1.2-macOS-arm64.zip` from this release. Use the matching `.sha256` file for checksum verification.
2. For manual installation, quit TailDesk, unzip `TailDesk-0.1.2-macOS-arm64.zip`, move **TailDesk.app** to **Applications**, and reopen it.
3. On the host Mac, ensure **Screen Recording**, **Accessibility**, and **Local Network** permissions remain enabled.

If you encounter any issues, please [report them on GitHub](https://github.com/tyuan511/TailDesk/issues) with both Mac models, macOS versions, network type, display resolution, and steps to reproduce. Omit pairing codes and private data.
