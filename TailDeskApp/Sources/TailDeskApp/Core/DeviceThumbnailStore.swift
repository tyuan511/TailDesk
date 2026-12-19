import AppKit
import CoreImage
import CoreVideo
import Foundation

/// Captures and caches compact JPEG desktop preview thumbnails (`360×225`) for each remote Mac
/// so Device Cards display a crisp recent desktop preview just like UU Remote.
final class DeviceThumbnailStore: @unchecked Sendable {
    static let shared = DeviceThumbnailStore()

    private let lock = NSLock()
    private var cache: [String: NSImage] = [:]
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let queue = DispatchQueue(label: "com.taildesk.thumbs", qos: .utility)

    private static var thumbDir: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TailDesk/thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func fileURL(for key: String) -> URL {
        let safe = key.replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        return thumbDir.appendingPathComponent("\(safe).jpg")
    }

    func thumbnail(for key: String) -> NSImage? {
        lock.lock()
        if let existing = cache[key] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let url = Self.fileURL(for: key)
        guard let data = try? Data(contentsOf: url), let img = NSImage(data: data) else {
            return nil
        }
        lock.lock()
        cache[key] = img
        lock.unlock()
        return img
    }

    func saveSnapshot(pixelBuffer: CVPixelBuffer, for key: String, onSaved: (@Sendable () -> Void)? = nil) {
        nonisolated(unsafe) let pb = pixelBuffer
        queue.async { [weak self] in
            guard let self else { return }
            let ci = CIImage(cvPixelBuffer: pb)
            let ext = ci.extent
            guard ext.width > 0, ext.height > 0 else { return }
            let targetW: CGFloat = 360
            let scale = min(1.0, targetW / ext.width)
            let scaled = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let cg = self.ciContext.createCGImage(scaled, from: scaled.extent) else { return }
            let rep = NSBitmapImageRep(cgImage: cg)
            guard let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.72]) else { return }
            let url = Self.fileURL(for: key)
            try? jpg.write(to: url, options: .atomic)
            if let img = NSImage(data: jpg) {
                self.lock.lock()
                self.cache[key] = img
                self.lock.unlock()
                onSaved?()
            }
        }
    }
}
