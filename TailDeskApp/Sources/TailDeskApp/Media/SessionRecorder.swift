import AppKit
import AVFoundation
import CoreImage
import CoreVideo
import Foundation

/// Captures lossless PNG screenshots and hardware-encoded HEVC MP4 recordings
/// directly from decoded remote desktop `CVPixelBuffer` frames on the client Mac.
enum RemoteScreenshotCapture {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Saves a lossless PNG screenshot to Desktop and returns `(url, pngData)` so the caller can
    /// copy `pngData` onto `NSPasteboard.general` on `@MainActor`.
    static func saveScreenshot(pixelBuffer: CVPixelBuffer, machineName: String) -> (URL, Data)? {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }

        let safeName = machineName.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let fileName = "TailDesk-\(safeName.isEmpty ? "Remote" : safeName)-\(df.string(from: Date())).png"
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        let url = desktop.appendingPathComponent(fileName)
        do {
            try png.write(to: url, options: .atomic)
            return (url, png)
        } catch {
            return nil
        }
    }
}

/// Hardware-accelerated HEVC MP4 recorder tapping decoded client `CVPixelBuffer`s.
final class RemoteSessionRecorder: @unchecked Sendable {
    var onFailure: ((String) -> Void)?

    private let queue = DispatchQueue(label: "com.taildesk.recorder", qos: .utility)
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputURL: URL?
    private var sessionStarted = false
    private var firstFrameNs: UInt64 = 0
    private var lastPtsUs: Int64 = -1
    private var isRecordingFlag = false
    private var busyAppending = false
    private let lock = NSLock()

    deinit {
        writer?.cancelWriting()
    }

    var isRecording: Bool {
        lock.withLock { isRecordingFlag }
    }

    func start(machineName: String, width: Int, height: Int) -> URL? {
        guard width > 0, height > 0 else { return nil }
        let safeName = machineName.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let moviesDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Movies", isDirectory: true)
            .appendingPathComponent("TailDesk", isDirectory: true)
        try? FileManager.default.createDirectory(at: moviesDir, withIntermediateDirectories: true)
        let url = moviesDir.appendingPathComponent("TailDesk-\(safeName.isEmpty ? "Remote" : safeName)-\(df.string(from: Date())).mp4")
        try? FileManager.default.removeItem(at: url)

        do {
            let aw = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 16_000_000,
                ],
            ]
            let wi = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            wi.expectsMediaDataInRealTime = true
            let ad = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: wi,
                sourcePixelBufferAttributes: nil
            )
            guard aw.canAdd(wi) else { return nil }
            aw.add(wi)
            guard aw.startWriting() else { return nil }

            queue.sync {
                self.writer = aw
                self.input = wi
                self.adaptor = ad
                self.outputURL = url
                self.sessionStarted = false
                self.firstFrameNs = 0
                self.lastPtsUs = -1
                self.lock.withLock {
                    self.isRecordingFlag = true
                    self.busyAppending = false
                }
            }
            return url
        } catch {
            return nil
        }
    }

    func append(pixelBuffer: CVPixelBuffer) {
        let shouldEnqueue: Bool = lock.withLock {
            guard isRecordingFlag, !busyAppending else { return false }
            busyAppending = true
            return true
        }
        guard shouldEnqueue else { return }
        let arrivalNs = tailDeskUptimeNs()
        nonisolated(unsafe) let pb = pixelBuffer
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.lock.withLock { self.busyAppending = false } }
            guard let aw = self.writer, let wi = self.input, let ad = self.adaptor,
                  self.lock.withLock({ self.isRecordingFlag }) else { return }
            if aw.status == .failed || aw.status == .cancelled {
                self.failLocked(aw.error?.localizedDescription ?? L10n.t("Writer error", "录制写入失败"))
                return
            }
            guard wi.isReadyForMoreMediaData else { return }
            if !self.sessionStarted {
                self.sessionStarted = true
                self.firstFrameNs = arrivalNs
                self.lastPtsUs = 0
                aw.startSession(atSourceTime: .zero)
                if !ad.append(pb, withPresentationTime: .zero) {
                    self.failLocked(aw.error?.localizedDescription ?? L10n.t("Video format changed", "视频格式变化"))
                }
                return
            }
            let rawUs = arrivalNs > self.firstFrameNs ? Int64((arrivalNs - self.firstFrameNs) / 1_000) : (self.lastPtsUs + 1_000)
            let ptsUs = max(self.lastPtsUs + 1_000, rawUs)
            self.lastPtsUs = ptsUs
            let pts = CMTime(value: ptsUs, timescale: 1_000_000)
            if !ad.append(pb, withPresentationTime: pts) {
                self.failLocked(aw.error?.localizedDescription ?? L10n.t("Video format changed", "视频格式变化"))
            }
        }
    }

    private func failLocked(_ message: String) {
        lock.withLock { isRecordingFlag = false }
        let aw = writer
        writer = nil
        input = nil
        adaptor = nil
        outputURL = nil
        sessionStarted = false
        aw?.cancelWriting()
        onFailure?(message)
    }

    func stop(completion: @escaping @Sendable (URL?) -> Void) {
        lock.withLock { isRecordingFlag = false }
        // Capture `self` strongly until finishWriting completes so closing the viewer window
        // never drops `markAsFinished()` / `finishWriting()` and corrupts the MP4 `moov` atom.
        queue.async {
            guard let aw = self.writer, let wi = self.input else {
                completion(nil)
                return
            }
            let url = self.outputURL
            let hadFrames = self.sessionStarted
            self.writer = nil
            self.input = nil
            self.adaptor = nil
            self.outputURL = nil
            self.sessionStarted = false
            guard hadFrames else {
                aw.cancelWriting()
                if let url { try? FileManager.default.removeItem(at: url) }
                completion(nil)
                return
            }
            wi.markAsFinished()
            nonisolated(unsafe) let writerRef = aw
            writerRef.finishWriting {
                completion(writerRef.status == .completed ? url : nil)
            }
        }
    }
}
