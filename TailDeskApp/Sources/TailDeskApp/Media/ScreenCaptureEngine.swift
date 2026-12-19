import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// `(pixelBuffer, pts, dirtyRatio, displayTimeNs)`
    var onPixelBuffer: ((CVPixelBuffer, CMTime, Double, UInt64) -> Void)?
    var onAudioBuffer: ((CMSampleBuffer) -> Void)?
    var onError: ((String) -> Void)?

    private var stream: SCStream?
    private var cachedDisplays: [SCDisplay] = []
    private var cachedBackingScales: [CGDirectDisplayID: Double] = [:]
    private var activeWindowSize: (width: Int, height: Int)?
    private let sampleQueue = DispatchQueue(label: "com.taildesk.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.taildesk.capture.audio", qos: .userInteractive)
    private(set) var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private(set) var showsCursor: Bool = true
    private(set) var capturesAudio: Bool = false
    private(set) var lastOutputSize: (width: Int32, height: Int32) = (0, 0)
    private var staticFrameStreak: Int = 0
    private var lastEmitNs: UInt64 = 0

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
            let name = screen.localizedName.isEmpty ? L10n.t("Display \(idx + 1)", "显示器 \(idx + 1)") : screen.localizedName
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

    private func buildStreamConfig(display: SCDisplay, config: QualityConfig, use10Bit: Bool, showsCursor: Bool, capturesAudio: Bool) -> SCStreamConfiguration {
        let streamCfg = SCStreamConfiguration()
        let backingScale = cachedBackingScales[display.displayID] ?? Self.backingScale(for: display.displayID)
        let (outW, outH) = Self.outputSize(for: display, backingScale: backingScale, config: config)
        streamCfg.width = outW
        streamCfg.height = outH
        let displayMaxHz = Int((NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        })?.maximumFramesPerSecond ?? 60))
        let effectiveFps = max(15, min(120, min(Int(config.targetFps), max(60, displayMaxHz))))
        streamCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(effectiveFps))
        // Minimum queue depth cuts worst-case capture latency by 1 full frame (~16.7ms @ 60Hz).
        streamCfg.queueDepth = 2
        streamCfg.showsCursor = showsCursor
        // Lock capture colorspace to sRGB; per SCStream.h, colorMatrix only applies to 420v/420f (8-bit).
        streamCfg.colorSpaceName = CGColorSpace.sRGB
        if !use10Bit {
            streamCfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        }
        // Zero-copy IOSurface: true 10-bit P010 (x420) when Main10 active, otherwise 8-bit NV12 (420v).
        streamCfg.pixelFormat = use10Bit
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        streamCfg.capturesAudio = capturesAudio
        streamCfg.sampleRate = Int(AudioPCMCodec.sampleRate)
        streamCfg.channelCount = Int(AudioPCMCodec.channels)
        streamCfg.excludesCurrentProcessAudio = true
        return streamCfg
    }

    func start(displayID: CGDirectDisplayID, config: QualityConfig, use10Bit: Bool = false, showsCursor: Bool = true, capturesAudio: Bool = false, targetWindowID: CGWindowID? = nil) async throws -> (width: Int32, height: Int32) {
        await stop()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        cachedDisplays = content.displays
        var scales: [CGDirectDisplayID: Double] = [:]
        for d in content.displays {
            scales[d.displayID] = Self.backingScale(for: d.displayID)
        }
        cachedBackingScales = scales

        guard let target = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw NSError(domain: "TailDesk", code: -1, userInfo: [NSLocalizedDescriptionKey: L10n.t("No available display found", "未找到可用显示器")])
        }
        activeDisplayID = target.displayID
        self.showsCursor = showsCursor
        self.capturesAudio = capturesAudio

        let filter: SCContentFilter
        let streamCfg: SCStreamConfiguration
        if let wid = targetWindowID, let scWin = content.windows.first(where: { $0.windowID == wid }) {
            // Single-window capture for deterministic local benchmark (eliminates hall-of-mirrors!)
            filter = SCContentFilter(desktopIndependentWindow: scWin)
            let backingScale = cachedBackingScales[target.displayID] ?? 2.0
            let factor = config.hidpi ? max(1.0, backingScale) : 1.0
            let w = max(640, Int((scWin.frame.width * factor * max(0.5, min(1.0, config.scale))).rounded()) & ~1)
            let h = max(360, Int((scWin.frame.height * factor * max(0.5, min(1.0, config.scale))).rounded()) & ~1)
            activeWindowSize = (w, h)
            streamCfg = buildStreamConfig(display: target, config: config, use10Bit: use10Bit, showsCursor: showsCursor, capturesAudio: capturesAudio)
            streamCfg.width = w
            streamCfg.height = h
        } else {
            activeWindowSize = nil
            filter = SCContentFilter(display: target, excludingWindows: [])
            streamCfg = buildStreamConfig(display: target, config: config, use10Bit: use10Bit, showsCursor: showsCursor, capturesAudio: capturesAudio)
        }

        let sc = SCStream(filter: filter, configuration: streamCfg, delegate: self)
        try sc.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        if capturesAudio {
            do {
                try sc.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            } catch {
                // Fall back to video-only if audio capture isn't available on this display/session.
                self.capturesAudio = false
                streamCfg.capturesAudio = false
            }
        }
        try await sc.startCapture()
        self.stream = sc
        let size = (Int32(streamCfg.width), Int32(streamCfg.height))
        self.lastOutputSize = size
        return size
    }

    @discardableResult
    func updateConfig(config: QualityConfig, use10Bit: Bool = false, showsCursor: Bool? = nil, capturesAudio: Bool? = nil) async -> (width: Int32, height: Int32)? {
        if let showsCursor {
            self.showsCursor = showsCursor
        }
        if let capturesAudio {
            self.capturesAudio = capturesAudio
        }
        guard let sc = stream,
              let target = cachedDisplays.first(where: { $0.displayID == activeDisplayID }) else { return nil }
        let streamCfg = buildStreamConfig(display: target, config: config, use10Bit: use10Bit, showsCursor: self.showsCursor, capturesAudio: self.capturesAudio)
        if let winSize = activeWindowSize {
            streamCfg.width = winSize.width
            streamCfg.height = winSize.height
        }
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
        guard sampleBuffer.isValid else { return }
        if type == .audio {
            onAudioBuffer?(sampleBuffer)
            return
        }
        guard type == .screen, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // Inspect ScreenCaptureKit frame status & dirtyRects to throttle static desktop frames
        // (saves ~85% bandwidth during reading/coding while keeping instant 60/120fps on motion).
        var dirtyRatio = 1.0
        var displayTimeNs: UInt64 = 0
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let info = arr.first {
            if let statusRaw = info[.status] as? Int,
               let status = SCFrameStatus(rawValue: statusRaw),
               status != .complete {
                return
            }
            if let dtNum = info[.displayTime] as? NSNumber {
                displayTimeNs = machTicksToNs(dtNum.uint64Value)
            }
            if let rects = info[.dirtyRects] as? [Any], !rects.isEmpty {
                let totalArea = Double(max(1, CVPixelBufferGetWidth(pixelBuffer) * CVPixelBufferGetHeight(pixelBuffer)))
                var dirtyArea = 0.0
                for item in rects {
                    if let dict = item as? NSDictionary, let rect = CGRect(dictionaryRepresentation: dict) {
                        dirtyArea += Double(max(0, rect.width) * max(0, rect.height))
                    }
                }
                dirtyRatio = min(1.0, max(0.0, dirtyArea / totalArea))
            }
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        if dirtyRatio < 0.005 {
            staticFrameStreak += 1
            // Emit first 4 static frames at full rate so final crisp detail settles immediately,
            // then throttle static desktop heartbeat to ~8fps (125ms).
            if staticFrameStreak > 4 && (nowNs &- lastEmitNs) < 125_000_000 {
                return
            }
        } else {
            staticFrameStreak = 0
        }
        lastEmitNs = nowNs

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let resolvedDisplayNs = displayTimeNs > 0 ? displayTimeNs : tailDeskUptimeNs()
        onPixelBuffer?(pixelBuffer, pts, dirtyRatio, resolvedDisplayNs)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        onError?(error.localizedDescription)
    }
}
