import Foundation
import IOKit.pwr_mgt

/// Holds macOS IOKit power assertions so an unattended host does not fall asleep
/// or turn off the display while waiting for or serving a remote desktop session.
@MainActor
final class PowerAssertionManager {
    private var systemAssertionID: IOPMAssertionID = 0
    private var displayAssertionID: IOPMAssertionID = 0
    private var userActivityAssertionID: IOPMAssertionID = 0
    private var userActivityReleaseTask: Task<Void, Never>?
    private var lockKeepAwakeTask: Task<Void, Never>?
    private(set) var isPreventingSystemSleep = false
    private(set) var isPreventingDisplaySleep = false

    func update(preventSystem: Bool, preventDisplay: Bool) {
        if preventSystem && !isPreventingSystemSleep {
            var id: IOPMAssertionID = 0
            let rc = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "TailDesk 被控服务保活" as CFString,
                &id
            )
            if rc == kIOReturnSuccess {
                systemAssertionID = id
                isPreventingSystemSleep = true
            }
        } else if !preventSystem && isPreventingSystemSleep {
            IOPMAssertionRelease(systemAssertionID)
            systemAssertionID = 0
            isPreventingSystemSleep = false
        }

        if preventDisplay && !isPreventingDisplaySleep {
            var id: IOPMAssertionID = 0
            let rc = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "TailDesk 远程桌面会话活跃" as CFString,
                &id
            )
            if rc == kIOReturnSuccess {
                displayAssertionID = id
                isPreventingDisplaySleep = true
            }
        } else if !preventDisplay && isPreventingDisplaySleep {
            IOPMAssertionRelease(displayAssertionID)
            displayAssertionID = 0
            isPreventingDisplaySleep = false
            setLockScreenKeepAwake(false)
        }
    }

    /// Actively wakes a dimmed or sleeping host display when a remote session starts or requests wake.
    /// Holds the `UserIsActive` assertion briefly instead of releasing at 0ms so `powerd` does not
    /// immediately arm a 10s lock-screen dim-to-sleep timer (`kerAssertionBits == 0`).
    func wakeDisplay(holdSeconds: Double = 6.0) {
        var id: IOPMAssertionID = 0
        let rc = IOPMAssertionDeclareUserActivity(
            "TailDesk 远端会话唤醒屏幕" as CFString,
            kIOPMUserActiveLocal,
            &id
        )
        guard rc == kIOReturnSuccess, id != 0 else { return }
        let previousID = userActivityAssertionID
        userActivityAssertionID = id
        if previousID != 0 {
            IOPMAssertionRelease(previousID)
        }
        userActivityReleaseTask?.cancel()
        let clampedHold = max(1.0, holdSeconds)
        userActivityReleaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(clampedHold))
            guard let self, !Task.isCancelled, self.userActivityAssertionID == id else { return }
            IOPMAssertionRelease(id)
            self.userActivityAssertionID = 0
            self.userActivityReleaseTask = nil
        }
    }

    /// On macOS Lock Screen, `PreventUserIdleDisplaySleep` alone does not prevent `loginwindow`
    /// from dimming and powering off displays after ~10s. Periodically refresh `UserIsActive`
    /// while a remote viewer is connected to a locked Mac so ScreenCaptureKit stays alive.
    func setLockScreenKeepAwake(_ active: Bool) {
        if active {
            guard lockKeepAwakeTask == nil else { return }
            wakeDisplay(holdSeconds: 8.0)
            lockKeepAwakeTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(6))
                    guard let self, !Task.isCancelled else { return }
                    self.wakeDisplay(holdSeconds: 8.0)
                }
            }
        } else {
            lockKeepAwakeTask?.cancel()
            lockKeepAwakeTask = nil
        }
    }

    func releaseAll() {
        setLockScreenKeepAwake(false)
        userActivityReleaseTask?.cancel()
        userActivityReleaseTask = nil
        if userActivityAssertionID != 0 {
            IOPMAssertionRelease(userActivityAssertionID)
            userActivityAssertionID = 0
        }
        update(preventSystem: false, preventDisplay: false)
    }
}
