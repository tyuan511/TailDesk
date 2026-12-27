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
    var onError: ((any Error) -> Void)?

    private struct AppliedStreamConfig: Equatable {
        var displayID: CGDirectDisplayID
        var width: Int
        var height: Int
        var fps: UInt32
        var use10Bit: Bool
        var use444: Bool
        var showsCursor: Bool
        var capturesAudio: Bool
        var targetWindowID: CGWindowID?
    }

    private struct SnapshotContext: @unchecked Sendable {
        let streamID: ObjectIdentifier
        let filter: SCContentFilter
        let width: Int
        let height: Int
        let pixelFormat: OSType
        let showsCursor: Bool
        let use10Bit: Bool
        let use444: Bool
    }

    private final class SendablePixelBuffer: @unchecked Sendable {
        let buffer: CVPixelBuffer
        init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
    }

    private let cacheLock = NSLock()
    private var stream: SCStream?
    private var activeStreamID: ObjectIdentifier?
    private var appliedConfig: AppliedStreamConfig?
    private var snapshotContext: SnapshotContext?
    private var cachedContent: SCShareableContent?
    private var cachedDisplays: [SCDisplay] = []
    private var cachedBackingScales: [CGDirectDisplayID: Double] = [:]
    private var activeWindowSize: (width: Int, height: Int)?
    private var activeWindowID: CGWindowID?
    private let sampleQueue = DispatchQueue(label: "com.taildesk.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.taildesk.capture.audio", qos: .userInteractive)
    private(set) var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private(set) var showsCursor: Bool = true
    private(set) var capturesAudio: Bool = false
    // Accessed only on sampleQueue. Keep one latest sample, never a FIFO.
    private var periodNs: UInt64 = 0
    private var nativeRefreshPassthrough = false
    private var cadence = FrameCadence()
    private var nextFrameNs: UInt64 = 0
    private var lastSubmittedPts: CMTime = .invalid
    private var pending: (buffer: CVPixelBuffer, pts: CMTime, dirty: Double, displayNs: UInt64, arrivalNs: UInt64)?
    private var lastEmittedFrame: (buffer: CVPixelBuffer, pts: CMTime, dirty: Double)?
    private var latestDeliveredFrame: (buffer: CVPixelBuffer, pts: CMTime)?
    private var sampleStreamID: ObjectIdentifier?
    private var trailingTimer: DispatchSourceTimer?
    private var crispSettleTimer: DispatchSourceTimer?
    private var resubmitTimer: DispatchSourceTimer?
    private var oneShotInFlight = false
    private let diagnostics = ProcessInfo.processInfo.environment["TAILDESK_STAGE_TIMING"] == "1"
    private var nextLog: UInt64 = 0
    private var ticks = 0
    private var submitted = 0
    private var staticFrameStreak = 0
    private var backgroundIdleThrottle = false
    private var screenObserver: NSObjectProtocol?

    func setBackgroundIdle(_ idle: Bool) {
        sampleQueue.async { [self] in
            backgroundIdleThrottle = idle
            if !idle {
                nextFrameNs = 0
                cadence = FrameCadence()
            }
        }
    }

    override init() {
        super.init()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.invalidateContentCache()
        }
    }

    deinit {
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func invalidateContentCache() {
        cacheLock.withLock { cachedContent = nil }
    }

    @MainActor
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
        // Thread-safe CoreGraphics query (avoids reading AppKit NSScreen.screens off MainActor).
        if let mode = CGDisplayCopyDisplayMode(displayID), mode.width > 0 {
            let scale = Double(mode.pixelWidth) / Double(mode.width)
            if scale >= 1.0 && scale <= 4.0 { return scale }
        }
        return 1.0
    }

    private static func displayRefreshHz(for displayID: CGDirectDisplayID) -> Int {
        if let mode = CGDisplayCopyDisplayMode(displayID), mode.refreshRate > 1.0 {
            return Int(mode.refreshRate.rounded())
        }
        return 60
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

    static func expectedDimensions(displayID: CGDirectDisplayID, config: QualityConfig) -> (width: Int32, height: Int32, fps: UInt32)? {
        guard let mode = CGDisplayCopyDisplayMode(displayID), mode.width > 0, mode.height > 0 else { return nil }
        let rawScale = Double(mode.pixelWidth) / Double(mode.width)
        let backingScale = (rawScale >= 1.0 && rawScale <= 4.0) ? rawScale : 1.0
        let userScale = max(0.5, min(1.0, config.scale))
        let pixelFactor = config.hidpi ? max(1.0, backingScale) : 1.0
        let outW = max(640, Int((Double(mode.width) * pixelFactor * userScale).rounded()) & ~1)
        let outH = max(360, Int((Double(mode.height) * pixelFactor * userScale).rounded()) & ~1)
        let displayMaxHz = mode.refreshRate > 1.0 ? Int(mode.refreshRate.rounded()) : 60
        let effectiveFps = max(15, min(120, Int(config.targetFps), displayMaxHz))
        return (Int32(outW), Int32(outH), UInt32(effectiveFps))
    }

    static func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestScreenCapturePermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    static func isDisplayAsleep(_ displayID: CGDirectDisplayID) -> Bool {
        CGDisplayIsAsleep(displayID) != 0
    }

    static func areAllOnlineDisplaysAsleep() -> Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success, count > 0 else { return false }
        return ids.prefix(Int(count)).allSatisfy { CGDisplayIsAsleep($0) != 0 }
    }

    /// Detects ScreenCaptureKit TCC / Screen Recording denial (`SCStreamError.userDeclined`, -3801)
    /// even when `CGPreflightScreenCaptureAccess()` returns a stale `true` after an app upgrade.
    /// Non-permission `SCStreamErrorDomain` codes (e.g. `-3821 systemStoppedStream`, `-3814 noDisplayList`,
    /// `-3802 failedToStart`) are strictly excluded so localized Chinese descriptions containing "捕捉"
    /// never trigger a false permission error.
    static func isScreenCapturePermissionError(_ error: any Error) -> Bool {
        let ns = error as NSError
        if ns.domain == SCStreamErrorDomain {
            return ns.code == SCStreamError.userDeclined.rawValue
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            if underlying.domain == SCStreamErrorDomain {
                return underlying.code == SCStreamError.userDeclined.rawValue
            }
            if isScreenCapturePermissionError(underlying) {
                return true
            }
        }
        return isScreenCapturePermissionMessage(error.localizedDescription)
    }

    static func isScreenCapturePermissionMessage(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("tcc")
            || lower.contains("user declined")
            || lower.contains("declined")
            || lower.contains("not permitted")
            || lower.contains("permission denied")
            || text.contains("拒绝")
            || text.contains("没有权限")
            || text.contains("无权限")
    }

    static func isSystemStoppedError(_ error: any Error) -> Bool {
        let ns = error as NSError
        return ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.systemStoppedStream.rawValue
    }

    static func isTransientDisplayWakeError(_ error: any Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == SCStreamErrorDomain else { return false }
        switch ns.code {
        case SCStreamError.systemStoppedStream.rawValue,
             SCStreamError.noDisplayList.rawValue,
             SCStreamError.noCaptureSource.rawValue,
             SCStreamError.failedApplicationConnectionInterrupted.rawValue,
             SCStreamError.failedToStart.rawValue:
            return true
        default:
            return false
        }
    }

    private func buildStreamConfig(display: SCDisplay, config: QualityConfig, use10Bit: Bool, use444: Bool = false, showsCursor: Bool, capturesAudio: Bool) -> (SCStreamConfiguration, UInt32, Bool) {
        let streamCfg = SCStreamConfiguration()
        let backingScale = cachedBackingScales[display.displayID] ?? Self.backingScale(for: display.displayID)
        let (outW, outH) = Self.outputSize(for: display, backingScale: backingScale, config: config)
        streamCfg.width = outW
        streamCfg.height = outH
        let displayMaxHz = Self.displayRefreshHz(for: display.displayID)
        let limit = displayMaxHz > 0 ? displayMaxHz : 60
        let effectiveFps = max(15, min(120, Int(config.targetFps), limit))
        let isNativeRefresh = (effectiveFps == limit)
        // At native refresh, give ~15% slack (e.g. 14.5ms for 60Hz) so slightly early
        // compositor ticks are never dropped while mid-frame damage floods are suppressed
        // in ScreenCaptureKit instead of phase-shifting a software timer on sampleQueue.
        let intervalScale = isNativeRefresh
            ? CMTimeScale(max(15, Int((Double(effectiveFps) * 1.15).rounded())))
            : CMTimeScale(effectiveFps)
        streamCfg.minimumFrameInterval = CMTime(value: 1, timescale: intervalScale)
        // Headroom for capture, pending slot, VideoToolbox, and optional 180ms settle reference.
        streamCfg.queueDepth = 4
        if diagnostics {
            FileHandle.standardError.write(Data("[capture] requested=\(config.targetFps) display=\(displayMaxHz) effective=\(effectiveFps) native=\(isNativeRefresh) depth=\(streamCfg.queueDepth)\n".utf8))
        }
        streamCfg.showsCursor = showsCursor
        // Lock capture colorspace to sRGB; per SCStream.h, colorMatrix only applies to 420v/420f (8-bit).
        streamCfg.colorSpaceName = CGColorSpace.sRGB
        if !use10Bit && !use444 {
            streamCfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        }
        // Zero-copy IOSurface: BGRA when HEVC 4:4:4 active (VideoToolbox encodes BGRA directly with full chroma),
        // true 10-bit P010 (x420) when Main10 active, otherwise 8-bit NV12 (420v).
        streamCfg.pixelFormat = use444
            ? kCVPixelFormatType_32BGRA
            : (use10Bit
               ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
               : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        streamCfg.capturesAudio = capturesAudio
        streamCfg.sampleRate = Int(AudioPCMCodec.sampleRate)
        streamCfg.channelCount = Int(AudioPCMCodec.channels)
        streamCfg.excludesCurrentProcessAudio = true
        return (streamCfg, UInt32(effectiveFps), isNativeRefresh)
    }

    /// Pre-fetches `SCShareableContent` off the connect critical path and returns the
    /// expected capture dimensions/fps so the hardware HEVC encoder can also pre-warm.
    func prewarm(displayID: CGDirectDisplayID, config: QualityConfig, targetWindowID: CGWindowID? = nil) async -> (width: Int32, height: Int32, fps: UInt32)? {
        guard Self.hasScreenCapturePermission() else { return nil }
        let t0 = tailDeskUptimeNs()
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return nil
        }
        cacheLock.withLock { cachedContent = content }
        cachedDisplays = content.displays
        var scales: [CGDirectDisplayID: Double] = [:]
        for d in content.displays {
            scales[d.displayID] = Self.backingScale(for: d.displayID)
        }
        cachedBackingScales = scales
        guard let target = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            return nil
        }
        let (streamCfg, fps, _) = buildStreamConfig(display: target, config: config, use10Bit: config.prefer10bit, use444: config.prefer444, showsCursor: showsCursor, capturesAudio: false)
        var outW = streamCfg.width
        var outH = streamCfg.height
        if let wid = targetWindowID, let scWin = content.windows.first(where: { $0.windowID == wid }) {
            let backingScale = cachedBackingScales[target.displayID] ?? 2.0
            let factor = config.hidpi ? max(1.0, backingScale) : 1.0
            outW = max(640, Int((scWin.frame.width * factor * max(0.5, min(1.0, config.scale))).rounded()) & ~1)
            outH = max(360, Int((scWin.frame.height * factor * max(0.5, min(1.0, config.scale))).rounded()) & ~1)
        }
        if diagnostics {
            let ms = Double(tailDeskUptimeNs() - t0) / 1e6
            FileHandle.standardError.write(Data(String(format: "[startup] prewarm_sck=%.1fms (%dx%d @ %ufps)\n", ms, outW, outH, fps).utf8))
        }
        // One-shot tiny screenshot bootstraps macOS ScreenCaptureKit XPC so subsequent
        // SCStream.startCapture() drops from ~95ms to ~30ms without keeping any capture active.
        if #available(macOS 15.2, *) {
            let warmFilter: SCContentFilter
            if let wid = targetWindowID, let scWin = content.windows.first(where: { $0.windowID == wid }) {
                warmFilter = SCContentFilter(desktopIndependentWindow: scWin)
            } else {
                warmFilter = SCContentFilter(display: target, excludingWindows: [])
            }
            let warmCfg = SCStreamConfiguration()
            warmCfg.width = 128
            warmCfg.height = 128
            warmCfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            warmCfg.showsCursor = false
            _ = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: warmFilter, configuration: warmCfg)
        }
        return (Int32(outW), Int32(outH), fps)
    }

    func start(displayID: CGDirectDisplayID, config: QualityConfig, use10Bit: Bool = false, use444: Bool = false, showsCursor: Bool = true, capturesAudio: Bool = false, targetWindowID: CGWindowID? = nil) async throws -> (width: Int32, height: Int32, fps: UInt32) {
        let tStart = tailDeskUptimeNs()
        await stop()

        var content: SCShareableContent
        var usedCache = false
        let existingCache = cacheLock.withLock { cachedContent }
        let cacheMatchesDisplay = existingCache.map { cached in
            if displayID != 0 {
                return cached.displays.contains(where: { $0.displayID == displayID })
            }
            return !cached.displays.isEmpty
        } ?? false
        if let cached = existingCache,
           cacheMatchesDisplay,
           (targetWindowID == nil || cached.windows.contains(where: { $0.windowID == targetWindowID })) {
            content = cached
            usedCache = true
        } else {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            cacheLock.withLock { cachedContent = content }
        }
        let tContent = tailDeskUptimeNs()
        cachedDisplays = content.displays
        var scales: [CGDirectDisplayID: Double] = [:]
        for d in content.displays {
            scales[d.displayID] = Self.backingScale(for: d.displayID)
        }
        cachedBackingScales = scales

        func makeStream(from content: SCShareableContent) throws -> (SCStream, Int32, Int32, UInt32, Bool, SCContentFilter, SCStreamConfiguration, AppliedStreamConfig) {
            guard let target = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                throw NSError(domain: "TailDesk", code: -1, userInfo: [NSLocalizedDescriptionKey: L10n.t("No available display found", "未找到可用显示器")])
            }
            activeDisplayID = target.displayID
            self.showsCursor = showsCursor
            self.capturesAudio = capturesAudio

            let filter: SCContentFilter
            let (streamCfg, fps, isNative) = buildStreamConfig(display: target, config: config, use10Bit: use10Bit, use444: use444, showsCursor: showsCursor, capturesAudio: capturesAudio)
            if let wid = targetWindowID, let scWin = content.windows.first(where: { $0.windowID == wid }) {
                // Single-window capture for deterministic local benchmark (eliminates hall-of-mirrors!)
                filter = SCContentFilter(desktopIndependentWindow: scWin)
                let backingScale = cachedBackingScales[target.displayID] ?? 2.0
                let factor = config.hidpi ? max(1.0, backingScale) : 1.0
                let w = max(640, Int((scWin.frame.width * factor * max(0.5, min(1.0, config.scale))).rounded()) & ~1)
                let h = max(360, Int((scWin.frame.height * factor * max(0.5, min(1.0, config.scale))).rounded()) & ~1)
                activeWindowSize = (w, h)
                activeWindowID = wid
                streamCfg.width = w
                streamCfg.height = h
            } else {
                activeWindowSize = nil
                activeWindowID = nil
                filter = SCContentFilter(display: target, excludingWindows: [])
            }

            let sc = SCStream(filter: filter, configuration: streamCfg, delegate: self)
            try sc.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            if capturesAudio {
                do {
                    try sc.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
                } catch {
                    self.capturesAudio = false
                    streamCfg.capturesAudio = false
                }
            }
            let key = AppliedStreamConfig(
                displayID: target.displayID,
                width: streamCfg.width,
                height: streamCfg.height,
                fps: fps,
                use10Bit: use10Bit,
                use444: use444,
                showsCursor: showsCursor,
                capturesAudio: self.capturesAudio,
                targetWindowID: activeWindowID
            )
            return (sc, Int32(streamCfg.width), Int32(streamCfg.height), fps, isNative, filter, streamCfg, key)
        }

        do {
            let (sc, w, h, fps, isNative, filter, streamCfg, key) = try makeStream(from: content)
            setCadence(fps, nativeRefresh: isNative, for: sc, clearLatestFrame: true)
            cacheLock.withLock {
                activeStreamID = ObjectIdentifier(sc)
                snapshotContext = SnapshotContext(
                    streamID: ObjectIdentifier(sc),
                    filter: filter,
                    width: streamCfg.width,
                    height: streamCfg.height,
                    pixelFormat: streamCfg.pixelFormat,
                    showsCursor: streamCfg.showsCursor,
                    use10Bit: use10Bit,
                    use444: use444
                )
            }
            try await sc.startCapture()
            self.stream = sc
            self.appliedConfig = key
            if diagnostics {
                let tDone = tailDeskUptimeNs()
                FileHandle.standardError.write(Data(String(
                    format: "[startup] sck_content=%.1fms (cached=%@) sck_start=%.1fms\n",
                    Double(tContent - tStart) / 1e6, usedCache ? "yes" : "no", Double(tDone - tContent) / 1e6
                ).utf8))
            }
            return (w, h, fps)
        } catch {
            cacheLock.withLock {
                activeStreamID = nil
                snapshotContext = nil
            }
            guard usedCache else { throw error }
            // Stale cached SCShareableContent: refresh once and retry cleanly.
            let fresh = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            cacheLock.withLock { cachedContent = fresh }
            cachedDisplays = fresh.displays
            let (sc, w, h, fps, isNative, filter, streamCfg, key) = try makeStream(from: fresh)
            setCadence(fps, nativeRefresh: isNative, for: sc, clearLatestFrame: true)
            cacheLock.withLock {
                activeStreamID = ObjectIdentifier(sc)
                snapshotContext = SnapshotContext(
                    streamID: ObjectIdentifier(sc),
                    filter: filter,
                    width: streamCfg.width,
                    height: streamCfg.height,
                    pixelFormat: streamCfg.pixelFormat,
                    showsCursor: streamCfg.showsCursor,
                    use10Bit: use10Bit,
                    use444: use444
                )
            }
            do {
                try await sc.startCapture()
            } catch {
                cacheLock.withLock {
                    activeStreamID = nil
                    snapshotContext = nil
                }
                throw error
            }
            self.stream = sc
            self.appliedConfig = key
            return (w, h, fps)
        }
    }

    @discardableResult
    func updateConfig(config: QualityConfig, use10Bit: Bool = false, use444: Bool = false, showsCursor: Bool? = nil, capturesAudio: Bool? = nil) async -> (width: Int32, height: Int32, fps: UInt32)? {
        if let showsCursor {
            self.showsCursor = showsCursor
        }
        if let capturesAudio {
            self.capturesAudio = capturesAudio
        }
        guard let sc = stream,
              let target = cachedDisplays.first(where: { $0.displayID == activeDisplayID }) else { return nil }
        let (streamCfg, fps, isNative) = buildStreamConfig(display: target, config: config, use10Bit: use10Bit, use444: use444, showsCursor: self.showsCursor, capturesAudio: self.capturesAudio)
        if let winSize = activeWindowSize {
            streamCfg.width = winSize.width
            streamCfg.height = winSize.height
        }
        let nextKey = AppliedStreamConfig(
            displayID: target.displayID,
            width: streamCfg.width,
            height: streamCfg.height,
            fps: fps,
            use10Bit: use10Bit,
            use444: use444,
            showsCursor: self.showsCursor,
            capturesAudio: self.capturesAudio,
            targetWindowID: activeWindowID
        )
        if appliedConfig == nextKey {
            return (Int32(streamCfg.width), Int32(streamCfg.height), fps)
        }
        let formatOrSizeChanged = appliedConfig.map {
            $0.width != nextKey.width || $0.height != nextKey.height ||
            $0.use10Bit != nextKey.use10Bit || $0.use444 != nextKey.use444
        } ?? true
        do {
            try await sc.updateConfiguration(streamCfg)
            guard stream === sc else { return nil }
            appliedConfig = nextKey
            cacheLock.withLock {
                if let prev = snapshotContext, prev.streamID == ObjectIdentifier(sc) {
                    snapshotContext = SnapshotContext(
                        streamID: prev.streamID,
                        filter: prev.filter,
                        width: streamCfg.width,
                        height: streamCfg.height,
                        pixelFormat: streamCfg.pixelFormat,
                        showsCursor: streamCfg.showsCursor,
                        use10Bit: use10Bit,
                        use444: use444
                    )
                }
            }
            setCadence(fps, nativeRefresh: isNative, for: sc, clearLatestFrame: formatOrSizeChanged)
            return (Int32(streamCfg.width), Int32(streamCfg.height), fps)
        } catch {
            return nil
        }
    }

    /// Switches an already-running display stream to another cached display in-place via
    /// `updateContentFilter` + `updateConfiguration`, avoiding full XPC teardown/restart
    /// (~35ms vs ~200ms) during multi-monitor tab switching. Returns nil to fall back to `start()`.
    func switchDisplayInPlace(
        displayID: CGDirectDisplayID,
        config: QualityConfig,
        use10Bit: Bool = false,
        use444: Bool = false,
        showsCursor: Bool,
        capturesAudio: Bool
    ) async -> (width: Int32, height: Int32, fps: UInt32)? {
        guard let sc = stream, activeWindowID == nil else { return nil }
        guard let target = cachedDisplays.first(where: { $0.displayID == displayID }) else { return nil }
        let filter = SCContentFilter(display: target, excludingWindows: [])
        let (streamCfg, fps, isNative) = buildStreamConfig(
            display: target,
            config: config,
            use10Bit: use10Bit,
            use444: use444,
            showsCursor: showsCursor,
            capturesAudio: capturesAudio
        )
        let nextKey = AppliedStreamConfig(
            displayID: target.displayID,
            width: streamCfg.width,
            height: streamCfg.height,
            fps: fps,
            use10Bit: use10Bit,
            use444: use444,
            showsCursor: showsCursor,
            capturesAudio: self.capturesAudio,
            targetWindowID: nil
        )
        do {
            try await sc.updateContentFilter(filter)
            try await sc.updateConfiguration(streamCfg)
            guard stream === sc else { return nil }
            activeDisplayID = target.displayID
            self.showsCursor = showsCursor
            appliedConfig = nextKey
            cacheLock.withLock {
                snapshotContext = SnapshotContext(
                    streamID: ObjectIdentifier(sc),
                    filter: filter,
                    width: streamCfg.width,
                    height: streamCfg.height,
                    pixelFormat: streamCfg.pixelFormat,
                    showsCursor: streamCfg.showsCursor,
                    use10Bit: use10Bit,
                    use444: use444
                )
            }
            setCadence(fps, nativeRefresh: isNative, for: sc, clearLatestFrame: true)
            return (Int32(streamCfg.width), Int32(streamCfg.height), fps)
        } catch {
            return nil
        }
    }

    func setShowsCursor(_ show: Bool, config: QualityConfig, use10Bit: Bool, use444: Bool = false) async {
        guard showsCursor != show else { return }
        _ = await updateConfig(config: config, use10Bit: use10Bit, use444: use444, showsCursor: show)
    }

    func stop() async {
        guard let sc = stream else { return }
        stream = nil
        appliedConfig = nil
        cacheLock.withLock {
            activeStreamID = nil
            snapshotContext = nil
        }
        setCadence(0, nativeRefresh: false, for: nil, clearLatestFrame: true)
        try? await sc.stopCapture()
    }

    private func setCadence(_ fps: UInt32, nativeRefresh: Bool, for source: SCStream?, clearLatestFrame: Bool = true) {
        let sourceID = source.map(ObjectIdentifier.init)
        sampleQueue.async { [self] in
            let sameStream = (sampleStreamID == sourceID && sourceID != nil)
            sampleStreamID = sourceID
            periodNs = fps == 0 ? 0 : 1_000_000_000 / UInt64(fps)
            nativeRefreshPassthrough = nativeRefresh
            nextFrameNs = 0
            lastSubmittedPts = .invalid
            cadence = FrameCadence()
            pending = nil
            lastEmittedFrame = nil
            if clearLatestFrame || !sameStream {
                latestDeliveredFrame = nil
                oneShotInFlight = false
            }
            trailingTimer?.cancel()
            trailingTimer = nil
            crispSettleTimer?.cancel()
            crispSettleTimer = nil
            resubmitTimer?.cancel()
            resubmitTimer = nil
            staticFrameStreak = 0
            nextLog = 0
        }
    }

    /// Re-submits the latest captured frame if ScreenCaptureKit stays idle (static desktop)
    /// when a keyframe/LTR refresh is requested after NAT latching, config change, or packet loss.
    /// Falls back to a one-shot `SCScreenshotManager` grab if `SCStream` has not yet emitted a
    /// matching frame on an idle display.
    func resubmitLatestFrameIfIdle() {
        sampleQueue.async { [weak self] in
            guard let self, let expectedStreamID = self.sampleStreamID, self.resubmitTimer == nil else { return }
            let delayMs = self.latestDeliveredFrame != nil ? 30 : 60
            let timer = DispatchSource.makeTimerSource(flags: [], queue: self.sampleQueue)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.resubmitTimer?.cancel()
                self.resubmitTimer = nil
                guard self.sampleStreamID == expectedStreamID else { return }
                if let latest = self.latestDeliveredFrame {
                    let nextPts = self.monotonicPts(CMTimeAdd(latest.pts, CMTime(value: 16, timescale: 1000)))
                    self.latestDeliveredFrame = (latest.buffer, nextPts)
                    self.onPixelBuffer?(latest.buffer, nextPts, 0.0, 0, tailDeskUptimeNs())
                    return
                }
                self.triggerOneShotFallbackLocked(expectedStreamID: expectedStreamID)
            }
            timer.schedule(deadline: .now() + .milliseconds(delayMs))
            self.resubmitTimer = timer
            timer.activate()
        }
    }

    private func triggerOneShotFallbackLocked(expectedStreamID: ObjectIdentifier) {
        guard !oneShotInFlight else { return }
        guard let ctx = cacheLock.withLock({ snapshotContext }), ctx.streamID == expectedStreamID else { return }
        guard #available(macOS 15.2, *) else { return }
        oneShotInFlight = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let shotCfg = SCStreamConfiguration()
            shotCfg.width = ctx.width
            shotCfg.height = ctx.height
            shotCfg.pixelFormat = ctx.pixelFormat
            shotCfg.showsCursor = ctx.showsCursor
            shotCfg.capturesAudio = false
            shotCfg.colorSpaceName = CGColorSpace.sRGB
            if !ctx.use10Bit && !ctx.use444 {
                shotCfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            }
            let sample = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: ctx.filter, configuration: shotCfg)
            let wrapped = sample.flatMap { CMSampleBufferGetImageBuffer($0) }.map(SendablePixelBuffer.init)
            guard let self else { return }
            self.sampleQueue.async { [weak self] in
                guard let self else { return }
                self.oneShotInFlight = false
                guard self.sampleStreamID == expectedStreamID, self.latestDeliveredFrame == nil, let pb = wrapped?.buffer else { return }
                let rawPts = CMTime(value: Int64(tailDeskUptimeNs() / 1_000_000), timescale: 1000)
                let nextPts = self.monotonicPts(rawPts)
                self.latestDeliveredFrame = (pb, nextPts)
                self.onPixelBuffer?(pb, nextPts, 0.0, 0, tailDeskUptimeNs())
            }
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
        // Motion resumed: cancel any armed post-scroll crisp refinement pass and
        // immediately release its retained IOSurface back to ScreenCaptureKit.
        if crispSettleTimer != nil || lastEmittedFrame != nil {
            crispSettleTimer?.cancel()
            crispSettleTimer = nil
            lastEmittedFrame = nil
        }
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
        if backgroundIdleThrottle {
            // Viewer window minimized/occluded: drop capture rate to ~2 FPS to save 95% CPU/GPU/bandwidth.
            nextFrameNs = now + 500_000_000
        } else if staticFrameStreak > 4 {
            nextFrameNs = now + 125_000_000
        } else if nativeRefreshPassthrough {
            // Native refresh: never hold real VSync ticks behind a full-period timer;
            // only guard against sub-frame bursts (< 65% of a refresh period).
            nextFrameNs = now + (periodNs * 65 / 100)
        } else {
            nextFrameNs = cadence.afterEmission(at: now, period: periodNs)
        }
        if diagnostics { submitted += 1 }
        resubmitTimer?.cancel()
        resubmitTimer = nil
        let safePts = monotonicPts(frame.pts)
        latestDeliveredFrame = (frame.buffer, safePts)
        onPixelBuffer?(frame.buffer, safePts, frame.dirty, frame.displayNs, frame.arrivalNs)

        // Post-scroll crisp refinement: when motion stops, macOS stops delivering .complete
        // frames. Arm a fast 90ms settle pass that re-submits the latest frame with dirtyRatio = 0.0
        // so HEVC upgrades immediately from motion Quality=0.88 to static Quality=0.94.
        crispSettleTimer?.cancel()
        crispSettleTimer = nil
        if frame.dirty > 0.05 {
            lastEmittedFrame = (frame.buffer, safePts, frame.dirty)
            let timer = DispatchSource.makeTimerSource(flags: [], queue: sampleQueue)
            timer.setEventHandler { [weak self] in
                guard let self, let settled = self.lastEmittedFrame else { return }
                self.lastEmittedFrame = nil
                self.crispSettleTimer?.cancel()
                self.crispSettleTimer = nil
                let crispPts = self.monotonicPts(CMTimeAdd(settled.pts, CMTime(value: 90, timescale: 1000)))
                self.onPixelBuffer?(settled.buffer, crispPts, 0.0, 0, tailDeskUptimeNs())
            }
            timer.schedule(deadline: .now() + .milliseconds(90))
            crispSettleTimer = timer
            timer.activate()
        } else {
            lastEmittedFrame = nil
        }
    }

    private func monotonicPts(_ candidate: CMTime) -> CMTime {
        if lastSubmittedPts.isValid && CMTimeCompare(candidate, lastSubmittedPts) <= 0 {
            let bumped = CMTimeAdd(lastSubmittedPts, CMTime(value: 1, timescale: 1000))
            lastSubmittedPts = bumped
            return bumped
        }
        lastSubmittedPts = candidate
        return candidate
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let isCurrent = cacheLock.withLock {
            guard activeStreamID == ObjectIdentifier(stream) else { return false }
            activeStreamID = nil
            return true
        }
        guard isCurrent else { return }
        onError?(error)
    }
}
