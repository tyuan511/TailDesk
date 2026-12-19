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
    private var cachedBackingScales: [CGDirectDisplayID: Double] = [:]
    private let sampleQueue = DispatchQueue(label: "com.taildesk.capture", qos: .userInteractive)
    private(set) var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private(set) var showsCursor: Bool = true
    private(set) var lastOutputSize: (width: Int32, height: Int32) = (0, 0)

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

    static func backingScale(for displayID: CGDirectDisplayID) -> Double {
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               num.uint32Value == displayID {
                return max(1.0, Double(screen.backingScaleFactor))
            }
        }
        return 1.0
    }

    static func outputSize(for display: SCDisplay, backingScale: Double, config: QualityConfig) -> (width: Int, height: Int) {
        let userScale = max(0.5, min(1.0, config.scale))
        // SCDisplay.width / height are in logical points; multiply by backingScaleFactor only when HiDPI is enabled.
        let pixelFactor = config.hidpi ? max(1.0, backingScale) : 1.0
        let rawW = Double(display.width) * pixelFactor * userScale
        let rawH = Double(display.height) * pixelFactor * userScale
        let outW = max(640, Int(rawW.rounded()) & ~1)
        let outH = max(360, Int(rawH.rounded()) & ~1)
        return (outW, outH)
    }

    static func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestScreenCapturePermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    private func buildStreamConfig(display: SCDisplay, config: QualityConfig, use10Bit: Bool, showsCursor: Bool) -> SCStreamConfiguration {
        let streamCfg = SCStreamConfiguration()
        let backingScale = cachedBackingScales[display.displayID] ?? Self.backingScale(for: display.displayID)
        let (outW, outH) = Self.outputSize(for: display, backingScale: backingScale, config: config)
        streamCfg.width = outW
        streamCfg.height = outH
        streamCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(15, min(120, config.targetFps))))
        // Minimum queue depth cuts worst-case capture latency by 1 full frame (~16.7ms @ 60Hz).
        streamCfg.queueDepth = 2
        streamCfg.showsCursor = showsCursor
        // Zero-copy IOSurface: true 10-bit P010 (x420) when Main10 active, otherwise 8-bit NV12 (420v).
        streamCfg.pixelFormat = use10Bit
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        streamCfg.capturesAudio = false
        return streamCfg
    }

    func start(displayID: CGDirectDisplayID, config: QualityConfig, use10Bit: Bool = false, showsCursor: Bool = true) async throws -> (width: Int32, height: Int32) {
        await stop()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        cachedDisplays = content.displays
        var scales: [CGDirectDisplayID: Double] = [:]
        for d in content.displays {
            scales[d.displayID] = Self.backingScale(for: d.displayID)
        }
        cachedBackingScales = scales

        guard let target = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw NSError(domain: "TailDesk", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到可用显示器"])
        }
        activeDisplayID = target.displayID
        self.showsCursor = showsCursor

        let filter = SCContentFilter(display: target, excludingWindows: [])
        let streamCfg = buildStreamConfig(display: target, config: config, use10Bit: use10Bit, showsCursor: showsCursor)

        let sc = SCStream(filter: filter, configuration: streamCfg, delegate: self)
        try sc.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await sc.startCapture()
        self.stream = sc
        let size = (Int32(streamCfg.width), Int32(streamCfg.height))
        self.lastOutputSize = size
        return size
    }

    @discardableResult
    func updateConfig(config: QualityConfig, use10Bit: Bool = false, showsCursor: Bool? = nil) async -> (width: Int32, height: Int32)? {
        if let showsCursor {
            self.showsCursor = showsCursor
        }
        guard let sc = stream,
              let target = cachedDisplays.first(where: { $0.displayID == activeDisplayID }) else { return nil }
        let streamCfg = buildStreamConfig(display: target, config: config, use10Bit: use10Bit, showsCursor: self.showsCursor)
        do {
            try await sc.updateConfiguration(streamCfg)
            let size = (Int32(streamCfg.width), Int32(streamCfg.height))
            self.lastOutputSize = size
            return size
        } catch {
            return nil
        }
    }

    func setShowsCursor(_ show: Bool, config: QualityConfig, use10Bit: Bool) async {
        guard showsCursor != show else { return }
        _ = await updateConfig(config: config, use10Bit: use10Bit, showsCursor: show)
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
