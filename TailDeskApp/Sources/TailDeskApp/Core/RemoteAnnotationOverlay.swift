import AppKit
import CoreGraphics
import Foundation

/// Transparent click-through screen annotation & laser pointer overlay shown on the host Mac
/// during remote assistance (`sharingType = .readOnly` so both host and client see live strokes).
@MainActor
final class RemoteAnnotationOverlay {
    private var window: NSWindow?
    private var canvas: AnnotationCanvasView?
    private var fadeTimer: Timer?

    func handleAnnotation(action: String, x: Double, y: Double, displayID: CGDirectDisplayID) {
        if action == "clear" {
            canvas?.clearAll()
            hideIfEmpty()
            return
        }
        ensureWindow(for: displayID)
        guard let canvas else { return }
        let pt = CGPoint(x: max(0, min(1, x)), y: max(0, min(1, y)))
        switch action {
        case "laser":
            canvas.updateLaser(normalized: pt)
        case "begin":
            canvas.beginStroke(normalized: pt)
        case "draw":
            canvas.appendStroke(normalized: pt)
        case "end":
            canvas.endStroke()
        default:
            break
        }
        ensureTimer()
    }

    func hide() {
        fadeTimer?.invalidate()
        fadeTimer = nil
        window?.orderOut(nil)
        window = nil
        canvas = nil
    }

    private func ensureWindow(for displayID: CGDirectDisplayID) {
        let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }

        if let win = window {
            if win.frame != screen.frame {
                win.setFrame(screen.frame, display: true)
            }
            win.orderFrontRegardless()
            return
        }

        let win = NSWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        win.backgroundColor = .clear
        win.isOpaque = false
        win.hasShadow = false
        win.level = .statusBar
        win.ignoresMouseEvents = true
        win.sharingType = .readOnly
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let view = AnnotationCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.autoresizingMask = [.width, .height]
        win.contentView = view
        win.orderFrontRegardless()

        self.window = win
        self.canvas = view
    }

    private func ensureTimer() {
        guard fadeTimer == nil else { return }
        fadeTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickFade()
            }
        }
    }

    private func tickFade() {
        guard let canvas else { hide(); return }
        if !canvas.pruneAndNeedsDisplay() {
            hideIfEmpty()
        }
    }

    private func hideIfEmpty() {
        if canvas?.isEmpty == true {
            hide()
        }
    }
}

private final class AnnotationCanvasView: NSView {
    private struct Stroke {
        var points: [CGPoint] // normalized 0..1 (top-left origin)
        var lastTouched: TimeInterval
        var finished: Bool
    }

    private var strokes: [Stroke] = []
    private var laserPoint: CGPoint?
    private var laserUpdatedAt: TimeInterval = 0

    var isEmpty: Bool {
        strokes.isEmpty && laserPoint == nil
    }

    func clearAll() {
        strokes.removeAll()
        laserPoint = nil
        needsDisplay = true
    }

    func updateLaser(normalized pt: CGPoint) {
        laserPoint = pt
        laserUpdatedAt = ProcessInfo.processInfo.systemUptime
        needsDisplay = true
    }

    private static let maxStrokes = 48
    private static let maxPointsPerStroke = 400

    func beginStroke(normalized pt: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        if strokes.count >= Self.maxStrokes {
            strokes.removeFirst(strokes.count - Self.maxStrokes + 1)
        }
        strokes.append(Stroke(points: [pt], lastTouched: now, finished: false))
        laserPoint = pt
        laserUpdatedAt = now
        needsDisplay = true
    }

    func appendStroke(normalized pt: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        if strokes.isEmpty || strokes.last?.finished == true {
            beginStroke(normalized: pt)
            return
        }
        if strokes[strokes.count - 1].points.count < Self.maxPointsPerStroke {
            strokes[strokes.count - 1].points.append(pt)
        }
        strokes[strokes.count - 1].lastTouched = now
        laserPoint = pt
        laserUpdatedAt = now
        needsDisplay = true
    }

    func endStroke() {
        if !strokes.isEmpty {
            strokes[strokes.count - 1].finished = true
            strokes[strokes.count - 1].lastTouched = ProcessInfo.processInfo.systemUptime
        }
        needsDisplay = true
    }

    func pruneAndNeedsDisplay() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        strokes.removeAll { s in
            if s.finished {
                return (now - s.lastTouched) > 2.8
            }
            // Also expire unfinished strokes if client lost focus/connection mid-drag.
            return (now - s.lastTouched) > 6.0
        }
        if let _ = laserPoint, (now - laserUpdatedAt) > 1.2 {
            laserPoint = nil
        }
        needsDisplay = true
        return !isEmpty
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let now = ProcessInfo.processInfo.systemUptime

        for s in strokes where s.points.count >= 2 {
            let age = s.finished ? max(0, now - s.lastTouched) : 0
            let alpha = CGFloat(max(0, min(1, 1.0 - max(0, age - 1.2) / 1.6)))
            guard alpha > 0.02 else { continue }

            let path = NSBezierPath()
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            for (idx, p) in s.points.enumerated() {
                let vx = p.x * bounds.width
                let vy = (1.0 - p.y) * bounds.height
                if idx == 0 {
                    path.move(to: NSPoint(x: vx, y: vy))
                } else {
                    path.line(to: NSPoint(x: vx, y: vy))
                }
            }
            // Outer glow
            NSColor.systemRed.withAlphaComponent(alpha * 0.35).setStroke()
            path.lineWidth = 10
            path.stroke()
            // Core laser stroke
            NSColor.systemRed.withAlphaComponent(alpha * 0.95).setStroke()
            path.lineWidth = 4
            path.stroke()
        }

        if let lp = laserPoint {
            let age = max(0, now - laserUpdatedAt)
            let alpha = CGFloat(max(0, min(1, 1.0 - age / 1.2)))
            let cx = lp.x * bounds.width
            let cy = (1.0 - lp.y) * bounds.height
            let outer = NSRect(x: cx - 14, y: cy - 14, width: 28, height: 28)
            NSColor.systemRed.withAlphaComponent(alpha * 0.28).setFill()
            NSBezierPath(ovalIn: outer).fill()
            let inner = NSRect(x: cx - 6, y: cy - 6, width: 12, height: 12)
            NSColor.systemRed.withAlphaComponent(alpha * 0.95).setFill()
            NSBezierPath(ovalIn: inner).fill()
        }
    }
}
