import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    var onPixelBuffer: ((CVPixelBuffer, CMTime) -> Void)?
    var onError: ((String) -> Void)?

    private var stream: SCStream?
    private var cachedDisplays: [SCDisplay] = []
    private let sampleQueue = DispatchQueue(label: "com.taildesk.capture", qos: .userInteractive)
    private(set) var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()

    static func enumerateDisplays() async -> [DisplayInfo] {
        var result: [DisplayInfo] = []
        let screens = NSScreen.screens
        let primaryID = CGMainDisplayID()
        for (idx, screen) in screens.enumerated() {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let did = num.uint32Value
            let scale = Double(screen.backingScaleFactor)
            let w = UInt32((screen.frame.width * screen.backingScaleFactor).rounded())
            let h = UInt32((screen.frame.height * screen.backingScaleFactor).rounded())
            let hz = Double(screen.maximumFramesPerSecond)
            let name = screen.localizedName.isEmpty ? "显示器 \(idx + 1)" : screen.localizedName
            result.append(DisplayInfo(
                id: did,
                name: name,
                width: w,
                height: h,
                backingScale: scale,
                refreshRate: hz > 0 ? hz : 60,
                isPrimary: did == primaryID
            ))
        }
        return result
    }

    static func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestScreenCapturePermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    private func buildStreamConfig(display: SCDisplay, config: QualityConfig, use10Bit: Bool) -> SCStreamConfiguration {
        let streamCfg = SCStreamConfiguration()
        let scale = max(0.5, min(1.0, config.scale))
        let outW = Int((Double(display.width) * scale).rounded()) & ~1
        let outH = Int((Double(display.height) * scale).rounded()) & ~1
        streamCfg.width = max(640, outW)
        streamCfg.height = max(360, outH)
        streamCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(15, min(120, config.targetFps))))
        // Minimum queue depth cuts worst-case capture latency by 1 full frame (~16.7ms @ 60Hz).
        streamCfg.queueDepth = 2
        streamCfg.showsCursor = true
        // Zero-copy IOSurface: true 10-bit P010 (x420) when Main10 active, otherwise 8-bit NV12 (420v).
        streamCfg.pixelFormat = use10Bit
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        streamCfg.capturesAudio = false
        return streamCfg
    }

    func start(displayID: CGDirectDisplayID, config: QualityConfig, use10Bit: Bool = false) async throws -> (width: Int32, height: Int32) {
        await stop()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        cachedDisplays = content.displays
        guard let target = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw NSError(domain: "TailDesk", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到可用显示器"])
        }
        activeDisplayID = target.displayID

        let filter = SCContentFilter(display: target, excludingWindows: [])
        let streamCfg = buildStreamConfig(display: target, config: config, use10Bit: use10Bit)

        let sc = SCStream(filter: filter, configuration: streamCfg, delegate: self)
        try sc.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await sc.startCapture()
        self.stream = sc
        return (Int32(streamCfg.width), Int32(streamCfg.height))
    }

    func updateConfig(config: QualityConfig, use10Bit: Bool = false) async {
        guard let sc = stream,
              let target = cachedDisplays.first(where: { $0.displayID == activeDisplayID }) else { return }
        let streamCfg = buildStreamConfig(display: target, config: config, use10Bit: use10Bit)
        try? await sc.updateConfiguration(streamCfg)
    }

    func stop() async {
        guard let sc = stream else { return }
        stream = nil
        try? await sc.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        onPixelBuffer?(pixelBuffer, pts)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        onError?(error.localizedDescription)
    }
}
