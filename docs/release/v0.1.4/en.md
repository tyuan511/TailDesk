## English

TailDesk `0.1.4` is a performance and polish release for Apple silicon Macs running macOS 26 or later. It unlocks Gigabit LAN streaming and file-transfer throughput, eliminates weak Wi-Fi congestion stalls, aligns Metal rendering to hardware VSync, accelerates multi-display switching, and adds automatic sync reminders for the System Background Service.

### Changes

- **Gigabit LAN streaming & file-transfer boost:** On clean direct LAN links (`RTT < 3 ms`, zero queue, zero loss), Auto Adaptive mode now dynamically expands its bitrate ceiling up to `120 Mbps` (up to `150 Mbps` for 90/120 Hz or 10-bit), accelerates ABR ramp-up, widens HEVC burst headroom, and drains large 4K/HiDPI frames with sub-3 ms pacer bursts. File transfers (Lane 1) decouple from the video bitrate cap on clean LAN links with a wider congestion window (`256`), dynamic-MTU chunks, and a 256 KB buffered receiver writer while immediately yielding to live video frames.
- **Congestion-aware HEVC motion quality (anti-stutter on Wi-Fi/WAN):** When TailLink detects wireless or WAN queue build-up, the HEVC encoder immediately tightens its burst window and lowers motion-only QP (`0.88 → 0.76`) to prevent retransmit stalls and >100 ms freezes, while keeping static screens and post-scroll text crisp (`0.94`).
- **Hardware Metal VSync phase alignment:** The viewer now anchors its adaptive render pacer to Metal's actual `presentedTime` callbacks, pulling burst wake-ups slightly ahead of the next display VSync to avoid missed refresh intervals and reduce end-to-end latency.
- **Faster multi-display switching & trackpad zoom gestures:** Switching remote monitors now reconfigures `SCStream` in place (`updateContentFilter` + `updateConfiguration`) instead of tearing down and restarting capture. Added trackpad pinch-to-1.0× snap when releasing near native scale and two-finger double-tap (`smartMagnify`) to toggle between `1.0×` and `2.0×`.
- **System Background Service config drift detection:** TailDesk now hashes the live trusted-peers list alongside ports and unlock settings, showing a **Sync Needed** status badge and highlighted **Sync Config** action in **Settings → Host** whenever preferences or trusted devices change after installing the System Background Service.

### Compatibility and notes

- Requires two Apple silicon Macs running macOS 26 or later. Update both Macs to `0.1.4` to get the full Gigabit LAN streaming, file-transfer, and congestion-control improvements.
- All Gigabit LAN boosts activate automatically only on low-RTT, zero-loss links and immediately fall back to smooth Wi-Fi/WAN pacing if network conditions change.
- If you previously installed the **System Background Service**, open **Settings → Host** after upgrading and click **Sync Config** if the **Sync Needed** indicator is shown.
- If forwarding through a firewall or Tailscale inbound proxy, allow TCP `7788` and UDP `7789` (or your configured ports in **Settings**).

### Install or update

1. On both Macs, open **Settings → Software Updates** to update from your selected source (GitHub, `ghfast.top`, or `gh-proxy.com`), or download `TailDesk-0.1.4-macOS-arm64.zip` from this release. Use the matching `.sha256` file for checksum verification.
2. For manual installation, quit TailDesk, unzip `TailDesk-0.1.4-macOS-arm64.zip`, move **TailDesk.app** to **Applications**, and reopen it.
3. On the host Mac, ensure **Screen Recording**, **Accessibility**, and **Local Network** permissions remain enabled.

If you encounter any issues, please [report them on GitHub](https://github.com/tyuan511/TailDesk/issues) with both Mac models, macOS versions, network type, display resolution, and steps to reproduce. Omit pairing codes and private data.
