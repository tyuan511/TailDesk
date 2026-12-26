## English

TailDesk `0.1.5` is a visual, file-transfer, and software-update refinement release for Apple silicon Macs running macOS 26 or later. It introduces a redesigned minimalist ribbon-T app icon and matching menu bar glyph, overhauls the Transfers view into a full file workbench, replaces manual update-source selection with automatic multi-source racing and failover, and polishes the Liquid Glass viewer interface.

### Changes

- **Redesigned App & Menu Bar Icons:** Replaced the previous icon with a minimalist sculpted ribbon-T vector mark on a matte dark obsidian macOS squircle, paired with a matching monochrome template menu bar glyph that adapts automatically to light and dark menu bars.
- **Overhauled File Transfers Workbench:** Moved file transfers into a dedicated workbench view (`TransfersView`) featuring a drag-and-drop send target with multi-session target picker, receive-folder bar (open or change directory), status filter tabs (**All**, **Active**, **Completed**, **Failed**), instant search, remaining-time (ETA) estimates, inline file rename on disk, move-to-Trash confirmation for received files, safe cancellation when a session disconnects, and one-click batch actions (cancel active, retry failed sends, clear completed/failed/history).
- **Automatic Multi-Source Update Racing & Failover:** Removed manual update-source switching and retired `ghfast.top`. Software update checks now race GitHub, `gh-proxy.com`, and `ghproxy.net` concurrently and select the fastest healthy Ed25519-signed feed; archive downloads prefer the winning source and automatically fail over with progress reset across HTTP `503`, transient errors, or corrupted payloads.
- **Liquid Glass UI & Metal Alpha Polish:** Unified window backgrounds with native `NSColor.windowBackgroundColor`, refined the remote viewer's floating glass title bar, fullscreen control bar, connecting overlay, display tab animations, collaboration drawer, latency HUD, and remote file browser inputs, and clamped the `MetalVideoView` BGRA fragment shader output alpha to `1.0` to prevent accidental transparency bleed.

### Compatibility and notes

- Requires two Apple silicon Macs running macOS 26 or later.
- Software updates automatically race across GitHub, `gh-proxy.com`, and `ghproxy.net` while verifying every feed and archive against the pinned Ed25519 signature, SHA-256 digest, Developer ID signature, and Apple notarization.
- If you previously installed the **System Background Service**, open **Settings → Host** after upgrading and click **Sync Config** if the **Sync Needed** indicator is shown.
- If forwarding through a firewall or Tailscale inbound proxy, allow TCP `7788` and UDP `7789` (or your configured ports in **Settings**).

### Install or update

1. On both Macs, open **Settings → Software Updates** to check and install updates automatically, or download `TailDesk-0.1.5-macOS-arm64.zip` from this release. Use the matching `.sha256` file for checksum verification.
2. For manual installation, quit TailDesk, unzip `TailDesk-0.1.5-macOS-arm64.zip`, move **TailDesk.app** to **Applications**, and reopen it.
3. On the host Mac, ensure **Screen Recording**, **Accessibility**, and **Local Network** permissions remain enabled.

If you encounter any issues, please [report them on GitHub](https://github.com/tyuan511/TailDesk/issues) with both Mac models, macOS versions, network type, display resolution, and steps to reproduce. Omit pairing codes and private data.
