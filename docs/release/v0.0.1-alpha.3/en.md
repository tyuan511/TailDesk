## English

TailDesk `0.0.1-alpha.3` is a public preview for Apple silicon Macs running macOS 26 or later. This release adds an option for sharper colored text and changes how TailDesk handles bursts of video over Wi-Fi.

### What to try

- **YUV 4:4:4 Chroma:** Turn it on in Settings or in the viewer to preserve color detail around small text and thin lines. Try it with syntax highlighting. It requires compatible hardware and can use more bandwidth.
- **Wi-Fi Burst Pacing:** TailDesk limits bitrate around periodic keyframes and restores it in stages. When several frames arrive together, the viewer briefly spaces out their presentation without adding a fixed playback buffer. The sender also coalesces duplicate repair requests and avoids repeatedly adjusting bitrate on the same feedback.
- **Concurrent transfers and audio:** File transfers yield to queued video sooner. When the audio queue stays too deep, playback preferentially trims quiet audio to limit drift.
- **Benchmark tools:** Local tests now report 1% low FPS, P99 frame intervals, UDP traffic, CPU and memory use. The end-to-end test uses actual Metal presentation times and can export per-frame timing for diagnosis.

### Testing and limitations

Local tests include simulated Wi-Fi loss and brief outages. Stutters can still occur after a dropout, and detail may briefly soften around a refresh. Results on two separate Macs still need confirmation. Keep a backup way to reach the host when testing unattended access.

### Install or update

1. On both Macs, use **Settings → Software Updates** with preview releases enabled, or download `TailDesk-0.0.1-alpha.3-macOS-arm64.zip`. The matching `.sha256` file is available for verification.
2. For manual installation, quit TailDesk, unzip the archive, move **TailDesk.app** to **Applications** and reopen it. On the host, allow Screen Recording and Accessibility. Allow Local Network access when prompted.
3. Start hosting and connect from the other Mac over a trusted LAN or your own Tailscale network.

Please [report issues](https://github.com/tyuan511/TailDesk/issues) with both Mac models, macOS versions, network type, display resolution and the settings for 4:4:4 and Wi-Fi pacing. Omit pairing codes and private data.
