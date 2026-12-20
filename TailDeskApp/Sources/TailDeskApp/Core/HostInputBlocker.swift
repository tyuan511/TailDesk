import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Magic tag written into `CGEventField.eventSourceUserData` by `InputInjector` so
/// `HostInputBlocker` can distinguish remote-injected events (allowed) from physical
/// local keyboard/mouse hardware events (blocked while host input lock is active).
let kTailDeskInjectedEventTag: Int64 = 0x5444_494E // "TDIN"

/// Blocks physical keyboard, mouse, and scroll input on the host Mac while allowing
/// TailDesk's own injected remote events through (equivalent to UU Remote's "Disable Host Input").
/// Press `Esc` twice locally (within 0.45s) or `⌃⌥⌘L` at any time as an emergency local unlock.
@MainActor
final class HostInputBlocker {
    private nonisolated(unsafe) var eventTap: CFMachPort?
    private nonisolated(unsafe) var runLoopSource: CFRunLoopSource?
    private(set) var isBlocking = false
    private var lastEscAt: TimeInterval = 0
    var onUnlockedLocally: (() -> Void)?

    // Privacy alone needs a working physical escape key, not an input lock.
    func configure(blocking: Bool, privacy: Bool) -> Bool {
        guard blocking || privacy else { stop(); return true }
        if eventTap != nil {
            isBlocking = blocking
            return true
        }
        guard AXIsProcessTrusted() else { return false }

        let events: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .mouseMoved, .scrollWheel,
        ]
        var mask: CGEventMask = 0
        for e in events {
            mask |= (1 << e.rawValue)
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo -> Unmanaged<CGEvent>? in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<HostInputBlocker>.fromOpaque(userInfo).takeUnretainedValue()
                return me.handleEvent(type: type, event: event)
            },
            userInfo: refcon
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
        guard CGEvent.tapIsEnabled(tap: tap) else { stop(); return false }
        isBlocking = blocking
        lastEscAt = 0
        return true
    }

    func stop() {
        guard eventTap != nil else { return }
        isBlocking = false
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

    deinit {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Fail open if the system removes our only escape route.
            stop()
            onUnlockedLocally?()
            return Unmanaged.passUnretained(event)
        }

        // Always allow events injected by TailDesk itself.
        if event.getIntegerValueField(.eventSourceUserData) == kTailDeskInjectedEventTag {
            return Unmanaged.passUnretained(event)
        }

        // Local physical emergency unlock: double-tap Esc OR Ctrl+Opt+Cmd+L.
        if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            let isEmergencyCombo = (keyCode == 37 /* L */ &&
                flags.contains(.maskControl) &&
                flags.contains(.maskAlternate) &&
                flags.contains(.maskCommand))
            if isEmergencyCombo {
                stop()
                onUnlockedLocally?()
                return nil
            }
            if keyCode == 53 /* Esc */ &&
                !flags.contains(.maskCommand) &&
                !flags.contains(.maskControl) &&
                !flags.contains(.maskAlternate) {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastEscAt <= 0.45 {
                    lastEscAt = 0
                    stop()
                    onUnlockedLocally?()
                    return nil
                } else {
                    lastEscAt = now
                }
            }
        }

        return isBlocking ? nil : Unmanaged.passUnretained(event)
    }
}
