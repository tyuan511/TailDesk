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
    var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()

    private let lock = NSLock()
    private var pressedKeys: Set<UInt16> = []
    private var pressedMouseButtons: Set<Int> = []
    private var lastCursorPoint: CGPoint = .zero
    private var scrollRemX: Double = 0
    private var scrollRemY: Double = 0
    private var lastScrollNs: UInt64 = 0

    static func hasAccessibilityPermission(prompt: Bool = false) -> Bool {
        let opts = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    func inject(_ event: RemoteInputEvent) {
        let bounds = CGDisplayBounds(activeDisplayID)
        guard bounds.width > 0 && bounds.height > 0 else { return }

        switch event {
        case let .mouseMove(x, y):
            let pt = mapPoint(x: x, y: y, bounds: bounds)
            lock.lock()
            lastCursorPoint = pt
            let activeBtn = activeDragButtonLocked()
            lock.unlock()

            let (type, btn) = dragEventType(for: activeBtn)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                if let b = activeBtn, b >= 2 {
                    ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(b))
                }
                ev.post(tap: .cghidEventTap)
            }

        case let .mouseMoveDelta(dx, dy):
            lock.lock()
            var pt = lastCursorPoint
            if pt == .zero {
                pt = CGPoint(x: bounds.midX, y: bounds.midY)
            }
            pt.x = max(bounds.minX, min(bounds.maxX - 1, pt.x + dx))
            pt.y = max(bounds.minY, min(bounds.maxY - 1, pt.y + dy))
            lastCursorPoint = pt
            let activeBtn = activeDragButtonLocked()
            lock.unlock()

            let (type, btn) = dragEventType(for: activeBtn)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                ev.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
                ev.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
                if let b = activeBtn, b >= 2 {
                    ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(b))
                }
                ev.post(tap: .cghidEventTap)
            }

        case let .mouseDrag(button, x, y):
            let pt = mapPoint(x: x, y: y, bounds: bounds)
            lock.lock()
            lastCursorPoint = pt
            pressedMouseButtons.insert(button)
            lock.unlock()

            let (type, btn) = dragEventType(for: button)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                if button >= 2 {
                    ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
                }
                ev.post(tap: .cghidEventTap)
            }

        case let .mouseDown(button, x, y, clickCount):
            let pt = mapPoint(x: x, y: y, bounds: bounds)
            lock.lock()
            lastCursorPoint = pt
            pressedMouseButtons.insert(button)
            lock.unlock()

            let (type, btn) = mouseButtonDown(button)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
                if button >= 2 {
                    ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
                }
                ev.post(tap: .cghidEventTap)
            }

        case let .mouseUp(button, x, y, clickCount):
            let pt = mapPoint(x: x, y: y, bounds: bounds)
            lock.lock()
            lastCursorPoint = pt
            pressedMouseButtons.remove(button)
            lock.unlock()

            let (type, btn) = mouseButtonUp(button)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
                if button >= 2 {
                    ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
                }
                ev.post(tap: .cghidEventTap)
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
                w1 = Int32(dy.rounded())
                w2 = Int32(dx.rounded())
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
                ev.post(tap: .cghidEventTap)
            }

        case let .keyDown(keyCode, flags):
            lock.lock()
            pressedKeys.insert(keyCode)
            lock.unlock()

            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: true) {
                ev.flags = InputModifierSanitizer.sanitizeCGFlags(flags)
                ev.post(tap: .cghidEventTap)
            }

        case let .keyUp(keyCode, flags):
            lock.lock()
            pressedKeys.remove(keyCode)
            lock.unlock()

            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: false) {
                ev.flags = InputModifierSanitizer.sanitizeCGFlags(flags)
                ev.post(tap: .cghidEventTap)
            }

        case let .flagsChanged(keyCode, flags):
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: false) {
                ev.type = .flagsChanged
                ev.flags = InputModifierSanitizer.sanitizeCGFlags(flags)
                ev.post(tap: .cghidEventTap)
            }

        case .releaseAll:
            releaseAll()
        }
    }

    func releaseAll() {
        lock.lock()
        let keys = pressedKeys
        let buttons = pressedMouseButtons
        let pt = lastCursorPoint
        pressedKeys.removeAll()
        pressedMouseButtons.removeAll()
        lock.unlock()

        for keyCode in keys {
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: false) {
                ev.flags = []
                ev.post(tap: .cghidEventTap)
            }
        }
        for button in buttons {
            let (type, btn) = mouseButtonUp(button)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                ev.setIntegerValueField(.mouseEventClickState, value: 1)
                ev.post(tap: .cghidEventTap)
            }
        }
        if let ev = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
            ev.type = .flagsChanged
            ev.flags = []
            ev.post(tap: .cghidEventTap)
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
