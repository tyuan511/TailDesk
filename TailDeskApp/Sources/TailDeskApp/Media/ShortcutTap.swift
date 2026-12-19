import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Captures macOS system-global shortcuts (`⌘Tab`, `⌘Space`, `⌃↑`, `⌃←/→`, `⌘H`, `⌘Q`, `⌘W`, `⌘M`, `⌘⌥Esc`)
/// via a session-level `CGEventTap` while the owning viewer window is active and focused.
/// Always leaves `⌃⌘F` untouched for native fullscreen, and reserves `⌃⌥Esc` as an instant escape hatch.
@MainActor
final class GlobalShortcutTap {
    var onForwardInput: ((RemoteInputEvent) -> Void)?
    var onEscapeTriggered: (() -> Void)?
    var onSelectDisplayIndex: ((Int) -> Void)?
    var isActiveCheck: (() -> Bool)?

    private nonisolated(unsafe) var eventTap: CFMachPort?
    private nonisolated(unsafe) var runLoopSource: CFRunLoopSource?
    private var isRunning = false
    private var swallowedKeyCodes: Set<UInt16> = []

    /// Attempts to start a `CGEventTap`. Returns `true` if the system tap succeeded
    /// (Accessibility permission granted), or `false` if caller should fall back to local monitor.
    @discardableResult
    func start() -> Bool {
        if isRunning { return true }
        guard AXIsProcessTrusted() else { return false }

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, event, userInfo -> Unmanaged<CGEvent>? in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<GlobalShortcutTap>.fromOpaque(userInfo).takeUnretainedValue()
                return me.handleEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: refcon
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = source
        self.isRunning = true
        return true
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        swallowedKeyCodes.removeAll()
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    isolated deinit {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    private func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard isActiveCheck?() == true else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        let hasCmd = flags.contains(.maskCommand)
        let hasCtrl = flags.contains(.maskControl)
        let hasOpt = flags.contains(.maskAlternate)
        let hasShift = flags.contains(.maskShift)

        // 1. Always keep Ctrl+Cmd+F local for macOS native fullscreen.
        if keyCode == 3 /* F */ && hasCmd && hasCtrl && !hasOpt && !hasShift {
            return Unmanaged.passUnretained(event)
        }

        // 2. Safety escape hatch: Ctrl+Option+Esc exits shortcut capture immediately.
        if type == .keyDown && keyCode == 53 /* Esc */ && hasCtrl && hasOpt && !hasCmd {
            onForwardInput?(.releaseAll)
            onEscapeTriggered?()
            return nil
        }

        // 3. Ctrl+Option+1..9 switches remote display locally.
        if type == .keyDown && hasCtrl && hasOpt && !hasCmd && !hasShift {
            let map: [UInt16: Int] = [18: 0, 19: 1, 20: 2, 21: 3, 23: 4, 22: 5, 26: 6, 28: 7, 25: 8]
            if let idx = map[keyCode] {
                onSelectDisplayIndex?(idx)
                return nil
            }
        }

        // 4. Intercept system-global combinations that macOS WindowServer/Dock otherwise swallows.
        let isGlobalSystemCombo: Bool = {
            if hasCmd && keyCode == 48 { return true }              // Cmd+Tab / Cmd+Shift+Tab
            if hasCmd && keyCode == 49 { return true }              // Cmd+Space (Spotlight)
            if hasCtrl && keyCode == 49 { return true }             // Ctrl+Space (Input Source)
            if hasCtrl && [123, 124, 125, 126].contains(keyCode) {  // Ctrl+Arrows (Mission Control / Spaces)
                return true
            }
            if hasCmd && hasOpt && keyCode == 53 { return true }    // Cmd+Opt+Esc (Force Quit)
            if hasCmd && hasCtrl && keyCode == 12 { return true }   // Ctrl+Cmd+Q (Lock Screen)
            if hasCmd && [4 /* H */, 12 /* Q */, 13 /* W */, 46 /* M */].contains(keyCode) {
                return true
            }
            return false
        }()

        if type == .keyUp && swallowedKeyCodes.remove(keyCode) != nil {
            let cleanFlags = InputModifierSanitizer.sanitizeCGFlags(flags.rawValue).rawValue
            onForwardInput?(.keyUp(keyCode: keyCode, flags: cleanFlags))
            return nil
        }

        if isGlobalSystemCombo && (type == .keyDown || type == .keyUp) {
            let cleanFlags = InputModifierSanitizer.sanitizeCGFlags(flags.rawValue).rawValue
            if type == .keyDown {
                swallowedKeyCodes.insert(keyCode)
                onForwardInput?(.keyDown(keyCode: keyCode, flags: cleanFlags))
            } else {
                swallowedKeyCodes.remove(keyCode)
                onForwardInput?(.keyUp(keyCode: keyCode, flags: cleanFlags))
            }
            return nil
        }

        return Unmanaged.passUnretained(event)
    }
}
