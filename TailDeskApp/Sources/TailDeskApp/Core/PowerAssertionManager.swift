import Foundation
import IOKit.pwr_mgt

/// Holds macOS IOKit power assertions so an unattended host does not fall asleep
/// or turn off the display while waiting for or serving a remote desktop session.
@MainActor
final class PowerAssertionManager {
    private var systemAssertionID: IOPMAssertionID = 0
    private var displayAssertionID: IOPMAssertionID = 0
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
        }
    }

    /// Actively wakes a dimmed or sleeping host display when a remote session starts or requests wake.
    func wakeDisplay() {
        var id: IOPMAssertionID = 0
        let rc = IOPMAssertionDeclareUserActivity(
            "TailDesk 远端会话唤醒屏幕" as CFString,
            kIOPMUserActiveLocal,
            &id
        )
        if rc == kIOReturnSuccess && id != 0 {
            IOPMAssertionRelease(id)
        }
    }

    func releaseAll() {
        update(preventSystem: false, preventDisplay: false)
    }
}
