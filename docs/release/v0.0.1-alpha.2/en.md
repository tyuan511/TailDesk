## English

TailDesk `0.0.1-alpha.2` is a public alpha for Apple silicon Macs running macOS 26 or later. It adds an option to hide the Dock icon and keeps device card headers aligned. Keep a backup way to reach your host while testing unattended access.

### What's changed

- **Optional Dock icon hiding**: Added a **Show in Dock** toggle (on by default) in **Settings → General & Startup** and in the menu bar menu. Turn it off to hide the Dock icon immediately and keep TailDesk running from the menu bar. Existing configurations keep the Dock icon visible by default, and the preference is saved automatically.
- **Uniform device card headers**: Moved the favorite button and latency/offline pill onto the fixed-height title row alongside the device name and group chip, keeping the host address and failover count on a fixed-height subtitle row so grid cards stay aligned.

### Test status and limitations

- Automated release checks, preference migration tests, and the release build passed on macOS. Live GUI verification of hiding and restoring the Dock icon across single- and dual-Mac setups has not yet been completed, so please test carefully after upgrading.
- Use a trusted LAN or your own Tailscale network; don't expose the host port to the public internet. Turn off clipboard sync before copying passwords.

### Install or upgrade

1. Existing `0.0.1-alpha.1` users can check **Settings → Software Updates**, or download `TailDesk-0.0.1-alpha.2-macOS-arm64.zip` manually (the adjacent `.sha256` file is optional for checksum verification).
2. Unzip, move **TailDesk.app** to **Applications** (replacing the previous version if upgrading), and open it. On a new host, allow Screen Recording to share the screen, Accessibility for remote input, and Local Network access when prompted.
3. Start hosting and connect from the other Mac.

This alpha checks for preview (Alpha, Beta, RC) and stable releases. In **Settings → Software Updates**, manually choose GitHub, ghfast.top, or gh-proxy.com for both checks and downloads (no automatic fallback). Installation on quit is optional. When [reporting a problem](https://github.com/tyuan511/TailDesk/issues), include both macOS versions, Mac models, network type, and steps to reproduce. Omit pairing codes and private data.
