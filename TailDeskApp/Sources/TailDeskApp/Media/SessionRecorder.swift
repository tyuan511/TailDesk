import AppKit
import AVFoundation
import CoreImage
import CoreVideo
import Foundation

/// Captures lossless PNG screenshots and hardware-encoded HEVC MP4 recordings
/// directly from decoded remote desktop `CVPixelBuffer` frames on the client Mac.
enum RemoteScreenshotCapture {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    static func saveScreenshot(pixelBuffer: CVPixelBuffer, machineName: String) -> URL? {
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
            // Also copy screenshot to local clipboard for instant pasting.
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setData(png, forType: .png)
            return url
        } catch {
            return nil
        }
    }
}

/// Hardware-accelerated HEVC MP4 recorder tapping decoded client `CVPixelBuffer`s.
final class RemoteSessionRecorder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.taildesk.recorder", qos: .utility)
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputURL: URL?
    private var startHostNs: UInt64 = 0
    private var isRecordingFlag = false
    private let lock = NSLock()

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
            aw.startSession(atSourceTime: .zero)

            queue.sync {
                self.writer = aw
                self.input = wi
                self.adaptor = ad
                self.outputURL = url
                self.startHostNs = tailDeskUptimeNs()
                self.lock.withLock { self.isRecordingFlag = true }
            }
            return url
        } catch {
            return nil
        }
    }

    func append(pixelBuffer: CVPixelBuffer) {
        guard isRecording else { return }
        nonisolated(unsafe) let pb = pixelBuffer
        queue.async { [weak self] in
            guard let self, let wi = self.input, let ad = self.adaptor,
                  self.lock.withLock({ self.isRecordingFlag }),
                  wi.isReadyForMoreMediaData else { return }
            let elapsedNs = tailDeskUptimeNs() &- self.startHostNs
            let pts = CMTime(value: Int64(elapsedNs / 1_000), timescale: 1_000_000)
            _ = ad.append(pb, withPresentationTime: pts)
        }
    }

    func stop(completion: @escaping @Sendable (URL?) -> Void) {
        lock.withLock { isRecordingFlag = false }
        queue.async { [weak self] in
            guard let self, let aw = self.writer, let wi = self.input else {
                completion(nil)
                return
            }
            let url = self.outputURL
            self.writer = nil
            self.input = nil
            self.adaptor = nil
            self.outputURL = nil
            wi.markAsFinished()
            nonisolated(unsafe) let writerRef = aw
            writerRef.finishWriting {
                completion(writerRef.status == .completed ? url : nil)
            }
        }
    }
}
