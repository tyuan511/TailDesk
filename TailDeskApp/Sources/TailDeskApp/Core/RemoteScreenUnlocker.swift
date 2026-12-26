import AppKit
import CoreGraphics
import Foundation

struct HostLockStatus: Equatable, Sendable {
    let locked: Bool
    let loginWindow: Bool
}

enum RemoteUnlockOutcome: Sendable {
    case unlocked(alreadyUnlocked: Bool)
    case denied(String)
    case rateLimited
    case failed(String)
}

/// Monitors macOS session lock / LoginWindow state and performs rate-limited physical-keycode
/// screen unlock when explicitly authorized by the host and requested over an authenticated channel.
@MainActor
final class RemoteScreenUnlocker {
    private var unlockTask: Task<Void, Never>?
    private var lastAttemptNs: UInt64 = 0
    private var consecutiveFailures: Int = 0
    private var monitorTimer: Task<Void, Never>?
    private var lastReportedStatus: HostLockStatus?
    private let forceLoginWindowMode: Bool

    nonisolated(unsafe) private var lockObserver: NSObjectProtocol?
    nonisolated(unsafe) private var unlockObserver: NSObjectProtocol?

    var onLockStatusChanged: ((HostLockStatus) -> Void)?

    init(isLoginWindowHost: Bool = false) {
        self.forceLoginWindowMode = isLoginWindowHost
        let dnc = DistributedNotificationCenter.default()
        lockObserver = dnc.addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.emitStatusIfChanged(force: false)
            }
        }
        unlockObserver = dnc.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.consecutiveFailures = 0
                self?.emitStatusIfChanged(force: false)
            }
        }
    }

    deinit {
        if let obs = lockObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        if let obs = unlockObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
    }

    nonisolated static func querySessionStatus(forceLoginWindow: Bool = false) -> HostLockStatus {
        if forceLoginWindow {
            return HostLockStatus(locked: true, loginWindow: true)
        }
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return HostLockStatus(locked: false, loginWindow: false)
        }
        let loginDone = (dict[kCGSessionLoginDoneKey as String] as? Bool) ?? true
        let screenLocked = ((dict["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue) ?? false
        if !loginDone {
            return HostLockStatus(locked: true, loginWindow: true)
        }
        return HostLockStatus(locked: screenLocked, loginWindow: false)
    }

    func currentStatus() -> HostLockStatus {
        Self.querySessionStatus(forceLoginWindow: forceLoginWindowMode)
    }

    func startMonitoring() {
        stopMonitoring()
        emitStatusIfChanged(force: true)
        monitorTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.emitStatusIfChanged(force: false)
            }
        }
    }

    func stopMonitoring() {
        monitorTimer?.cancel()
        monitorTimer = nil
        unlockTask?.cancel()
        unlockTask = nil
        lastReportedStatus = nil
    }

    func resetSessionFailures() {
        consecutiveFailures = 0
    }

    private func emitStatusIfChanged(force: Bool) {
        let status = currentStatus()
        if !status.locked {
            consecutiveFailures = 0
        }
        if force || lastReportedStatus != status {
            lastReportedStatus = status
            onLockStatusChanged?(status)
        }
    }

    func performUnlock(
        username: String,
        password: String,
        powerAssertions: PowerAssertionManager,
        completion: @escaping @MainActor (RemoteUnlockOutcome) -> Void
    ) {
        let initial = currentStatus()
        if !initial.locked {
            consecutiveFailures = 0
            completion(.unlocked(alreadyUnlocked: true))
            return
        }
        guard !password.isEmpty else {
            completion(.failed(L10n.t("Empty password", "密码不能为空")))
            return
        }
        guard consecutiveFailures < 3 else {
            completion(.denied(L10n.t(
                "Too many failed unlock attempts in this session; unlock locally or reconnect to retry",
                "本会话连续解锁失败次数过多，已暂停重试以防系统锁定，请本地解锁或重连后再试"
            )))
            return
        }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        if lastAttemptNs != 0 && nowNs &- lastAttemptNs < 3_000_000_000 {
            completion(.rateLimited)
            return
        }
        lastAttemptNs = nowNs
        unlockTask?.cancel()

        // Wake display before typing so macOS focuses the lock screen / LoginWindow input field.
        powerAssertions.wakeDisplay()
        let isLoginWin = initial.loginWindow
        let forceLW = forceLoginWindowMode

        unlockTask = Task.detached(priority: .userInitiated) { [weak self] in
            Self.wakePointerAndFocus()
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }

            if isLoginWin && !username.isEmpty {
                // On a LoginWindow showing Name + Password fields, enter username, Tab, then password.
                Self.clearActiveField()
                Self.typeString(username)
                try? await Task.sleep(nanoseconds: 80_000_000)
                Self.postKey(code: 48, flags: []) // Tab
                try? await Task.sleep(nanoseconds: 120_000_000)
            } else {
                // Clear any stray characters without sending Esc (which sleeps the macOS lock screen).
                Self.clearActiveField()
            }

            Self.typeString(password)
            try? await Task.sleep(nanoseconds: 80_000_000)
            Self.postKey(code: 36, flags: []) // Return

            // Poll lock state for up to 3.6 seconds to confirm unlock.
            for _ in 0..<18 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                let st = Self.querySessionStatus(forceLoginWindow: forceLW)
                if !st.locked {
                    await MainActor.run {
                        self?.consecutiveFailures = 0
                        self?.emitStatusIfChanged(force: true)
                        completion(.unlocked(alreadyUnlocked: false))
                    }
                    return
                }
            }

            await MainActor.run {
                self?.consecutiveFailures += 1
                completion(.failed(L10n.t(
                    "Unlock did not succeed. Verify the Mac password, Accessibility permission, and System Background Service.",
                    "自动解锁未生效，请检查系统密码是否正确，以及被控端辅助功能权限与系统后台服务状态。"
                )))
            }
        }
    }

    // MARK: - Low-level Physical ANSI Keycode Injection

    private nonisolated static func wakePointerAndFocus() {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let nudged = CGPoint(x: bounds.midX + 6, y: bounds.midY + 6)
        if let m1 = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: center, mouseButton: .left) {
            m1.setIntegerValueField(.eventSourceUserData, value: kTailDeskInjectedEventTag)
            m1.post(tap: .cghidEventTap)
        }
        usleep(30_000)
        if let m2 = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: nudged, mouseButton: .left) {
            m2.setIntegerValueField(.eventSourceUserData, value: kTailDeskInjectedEventTag)
            m2.post(tap: .cghidEventTap)
        }
    }

    private nonisolated static func clearActiveField() {
        // Cmd+A then Delete clears any leftover text without triggering Lock Screen Esc sleep.
        postKey(code: 0, flags: .maskCommand) // A
        usleep(25_000)
        postKey(code: 51, flags: [])          // Backspace / Delete
        usleep(40_000)
    }

    private nonisolated static func typeString(_ text: String) {
        for scalar in text.unicodeScalars {
            if let (kc, shift) = ansiKeyMap[scalar] {
                postKey(code: kc, flags: shift ? .maskShift : [])
            } else {
                postUnicodeScalar(scalar)
            }
            usleep(22_000)
        }
    }

    private nonisolated static func postKey(code: CGKeyCode, flags: CGEventFlags) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true) {
            down.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: kTailDeskInjectedEventTag)
            down.post(tap: .cghidEventTap)
        }
        usleep(14_000)
        if let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
            up.flags = flags
            up.setIntegerValueField(.eventSourceUserData, value: kTailDeskInjectedEventTag)
            up.post(tap: .cghidEventTap)
        }
    }

    private nonisolated static func postUnicodeScalar(_ scalar: UnicodeScalar) {
        var utf16 = Array(String(scalar).utf16)
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true) {
            down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            down.setIntegerValueField(.eventSourceUserData, value: kTailDeskInjectedEventTag)
            down.post(tap: .cghidEventTap)
        }
        usleep(14_000)
        if let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
            up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            up.setIntegerValueField(.eventSourceUserData, value: kTailDeskInjectedEventTag)
            up.post(tap: .cghidEventTap)
        }
    }

    /// Standard US ANSI keyCode + Shift mapping for all 95 printable ASCII characters so lock-screen
    /// secure password fields receive authentic hardware keycodes instead of synthetic Unicode strings.
    private nonisolated static let ansiKeyMap: [UnicodeScalar: (CGKeyCode, Bool)] = [
        "a": (0, false), "A": (0, true),
        "s": (1, false), "S": (1, true),
        "d": (2, false), "D": (2, true),
        "f": (3, false), "F": (3, true),
        "h": (4, false), "H": (4, true),
        "g": (5, false), "G": (5, true),
        "z": (6, false), "Z": (6, true),
        "x": (7, false), "X": (7, true),
        "c": (8, false), "C": (8, true),
        "v": (9, false), "V": (9, true),
        "b": (11, false), "B": (11, true),
        "q": (12, false), "Q": (12, true),
        "w": (13, false), "W": (13, true),
        "e": (14, false), "E": (14, true),
        "r": (15, false), "R": (15, true),
        "y": (16, false), "Y": (16, true),
        "t": (17, false), "T": (17, true),
        "1": (18, false), "!": (18, true),
        "2": (19, false), "@": (19, true),
        "3": (20, false), "#": (20, true),
        "4": (21, false), "$": (21, true),
        "6": (22, false), "^": (22, true),
        "5": (23, false), "%": (23, true),
        "=": (24, false), "+": (24, true),
        "9": (25, false), "(": (25, true),
        "7": (26, false), "&": (26, true),
        "-": (27, false), "_": (27, true),
        "8": (28, false), "*": (28, true),
        "0": (29, false), ")": (29, true),
        "]": (30, false), "}": (30, true),
        "o": (31, false), "O": (31, true),
        "u": (32, false), "U": (32, true),
        "[": (33, false), "{": (33, true),
        "i": (34, false), "I": (34, true),
        "p": (35, false), "P": (35, true),
        "l": (37, false), "L": (37, true),
        "j": (38, false), "J": (38, true),
        "'": (39, false), "\"": (39, true),
        "k": (40, false), "K": (40, true),
        ";": (41, false), ":": (41, true),
        "\\": (42, false), "|": (42, true),
        ",": (43, false), "<": (43, true),
        "/": (44, false), "?": (44, true),
        "n": (45, false), "N": (45, true),
        "m": (46, false), "M": (46, true),
        ".": (47, false), ">": (47, true),
        " ": (49, false),
        "`": (50, false), "~": (50, true),
    ]
}
