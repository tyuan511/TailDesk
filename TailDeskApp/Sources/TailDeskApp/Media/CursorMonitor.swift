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
    private var lastFingerprint: UInt64 = 0
    private var hashToShape: [UInt64: RemoteCursorShape] = [:]

    init() {
        buildLookupTable()
    }

    func start() {
        stop()
        lastShape = nil
        lastFingerprint = 0
        let shape = detectCurrentShape()
        lastShape = shape
        onShapeChange?(shape)

        // 40 Hz (25ms) responsive cursor shape updates using lightweight CGImage byte hash (zero TIFF encoding).
        timer = Timer.scheduledTimer(withTimeInterval: 0.025, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        lastShape = nil
        lastFingerprint = 0
    }

    private func tick() {
        let current = NSCursor.currentSystem ?? .arrow
        let fp = fastFingerprint(for: current)
        guard fp != lastFingerprint else { return }
        lastFingerprint = fp
        let shape = hashToShape[fp] ?? .arrow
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
            let fp = fastFingerprint(for: cursor)
            if fp != 0 {
                hashToShape[fp] = shape
            }
        }
    }

    private func detectCurrentShape() -> RemoteCursorShape {
        let current = NSCursor.currentSystem ?? .arrow
        let fp = fastFingerprint(for: current)
        lastFingerprint = fp
        return hashToShape[fp] ?? .arrow
    }

    /// Lightweight FNV-1a fingerprint over cursor hotspot + dimensions + raw CGImage pixels
    /// (avoids expensive 20 Hz `NSImage.tiffRepresentation` + SHA-256 on `@MainActor`).
    private func fastFingerprint(for cursor: NSCursor) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        @inline(__always) func mix(_ v: UInt64) {
            h ^= v
            h &*= 1099511628211
        }
        let img = cursor.image
        mix(UInt64(bitPattern: Int64(cursor.hotSpot.x.rounded())))
        mix(UInt64(bitPattern: Int64(cursor.hotSpot.y.rounded())))
        mix(UInt64(bitPattern: Int64(img.size.width.rounded())))
        mix(UInt64(bitPattern: Int64(img.size.height.rounded())))

        if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let provider = cg.dataProvider,
           let cfData = provider.data,
           let ptr = CFDataGetBytePtr(cfData) {
            return withExtendedLifetime(cfData) {
                let len = CFDataGetLength(cfData)
                mix(UInt64(cg.width))
                mix(UInt64(cg.height))
                // Stride by 8 bytes for sub-microsecond hashing while distinguishing all cursor shapes.
                var i = 0
                while i + 8 <= len {
                    let word = UnsafeRawPointer(ptr.advanced(by: i)).loadUnaligned(as: UInt64.self)
                    mix(word)
                    i += 8
                }
                return h
            }
        }
        if let tiff = img.tiffRepresentation {
            let digest = SHA256.hash(data: tiff)
            return digest.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        }
        return h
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
