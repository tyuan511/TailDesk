import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// `(pixelBuffer, pts, dirtyRatio, displayTimeNs, captureArrivalNs)`
    var onPixelBuffer: ((CVPixelBuffer, CMTime, Double, UInt64, UInt64) -> Void)?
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
    // Accessed only on sampleQueue. Keep one latest sample, never a FIFO.
    private var periodNs: UInt64 = 0
    private var cadence = FrameCadence()
    private var nextFrameNs: UInt64 = 0
    private var pending: (buffer: CVPixelBuffer, pts: CMTime, dirty: Double, displayNs: UInt64, arrivalNs: UInt64)?
    private var sampleStreamID: ObjectIdentifier?
    private var trailingTimer: DispatchSourceTimer?
    private let diagnostics = ProcessInfo.processInfo.environment["TAILDESK_STAGE_TIMING"] == "1"
    private var nextLog: UInt64 = 0
    private var ticks = 0
    private var submitted = 0
    private var staticFrameStreak = 0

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

    private func buildStreamConfig(display: SCDisplay, config: QualityConfig, use10Bit: Bool, showsCursor: Bool, capturesAudio: Bool) -> (SCStreamConfiguration, UInt32) {
        let streamCfg = SCStreamConfiguration()
        let backingScale = cachedBackingScales[display.displayID] ?? Self.backingScale(for: display.displayID)
        let (outW, outH) = Self.outputSize(for: display, backingScale: backingScale, config: config)
        streamCfg.width = outW
        streamCfg.height = outH
        let displayMaxHz = Int((NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        })?.maximumFramesPerSecond ?? 60))
        let limit = displayMaxHz > 0 ? displayMaxHz : 60
        let effectiveFps = max(15, min(120, Int(config.targetFps), limit))
        // At native refresh, a second strict minimum interval can reject
        // slightly early compositor ticks. Limit bursts on sampleQueue instead.
        streamCfg.minimumFrameInterval = effectiveFps == displayMaxHz
            ? .zero : CMTime(value: 1, timescale: CMTimeScale(effectiveFps))
        // One surface each for capture, the pending sample and VideoToolbox.
        streamCfg.queueDepth = 3
        if diagnostics {
            FileHandle.standardError.write(Data("[capture] requested=\(config.targetFps) display=\(displayMaxHz) effective=\(effectiveFps) depth=\(streamCfg.queueDepth)\n".utf8))
        }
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
        return (streamCfg, UInt32(effectiveFps))
    }

    func start(displayID: CGDirectDisplayID, config: QualityConfig, use10Bit: Bool = false, showsCursor: Bool = true, capturesAudio: Bool = false, targetWindowID: CGWindowID? = nil) async throws -> (width: Int32, height: Int32, fps: UInt32) {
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
        let (streamCfg, fps) = buildStreamConfig(display: target, config: config, use10Bit: use10Bit, showsCursor: showsCursor, capturesAudio: capturesAudio)
        if let wid = targetWindowID, let scWin = content.windows.first(where: { $0.windowID == wid }) {
            // Single-window capture for deterministic local benchmark (eliminates hall-of-mirrors!)
            filter = SCContentFilter(desktopIndependentWindow: scWin)
            let backingScale = cachedBackingScales[target.displayID] ?? 2.0
            let factor = config.hidpi ? max(1.0, backingScale) : 1.0
            let w = max(640, Int((scWin.frame.width * factor * max(0.5, min(1.0, config.scale))).rounded()) & ~1)
            let h = max(360, Int((scWin.frame.height * factor * max(0.5, min(1.0, config.scale))).rounded()) & ~1)
            activeWindowSize = (w, h)
            streamCfg.width = w
            streamCfg.height = h
        } else {
            activeWindowSize = nil
            filter = SCContentFilter(display: target, excludingWindows: [])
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
        setCadence(fps, for: sc)
        try await sc.startCapture()
        self.stream = sc
        return (Int32(streamCfg.width), Int32(streamCfg.height), fps)
    }

    @discardableResult
    func updateConfig(config: QualityConfig, use10Bit: Bool = false, showsCursor: Bool? = nil, capturesAudio: Bool? = nil) async -> (width: Int32, height: Int32, fps: UInt32)? {
        if let showsCursor {
            self.showsCursor = showsCursor
        }
        if let capturesAudio {
            self.capturesAudio = capturesAudio
        }
        guard let sc = stream,
              let target = cachedDisplays.first(where: { $0.displayID == activeDisplayID }) else { return nil }
        let (streamCfg, fps) = buildStreamConfig(display: target, config: config, use10Bit: use10Bit, showsCursor: self.showsCursor, capturesAudio: self.capturesAudio)
        if let winSize = activeWindowSize {
            streamCfg.width = winSize.width
            streamCfg.height = winSize.height
        }
        do {
            try await sc.updateConfiguration(streamCfg)
            guard stream === sc else { return nil }
            setCadence(fps, for: sc)
            return (Int32(streamCfg.width), Int32(streamCfg.height), fps)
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
        setCadence(0, for: nil)
        try? await sc.stopCapture()
    }

    private func setCadence(_ fps: UInt32, for source: SCStream?) {
        let sourceID = source.map(ObjectIdentifier.init)
        sampleQueue.async { [self] in
            sampleStreamID = sourceID
            periodNs = fps == 0 ? 0 : 1_000_000_000 / UInt64(fps)
            nextFrameNs = 0
            cadence = FrameCadence()
            pending = nil
            trailingTimer?.cancel()
            trailingTimer = nil
            staticFrameStreak = 0
            nextLog = 0
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        if type == .audio {
            onAudioBuffer?(sampleBuffer)
            return
        }
        guard type == .screen, sampleStreamID == ObjectIdentifier(stream), let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let arrivalNs = tailDeskUptimeNs()
        if diagnostics {
            let t = arrivalNs
            if t >= nextLog {
                if nextLog > 0 { FileHandle.standardError.write(Data("[sck] samples=\(ticks) submitted=\(submitted)\n".utf8)) }
                nextLog = t + 1_000_000_000
                ticks = 0
                submitted = 0
            }
            ticks += 1
        }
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

        guard periodNs > 0 else { return }
        // A small dirty region can still contain typing or a moving pointer.
        // Only throttle prolonged runs with no reported changed area.
        if staticFrameStreak > 4 && dirtyRatio > 0 {
            nextFrameNs = 0
            cadence = FrameCadence()
        }
        staticFrameStreak = dirtyRatio == 0 ? staticFrameStreak + 1 : 0
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        pending = (pixelBuffer, pts, dirtyRatio, displayTimeNs > 0 ? displayTimeNs : arrivalNs, arrivalNs)
        let now = DispatchTime.now().uptimeNanoseconds
        if now >= nextFrameNs {
            emitLatest(now)
        } else if trailingTimer == nil {
            // One timer for the entire burst. Replacing the pending buffer
            // must not postpone its deadline or lose the last edit on idle.
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: sampleQueue)
            timer.setEventHandler { [weak self] in
                guard let self, let current = self.trailingTimer else { return }
                let tick = DispatchTime.now().uptimeNanoseconds
                guard tick >= self.nextFrameNs else {
                    current.schedule(deadline: DispatchTime(uptimeNanoseconds: self.nextFrameNs))
                    return
                }
                self.emitLatest(tick)
            }
            timer.schedule(deadline: DispatchTime(uptimeNanoseconds: nextFrameNs))
            trailingTimer = timer
            timer.activate()
        }
    }

    private func emitLatest(_ now: UInt64) {
        guard let frame = pending else { return }
        pending = nil
        trailingTimer?.cancel()
        trailingTimer = nil
        nextFrameNs = staticFrameStreak > 4
            ? now + 125_000_000
            : cadence.afterEmission(at: now, period: periodNs)
        if diagnostics { submitted += 1 }
        onPixelBuffer?(frame.buffer, frame.pts, frame.dirty, frame.displayNs, frame.arrivalNs)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        onError?(error.localizedDescription)
    }
}
