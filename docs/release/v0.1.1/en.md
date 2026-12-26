## English

TailDesk `0.1.1` is a patch release for Apple silicon Macs running macOS 26 or later. It keeps text and UI sharp during rapid scrolling and removes redundant connection-source labels across the interface.

### Changes

- **Crisp text during rapid scrolling:** Raised HEVC motion encoding quality (from `0.72` to `0.88`, with static text at `0.94`), widened short burst bitrate headroom (`0.50 s` window at `1.55×`, `1.25×` under congestion), raised default Auto/Sharp bitrate headroom (starting at `32 Mbps` up to `60 Mbps` for Auto, `45 Mbps` up to `70 Mbps` for Sharp), and halved the post-scroll crisp refinement delay from `180 ms` to `90 ms`.
- **Keep native Retina resolution under normal scrolling:** Tightened automatic resolution downscaling thresholds so Auto mode keeps `100%` native Retina resolution during everyday scrolling and only scales down under sustained low-bandwidth conditions (`< 8.0 Mbps` to `80%`, `< 4.5 Mbps` to `60%`), recovering promptly at `>= 10.5 Mbps`.
- **Cleaner UI:** Removed redundant source and connection-path badges (`Saved`, `LAN`, `Tailscale`, `TailLink`) from device cards, Quick Connect, the viewer titlebar, trusted devices, and connection audit rows.

### Compatibility and notes

- Requires two Apple silicon Macs running macOS 26 or later. Because video encoding and dynamic resolution run on the host, update the host Mac to `0.1.1` to get sharper scrolling right away; updating both Macs is recommended.
- If forwarding through a firewall or Tailscale inbound proxy, allow TCP `7788` and UDP `7789` (or your configured ports in **Settings**).

### Install or update

1. On both Macs, open **Settings → Software Updates** to update from your selected source (GitHub, `ghfast.top`, or `gh-proxy.com`), or download `TailDesk-0.1.1-macOS-arm64.zip` from this release. Use the matching `.sha256` file for checksum verification.
2. For manual installation, quit TailDesk, unzip `TailDesk-0.1.1-macOS-arm64.zip`, move **TailDesk.app** to **Applications**, and reopen it.
3. On the host Mac, ensure **Screen Recording**, **Accessibility**, and **Local Network** permissions remain enabled.

If you encounter any issues, please [report them on GitHub](https://github.com/tyuan511/TailDesk/issues) with both Mac models, macOS versions, network type, display resolution, and steps to reproduce. Omit pairing codes and private data.
