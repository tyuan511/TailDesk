## English

TailDesk `0.1.6` is a reliability and permissions-guidance release for Apple silicon Macs running macOS 26 or later. It fixes a macOS TCC Screen Recording failure triggered after in-app self-updates and adds clear, guided permission troubleshooting on both the host and remote viewer.

### Changes

- **Fix Screen Recording TCC denial after in-app updates:** `UpdateInstaller` now relaunches the updated `TailDesk.app` through LaunchServices (`/usr/bin/open -n`) instead of direct `posix_spawn` and waits for the retiring process to exit via `kill(pid, 0)`. This ensures macOS assigns a fresh TCC responsible process rooted at `/Applications/TailDesk.app` rather than inheriting the old trashed bundle path, preventing `SCStreamError` `-3801` ("User declined TCCs") when Trash is emptied.
- **Accurate TCC denial detection & host-side guided resolution:** `ScreenCaptureEngine` now detects ScreenCaptureKit `-3801` / TCC denial even when `CGPreflightScreenCaptureAccess()` returns a stale `true`. When Screen Recording or Accessibility permissions need attention, the host status banner no longer misreports **Ready for Remote Control**, and instead shows a clear step-by-step guidance card with one-click **Open Screen Recording**, **Open Accessibility**, **Copy Reset Command** (`tccutil reset ScreenCapture dev.fastvibe.taildesk`), and **Relaunch TailDesk** actions.
- **System Permissions section in Settings:** Added a dedicated **System Permissions** card in **Settings** displaying live status for **Screen & System Audio Recording** and **Accessibility**, with direct System Settings links, reset-command copy, and one-click relaunch.
- **Actionable remote permission card in the viewer:** When the host cannot start screen capture due to missing or expired Screen Recording permission, it notifies the connected client via `host_capture_error`. Instead of spinning indefinitely on "Connecting…", the viewer displays a 3-step fix guide for the remote Mac along with **Copy TCC Reset Command**, **Retry Capture**, and **Close** buttons.

### Compatibility and notes

- Requires two Apple silicon Macs running macOS 26 or later. Update both Macs to `0.1.6` so the host sends structured capture-permission diagnostics and uses LaunchServices on future in-app updates.
- Note that upgrading **from `0.1.5` to `0.1.6`** still executes the `0.1.5` updater once; if you ever hit a Screen Recording TCC error immediately after that transition, quit and reopen `/Applications/TailDesk.app` once. All subsequent in-app updates from `0.1.6` onward use the fixed LaunchServices relaunch path.
- If you previously installed the **System Background Service**, open **Settings → Host** after upgrading and click **Sync Config** if the **Sync Needed** indicator is shown.
- If forwarding through a firewall or Tailscale inbound proxy, allow TCP `7788` and UDP `7789` (or your configured ports in **Settings**).

### Install or update

1. On both Macs, open **Settings → Software Updates** to check and install updates automatically, or download `TailDesk-0.1.6-macOS-arm64.zip` from this release. Use the matching `.sha256` file for checksum verification.
2. For manual installation, quit TailDesk, unzip `TailDesk-0.1.6-macOS-arm64.zip`, move **TailDesk.app** to **Applications**, and reopen it.
3. On the host Mac, ensure **Screen Recording**, **Accessibility**, and **Local Network** permissions remain enabled.

If you encounter any issues, please [report them on GitHub](https://github.com/tyuan511/TailDesk/issues) with both Mac models, macOS versions, network type, display resolution, and steps to reproduce. Omit pairing codes and private data.
