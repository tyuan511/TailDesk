## English

TailDesk `0.1.7` is a connection-reliability bug-fix release for Apple silicon Macs running macOS 26 or later. It resolves cold-wake first-connect black screens on sleeping or locked host Macs and eliminates false "Screen Recording permission denied" prompts on Chinese macOS systems.

### Changes

- **Fix 10-second display sleep & lock-screen stream drops on first connect:** `PowerAssertionManager` now acquires `PreventUserIdleDisplaySleep` before declaring `UserIsActive`, holds `UserIsActive` instead of releasing it immediately at 0 ms, and periodically refreshes display activity while a remote viewer is connected to a locked host Mac. This prevents macOS `powerd`/`WindowServer` from dimming and powering off displays 10 seconds after waking onto the Lock Screen (`SCFrameStatus.stopped`).
- **Wait for sleeping displays to wake & auto-recover paused streams:** Before starting ScreenCaptureKit, the host now waits briefly for sleeping displays (`CGDisplayIsAsleep`) to finish waking and refreshes `SCShareableContent`. Manual **Retry Capture** also wakes sleeping displays first, and transient system stream stops (`SCStreamError.systemStoppedStream` / wake-transition errors) automatically wake and restart capture up to 3 times within 20 seconds.
- **Eliminate false Screen Recording permission errors:** `ScreenCaptureEngine` now forwards the underlying `Error` (preserving `SCStreamErrorDomain` and error code) instead of a plain string, ignores callbacks from retired streams, and strictly classifies only `SCStreamError.userDeclined` (`-3801`) or explicit permission-denial text as a TCC permission error—fixing false positives caused by localized Chinese ScreenCaptureKit messages containing generic capture wording.
- **Eliminate pre-frame black screen flash in the viewer:** `RemoteSession` now tracks `hasDecodedFirstFrame` so the viewer keeps its Liquid Glass connecting card visible until an actual decoded video frame arrives, rather than dismissing it early when `codec_info` is sent before capture starts. It also prevents the capture-error and lock-screen unlock overlays from overlapping.
- **Updated bilingual documentation:** Refreshed `README.md` and `README.zh-CN.md` to document recent features including remote lock-screen unlock, system background service, auto-racing updates, and permission guidance.

### Compatibility and notes

- Requires two Apple silicon Macs running macOS 26 or later. Update **both** Macs to `0.1.7` so the host uses the fixed display-wake and capture-recovery pipeline and the viewer holds its connecting state until the first decoded frame arrives.
- If you previously installed the **System Background Service**, open **Settings → Host** after upgrading and click **Sync Config** if the **Sync Needed** indicator appears.
- If forwarding through a firewall or Tailscale inbound proxy, allow TCP `7788` and UDP `7789` (or your configured ports in **Settings**).

### Install or update

1. On both Macs, open **Settings → Software Updates** to check and install updates automatically, or download `TailDesk-0.1.7-macOS-arm64.zip` from this release. Use the matching `.sha256` file for checksum verification.
2. For manual installation, quit TailDesk, unzip `TailDesk-0.1.7-macOS-arm64.zip`, move **TailDesk.app** to **Applications**, and reopen it.
3. On the host Mac, ensure **Screen Recording**, **Accessibility**, and **Local Network** permissions remain enabled.

If you encounter any issues, please [report them on GitHub](https://github.com/tyuan511/TailDesk/issues) with both Mac models, macOS versions, network type, display resolution, and steps to reproduce. Omit pairing codes and private data.
