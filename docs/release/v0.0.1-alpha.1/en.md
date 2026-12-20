## English

TailDesk’s first public alpha is for testing remote desktop sessions between two Apple silicon Macs running macOS 26 or later. Keep a backup way to reach your host while testing unattended access.

### What to try

- Find a Mac on your LAN with Bonjour or connect over Tailscale. Pair new LAN devices by comparing the six-digit code on both screens or using a one-time pairing code.
- Try the HEVC viewer with Retina scaling, stereo audio and the latency display. Switch monitors or open a second session in its own window.
- Test clipboard sync and file transfers with non-sensitive data. Turn off clipboard sync before copying passwords.

### Install and test

1. Download `TailDesk-0.0.1-alpha.1-macOS-arm64.zip` on both Macs. The adjacent `.sha256` file is optional for checksum verification.
2. Unzip, move **TailDesk.app** to **Applications**, and open it. On the host, allow Screen Recording to share the screen and Accessibility for remote input. Allow Local Network access when prompted.
3. Start hosting and connect from the other Mac. Use a trusted LAN or your own Tailscale network; don't expose the host port to the public internet.

This alpha checks for preview and stable releases. In **Settings → Software Updates**, choose GitHub, ghfast.top or gh-proxy.com for both checks and downloads. Installation on quit is optional. When [reporting a problem](https://github.com/tyuan511/TailDesk/issues), include both macOS versions, Mac models, network type and steps to reproduce. Omit pairing codes and private data.
