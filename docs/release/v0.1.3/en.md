## English

TailDesk `0.1.3` is a feature release for Apple silicon Macs running macOS 26 or later. It adds remote lock-screen & Login Window auto-unlock backed by macOS Keychain and a system-level background service.

### Changes

- **Saved-password auto-unlock (macOS Keychain):** Store a Mac's login password (and optional username) strictly inside the client's local macOS Keychain (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`), never in JSON files, preferences, or logs. Enable **Auto-Unlock When Connecting** in a device's edit sheet or directly from the lock-screen prompt to unlock automatically over the authenticated AES-256-GCM control channel.
- **System Background Service (Lock Screen & Login Window):** Added one-click installation, config sync, and removal of macOS system LaunchAgents (`LoginWindow` + `Aqua`) in **Settings → Host**, sharing the host's Ed25519 identity, trusted peers, ports, and unlock authorization into `/Library/Application Support/TailDesk/` so unattended Macs stay reachable at the pre-login window and hand off seamlessly after login.
- **Remote lock-screen detection & unlock card:** Hosts monitor lock and Login Window state and report it live to the viewer. When a host is locked, the viewer presents a refined Liquid Glass unlock card supporting one-click Keychain unlock, inline password entry with optional Keychain persistence, rate-limited retry protection, and automatic stream recovery right after unlock.

### Compatibility and notes

- Requires two Apple silicon Macs running macOS 26 or later. Update both Macs to `0.1.3` to use remote lock-screen auto-unlock.
- On the host Mac, enable **Settings → Host → Allow Remote Screen Unlock** (disabled by default for security) and install **System Background Service** for Login Window availability.
- macOS FileVault pre-boot full-disk encryption screens cannot be unlocked remotely by any app because the OS and network stack have not yet started; use local unlock or `fdesetup authrestart` when rebooting a FileVault-enabled Mac.
- If forwarding through a firewall or Tailscale inbound proxy, allow TCP `7788` and UDP `7789` (or your configured ports in **Settings**).

### Install or update

1. On both Macs, open **Settings → Software Updates** to update from your selected source (GitHub, `ghfast.top`, or `gh-proxy.com`), or download `TailDesk-0.1.3-macOS-arm64.zip` from this release. Use the matching `.sha256` file for checksum verification.
2. For manual installation, quit TailDesk, unzip `TailDesk-0.1.3-macOS-arm64.zip`, move **TailDesk.app** to **Applications**, and reopen it.
3. On the host Mac, ensure **Screen Recording**, **Accessibility**, and **Local Network** permissions remain enabled.

If you encounter any issues, please [report them on GitHub](https://github.com/tyuan511/TailDesk/issues) with both Mac models, macOS versions, network type, display resolution, and steps to reproduce. Omit pairing codes and private data.
