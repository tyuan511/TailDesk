import ApplicationServices
import CoreGraphics
import Foundation

final class InputInjector: @unchecked Sendable {
    var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()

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
            let isLeftDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
            let type: CGEventType = isLeftDown ? .leftMouseDragged : .mouseMoved
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: .left)?
                .post(tap: .cghidEventTap)

        case let .mouseDown(button, x, y, clickCount):
            let pt = mapPoint(x: x, y: y, bounds: bounds)
            let (type, btn) = mouseButtonDown(button)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
                ev.post(tap: .cghidEventTap)
            }

        case let .mouseUp(button, x, y, clickCount):
            let pt = mapPoint(x: x, y: y, bounds: bounds)
            let (type, btn) = mouseButtonUp(button)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: btn) {
                ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
                ev.post(tap: .cghidEventTap)
            }

        case let .scroll(dx, dy):
            if let ev = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 2,
                wheel1: Int32(dy.rounded()),
                wheel2: Int32(dx.rounded()),
                wheel3: 0
            ) {
                ev.post(tap: .cghidEventTap)
            }

        case let .keyDown(keyCode, flags):
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: true) {
                ev.flags = CGEventFlags(rawValue: flags)
                ev.post(tap: .cghidEventTap)
            }

        case let .keyUp(keyCode, flags):
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: false) {
                ev.flags = CGEventFlags(rawValue: flags)
                ev.post(tap: .cghidEventTap)
            }

        case let .flagsChanged(flags):
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                ev.type = .flagsChanged
                ev.flags = CGEventFlags(rawValue: flags)
                ev.post(tap: .cghidEventTap)
            }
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
        case 2: (.otherMouseDown, .center)
        default: (.leftMouseDown, .left)
        }
    }

    private func mouseButtonUp(_ button: Int) -> (CGEventType, CGMouseButton) {
        switch button {
        case 1: (.rightMouseUp, .right)
        case 2: (.otherMouseUp, .center)
        default: (.leftMouseUp, .left)
        }
    }
}
