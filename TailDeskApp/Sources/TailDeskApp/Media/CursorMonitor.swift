import AppKit
import CryptoKit
import Foundation

/// Monitors the host's system cursor shape and emits updates only when the shape changes.
/// Paired with `showsCursor = false` on ScreenCaptureKit, this enables zero-latency local
/// cursor rendering on the client without double-cursor ghosting.
@MainActor
final class CursorMonitor {
    var onShapeChange: ((RemoteCursorShape) -> Void)?

    private var timer: Timer?
    private var lastShape: RemoteCursorShape?
    private var hashToShape: [Data: RemoteCursorShape] = [:]

    init() {
        buildLookupTable()
    }

    func start() {
        stop()
        lastShape = nil
        let shape = detectCurrentShape()
        lastShape = shape
        onShapeChange?(shape)

        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        lastShape = nil
    }

    private func tick() {
        let shape = detectCurrentShape()
        if shape != lastShape {
            lastShape = shape
            onShapeChange?(shape)
        }
    }

    private func buildLookupTable() {
        let candidates: [(NSCursor, RemoteCursorShape)] = [
            (.arrow, .arrow),
            (.iBeam, .iBeam),
            (.pointingHand, .pointingHand),
            (.crosshair, .crosshair),
            (.openHand, .openHand),
            (.closedHand, .closedHand),
            (.resizeLeftRight, .resizeLR),
            (.resizeUpDown, .resizeUD),
            (.resizeLeft, .resizeLR),
            (.resizeRight, .resizeLR),
            (.resizeUp, .resizeUD),
            (.resizeDown, .resizeUD),
            (.operationNotAllowed, .notAllowed),
            (.contextualMenu, .contextualMenu),
            (.dragCopy, .dragCopy),
            (.dragLink, .dragLink),
            (.disappearingItem, .disappearingItem),
            (.iBeamCursorForVerticalLayout, .iBeamVertical),
        ]
        for (cursor, shape) in candidates {
            if let digest = imageDigest(for: cursor.image) {
                hashToShape[digest] = shape
            }
        }
    }

    private func detectCurrentShape() -> RemoteCursorShape {
        let current = NSCursor.currentSystem ?? .arrow
        if let digest = imageDigest(for: current.image),
           let shape = hashToShape[digest] {
            return shape
        }
        return .arrow
    }

    private func imageDigest(for image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation else { return nil }
        return Data(SHA256.hash(data: tiff))
    }

    static func nsCursor(for shape: RemoteCursorShape) -> NSCursor {
        switch shape {
        case .arrow: .arrow
        case .iBeam: .iBeam
        case .pointingHand: .pointingHand
        case .crosshair: .crosshair
        case .openHand: .openHand
        case .closedHand: .closedHand
        case .resizeLR: .resizeLeftRight
        case .resizeUD: .resizeUpDown
        case .notAllowed: .operationNotAllowed
        case .contextualMenu: .contextualMenu
        case .dragCopy: .dragCopy
        case .dragLink: .dragLink
        case .disappearingItem: .disappearingItem
        case .iBeamVertical: .iBeamCursorForVerticalLayout
        }
    }
}
