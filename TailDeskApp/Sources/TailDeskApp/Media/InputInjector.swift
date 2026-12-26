import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

enum InputModifierSanitizer {
    /// Converts AppKit `NSEvent.ModifierFlags` into a clean `CGEventFlags` bitmask
    /// containing only standard hardware modifier bits (no private/reserved bits).
    static func cgFlags(from nsFlags: NSEvent.ModifierFlags) -> UInt64 {
        var cg = CGEventFlags()
        if nsFlags.contains(.capsLock) { cg.insert(.maskAlphaShift) }
        if nsFlags.contains(.shift) { cg.insert(.maskShift) }
        if nsFlags.contains(.control) { cg.insert(.maskControl) }
        if nsFlags.contains(.option) { cg.insert(.maskAlternate) }
        if nsFlags.contains(.command) { cg.insert(.maskCommand) }
        if nsFlags.contains(.numericPad) { cg.insert(.maskNumericPad) }
        if nsFlags.contains(.function) { cg.insert(.maskSecondaryFn) }
        return cg.rawValue
    }

    static func sanitizeCGFlags(_ raw: UInt64) -> CGEventFlags {
        let allowed: CGEventFlags = [
            .maskAlphaShift,
            .maskShift,
            .maskControl,
            .maskAlternate,
            .maskCommand,
            .maskNumericPad,
            .maskSecondaryFn,
        ]
        return CGEventFlags(rawValue: raw).intersection(allowed)
    }
}

final class InputInjector: @unchecked Sendable {
    private let lock = NSLock()
    private var _activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    var activeDisplayID: CGDirectDisplayID {
        get { lock.withLock { _activeDisplayID } }
        set {
            lock.withLock {
                if _activeDisplayID != newValue {
                    _activeDisplayID = newValue
                    hasCursorPoint = false
                }
            }
        }
    }

    private var pressedKeys: Set<UInt16> = []
    private var pressedModifierKeys: Set<UInt16> = []
    private var pressedMouseButtons: Set<Int> = []
    private var lastCursorPoint: CGPoint = .zero
    private var hasCursorPoint = false
    private var scrollRemX: Double = 0
    private var scrollRemY: Double = 0
    private var lastScrollNs: UInt64 = 0

    static func hasAccessibilityPermission(prompt: Bool = false) -> Bool {
        let opts = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    private func postEvent(_ ev: CGEvent?) {
        guard let ev else { return }
        ev.setIntegerValueField(.eventSourceUserData, value: kTailDeskInjectedEventTag)
        ev.post(tap: .cghidEventTap)
    }

    func inject(_ event: RemoteInputEvent) {
        let did = activeDisplayID
        let bounds = CGDisplayBounds(did)
        guard bounds.width > 0 && bounds.height > 0 else { return }

        switch event {
        case let .mouseMove(x, y):
            let pt = mapPoint(x: x, y: y, bounds: bounds)
            lock.lock()
            lastCursorPoint = pt
            hasCursorPoint = true
            let activeBtn = activeDragButtonLocked()
            lock.unlock()

            let (type, btn) = dragEventType(for: activeBtn)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                if let b = activeBtn, b >= 2 {
                    ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(b))
                }
                postEvent(ev)
            }

        case let .mouseMoveDelta(dx, dy):
            lock.lock()
            var pt = hasCursorPoint ? lastCursorPoint : CGPoint(x: bounds.midX, y: bounds.midY)
            pt.x = max(bounds.minX, min(bounds.maxX - 1, pt.x + dx))
            pt.y = max(bounds.minY, min(bounds.maxY - 1, pt.y + dy))
            lastCursorPoint = pt
            hasCursorPoint = true
            let activeBtn = activeDragButtonLocked()
            lock.unlock()

            let (type, btn) = dragEventType(for: activeBtn)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                ev.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
                ev.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
                if let b = activeBtn, b >= 2 {
                    ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(b))
                }
                postEvent(ev)
            }

        case let .mouseDrag(button, x, y):
            let pt = mapPoint(x: x, y: y, bounds: bounds)
            lock.lock()
            lastCursorPoint = pt
            hasCursorPoint = true
            pressedMouseButtons.insert(button)
            lock.unlock()

            let (type, btn) = dragEventType(for: button)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                if button >= 2 {
                    ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
                }
                postEvent(ev)
            }

        case let .mouseDown(button, x, y, clickCount, relative):
            let pt: CGPoint
            lock.lock()
            if relative {
                pt = hasCursorPoint ? lastCursorPoint : CGPoint(x: bounds.midX, y: bounds.midY)
            } else {
                pt = mapPoint(x: x, y: y, bounds: bounds)
            }
            lastCursorPoint = pt
            hasCursorPoint = true
            pressedMouseButtons.insert(button)
            lock.unlock()

            let (type, btn) = mouseButtonDown(button)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
                if button >= 2 {
                    ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
                }
                postEvent(ev)
            }

        case let .mouseUp(button, x, y, clickCount, relative):
            let pt: CGPoint
            lock.lock()
            if relative {
                pt = hasCursorPoint ? lastCursorPoint : CGPoint(x: bounds.midX, y: bounds.midY)
            } else {
                pt = mapPoint(x: x, y: y, bounds: bounds)
            }
            lastCursorPoint = pt
            hasCursorPoint = true
            pressedMouseButtons.remove(button)
            lock.unlock()

            let (type, btn) = mouseButtonUp(button)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
                if button >= 2 {
                    ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
                }
                postEvent(ev)
            }

        case let .scroll(dx, dy, continuous, phase, momentumPhase):
            let units: CGScrollEventUnit = continuous ? .pixel : .line
            let w1: Int32
            let w2: Int32
            if continuous {
                // Accumulate fractional trackpad deltas so slow precision scrolling never gets rounded to 0.
                let now = tailDeskUptimeNs()
                lock.lock()
                if now &- lastScrollNs > 150_000_000 {
                    scrollRemX = 0
                    scrollRemY = 0
                }
                lastScrollNs = now
                if (dx > 0 && scrollRemX < 0) || (dx < 0 && scrollRemX > 0) { scrollRemX = 0 }
                if (dy > 0 && scrollRemY < 0) || (dy < 0 && scrollRemY > 0) { scrollRemY = 0 }
                let totalY = dy + scrollRemY
                let totalX = dx + scrollRemX
                w1 = Int32(totalY.rounded(.towardZero))
                w2 = Int32(totalX.rounded(.towardZero))
                scrollRemY = totalY - Double(w1)
                scrollRemX = totalX - Double(w2)
                lock.unlock()
            } else {
                // Never drop sub-1.0 discrete wheel deltas (e.g. ±0.1 from NSEvent.scrollingDeltaY).
                let discreteLine: (Double) -> Int32 = { v in
                    guard abs(v) >= 0.01 else { return 0 }
                    let r = Int32(v.rounded())
                    return r != 0 ? r : (v > 0 ? 1 : -1)
                }
                w1 = discreteLine(dy)
                w2 = discreteLine(dx)
            }
            guard w1 != 0 || w2 != 0 || phase != 0 || momentumPhase != 0 || (continuous && (abs(dy) >= 0.05 || abs(dx) >= 0.05)) else { return }
            if let ev = CGEvent(
                scrollWheelEvent2Source: nil,
                units: units,
                wheelCount: 2,
                wheel1: w1,
                wheel2: w2,
                wheel3: 0
            ) {
                ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: continuous ? 1 : 0)
                if continuous {
                    ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(w1))
                    ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(w2))
                    ev.setIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Int64((dy * 65536.0).rounded()))
                    ev.setIntegerValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Int64((dx * 65536.0).rounded()))
                }
                if phase != 0 {
                    ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
                }
                if momentumPhase != 0 {
                    ev.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentumPhase))
                }
                postEvent(ev)
            }

        case let .keyDown(keyCode, flags):
            lock.lock()
            pressedKeys.insert(keyCode)
            lock.unlock()

            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: true) {
                ev.flags = InputModifierSanitizer.sanitizeCGFlags(flags)
                postEvent(ev)
            }

        case let .keyUp(keyCode, flags):
            lock.lock()
            pressedKeys.remove(keyCode)
            lock.unlock()

            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: false) {
                ev.flags = InputModifierSanitizer.sanitizeCGFlags(flags)
                postEvent(ev)
            }

        case let .flagsChanged(keyCode, flags):
            let clean = InputModifierSanitizer.sanitizeCGFlags(flags)
            lock.lock()
            if clean.isEmpty {
                pressedModifierKeys.removeAll()
            } else if keyCode != 0 {
                if Self.isModifierActive(keyCode: keyCode, flags: clean) {
                    pressedModifierKeys.insert(keyCode)
                } else {
                    pressedModifierKeys.remove(keyCode)
                }
            }
            lock.unlock()
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: false) {
                ev.type = .flagsChanged
                ev.flags = clean
                postEvent(ev)
            }

        case .releaseAll:
            releaseAll()
        }
    }

    func releaseAll() {
        lock.lock()
        let keys = pressedKeys
        let modKeys = pressedModifierKeys
        let buttons = pressedMouseButtons
        let pt = lastCursorPoint
        pressedKeys.removeAll()
        pressedModifierKeys.removeAll()
        pressedMouseButtons.removeAll()
        lock.unlock()

        for keyCode in keys {
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: false) {
                ev.flags = []
                postEvent(ev)
            }
        }
        for button in buttons {
            let (type, btn) = mouseButtonUp(button)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                ev.setIntegerValueField(.mouseEventClickState, value: 1)
                if button >= 2 {
                    ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
                }
                postEvent(ev)
            }
        }
        let modsToRelease: [UInt16] = modKeys.isEmpty ? [55, 56, 58, 59] : Array(modKeys)
        for modKey in modsToRelease {
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(modKey), keyDown: false) {
                ev.type = .flagsChanged
                ev.flags = []
                postEvent(ev)
            }
        }
    }

    private static func isModifierActive(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        switch keyCode {
        case 54, 55: return flags.contains(.maskCommand)
        case 56, 60: return flags.contains(.maskShift)
        case 58, 61: return flags.contains(.maskAlternate)
        case 59, 62: return flags.contains(.maskControl)
        case 57: return flags.contains(.maskAlphaShift)
        case 63: return flags.contains(.maskSecondaryFn)
        default: return !flags.isEmpty
        }
    }

    private func activeDragButtonLocked() -> Int? {
        if pressedMouseButtons.contains(0) || CGEventSource.buttonState(.combinedSessionState, button: .left) {
            return 0
        }
        if pressedMouseButtons.contains(1) || CGEventSource.buttonState(.combinedSessionState, button: .right) {
            return 1
        }
        if let extra = pressedMouseButtons.first(where: { $0 >= 2 }) {
            return extra
        }
        if CGEventSource.buttonState(.combinedSessionState, button: .center) {
            return 2
        }
        return nil
    }

    private func dragEventType(for button: Int?) -> (CGEventType, CGMouseButton) {
        switch button {
        case 0: (.leftMouseDragged, .left)
        case 1: (.rightMouseDragged, .right)
        case let b? where b >= 2: (.otherMouseDragged, .center)
        default: (.mouseMoved, .left)
        }
    }

    private func mapPoint(x: Double, y: Double, bounds: CGRect) -> CGPoint {
        let cx = max(0, min(1, x))
        let cy = max(0, min(1, y))
        return CGPoint(
            x: bounds.origin.x + cx * bounds.size.width,
            y: bounds.origin.y + cy * bounds.size.height
        )
    }

    private func mouseButtonDown(_ button: Int) -> (CGEventType, CGMouseButton) {
        switch button {
        case 1: (.rightMouseDown, .right)
        case let b where b >= 2: (.otherMouseDown, .center)
        default: (.leftMouseDown, .left)
        }
    }

    private func mouseButtonUp(_ button: Int) -> (CGEventType, CGMouseButton) {
        switch button {
        case 1: (.rightMouseUp, .right)
        case let b where b >= 2: (.otherMouseUp, .center)
        default: (.leftMouseUp, .left)
        }
    }
}
