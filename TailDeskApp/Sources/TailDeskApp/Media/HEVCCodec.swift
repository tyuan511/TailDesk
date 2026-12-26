import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

enum HEVCProbe {
    struct Capabilities: Sendable {
        var supportsHEVC: Bool
        var supports10Bit: Bool
        var supports444: Bool
        var supports44410: Bool
    }

    static func probe() -> Capabilities {
        let hw = testSession(profile: kVTProfileLevel_HEVC_Main_AutoLevel, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let main10 = testSession(profile: kVTProfileLevel_HEVC_Main10_AutoLevel, pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        let main444 = testSession(profile: "HEVC_Main444_AutoLevel" as CFString, pixelFormat: kCVPixelFormatType_32BGRA)
        let main44410 = testSession(profile: "HEVC_Main44410_AutoLevel" as CFString, pixelFormat: kCVPixelFormatType_32BGRA)
        return Capabilities(supportsHEVC: hw, supports10Bit: main10, supports444: main444, supports44410: main44410)
    }

    private static func testSession(profile: CFString, pixelFormat: OSType) -> Bool {
        var session: VTCompressionSession?
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat
        ]
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: 1280,
            height: 720,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: attrs as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let s = session else { return false }
        let setRes = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
        let prepRes = VTCompressionSessionPrepareToEncodeFrames(s)
        VTCompressionSessionInvalidate(s)
        return setRes == noErr && prepRes == noErr
    }
}

final class HEVCEncoder: @unchecked Sendable {
    /// `(annexBData, isKeyframe, isDroppable, ltrToken, ptsUs, encodeMs, stageTiming)`
    var onEncodedFrame: ((Data, Bool, Bool, UInt32, UInt64, Double, FrameStageTimestamps) -> Void)?
    var onCodecInfo: ((CodecStatus) -> Void)?

    private var session: VTCompressionSession?
    private var width: Int32 = 0
    private var height: Int32 = 0
    private var currentBitrateMbps: Double = 32.0
    private var currentFps: Int32 = 60
    private var forceNextKeyframe = true
    private var forceNextLTRRefresh = false
    private var lastAckedLTRToken: UInt32 = 0
    private var ltrEnabled: Bool = (ProcessInfo.processInfo.environment["TAILDESK_LTR"] == "1")
    private var ltrActive: Bool = false
    private var use10Bit = false
    private var use444 = false
    private var staticSharp = true
    private var congestionTightCap = false
    private var wifiPacing = true
    private var keyframePacing = KeyframePacing()
    private var dynamicStaticMode = false
    private var lastQualitySwitchNs: UInt64 = 0
    private var warmedUp = false
    private var sessionPrimed = false
    private var primingInFlight = false
    private var primingStartedNs: UInt64 = 0
    private var warmupPtsUs: UInt64?
    private let warmupSem = DispatchSemaphore(value: 0)
    // Only submission/configuration take sessionLock. VideoToolbox can wait for
    // its output callback during ANY session call, including SetProperty.
    // Never acquire sessionLock from that callback or from TailLink's I/O loop.
    private let sessionLock = NSLock()
    private let controlLock = NSLock()
    private let outputLock = NSLock()
    private var pendingRate: (mbps: Double, congested: Bool)?
    private let capabilities: HEVCProbe.Capabilities

    private var lastEncodeStartNs: [UInt64: (startNs: UInt64, displayNs: UInt64, arrivalNs: UInt64, dirtyRatio: Double)] = [:]
    // Reusable Annex-B output buffer eliminates per-frame allocations at 60fps.
    private var annexBBuffer = Data(capacity: 256 * 1024)

    init() {
        self.capabilities = HEVCProbe.probe()
    }

    deinit {
        invalidate()
    }

    var probedCapabilities: HEVCProbe.Capabilities { capabilities }

    @discardableResult
    func configure(width: Int32, height: Int32, config: QualityConfig, captureFPS: UInt32) -> Bool {
        let target444 = config.prefer444 && capabilities.supports444
        let target10 = config.prefer10bit && (target444 ? capabilities.supports44410 : capabilities.supports10Bit)
        let newW = max(64, width & ~1)
        let newH = max(64, height & ~1)

        sessionLock.lock()
        self.staticSharp = config.staticSharp
        if wifiPacing != config.wifiPacing { keyframePacing = KeyframePacing() }
        self.wifiPacing = config.wifiPacing
        self.currentFps = Int32(max(15, min(120, captureFPS)))

        if session == nil || self.width != newW || self.height != newH || self.use10Bit != target10 || self.use444 != target444 {
            let oldSession = session
            session = nil
            self.width = newW
            self.height = newH
            self.use10Bit = target10
            self.use444 = target444
            self.warmedUp = false
            keyframePacing = KeyframePacing()
            outputLock.withLock {
                lastEncodeStartNs.removeAll(keepingCapacity: true)
                warmupPtsUs = nil
                sessionPrimed = false
                primingInFlight = false
                primingStartedNs = 0
            }
            createSessionLocked()
            sessionLock.unlock()
            if let old = oldSession { VTCompressionSessionInvalidate(old) }
            return true
        } else {
            applyDynamicPropertiesLocked()
            sessionLock.unlock()
            return false
        }
    }

    /// Pre-creates the hardware HEVC session and runs one silent dummy frame so
    /// Apple Silicon's video encoder pipeline is hot before a client connects.
    func prewarm(width: Int32, height: Int32, config: QualityConfig, captureFPS: UInt32) {
        configure(width: width, height: height, config: config, captureFPS: captureFPS)
        sessionLock.lock()
        let alreadyActive = outputLock.withLock { sessionPrimed || primingInFlight }
        guard let s = session, !warmedUp, !alreadyActive else {
            sessionLock.unlock()
            return
        }
        let w = Int(self.width)
        let h = Int(self.height)
        let pf: OSType = self.use444
            ? kCVPixelFormatType_32BGRA
            : (self.use10Bit
               ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
               : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        guard CVPixelBufferCreate(nil, w, h, pf, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let dummy = pb else {
            sessionLock.unlock()
            return
        }
        CVBufferSetAttachment(dummy, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(dummy, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        if !self.use444 {
            let mat = self.use10Bit ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : kCVImageBufferYCbCrMatrix_ITU_R_709_2
            CVBufferSetAttachment(dummy, kCVImageBufferYCbCrMatrixKey, mat, .shouldPropagate)
        }

        let warmPts = CMTime(value: 1, timescale: 1_000_000)
        outputLock.withLock {
            warmupPtsUs = 1
            primingInFlight = true
            primingStartedNs = tailDeskUptimeNs()
        }
        let ref = Unmanaged.passUnretained(self).toOpaque()
        let rc = VTCompressionSessionEncodeFrame(
            s,
            imageBuffer: dummy,
            presentationTimeStamp: warmPts,
            duration: .invalid,
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
            sourceFrameRefcon: ref,
            infoFlagsOut: nil
        )
        sessionLock.unlock()
        if rc == noErr {
            _ = warmupSem.wait(timeout: .now() + 0.5)
            sessionLock.lock()
            warmedUp = true
            sessionLock.unlock()
            requestKeyframe()
        } else {
            outputLock.withLock {
                warmupPtsUs = nil
                if !sessionPrimed { primingInFlight = false }
            }
        }
    }

    func updateBitrate(mbps: Double, congested: Bool = false) {
        // Coalesce ABR changes. The capture thread applies the latest value
        // before submitting the next frame, never on the heartbeat thread.
        controlLock.withLock {
            pendingRate = (max(1.0, min(160.0, mbps)), congested)
        }
    }

    func requestKeyframe() {
        controlLock.withLock { forceNextKeyframe = true }
    }

    func acknowledgeLTR(token: UInt32) {
        guard token != 0 else { return }
        controlLock.withLock { lastAckedLTRToken = token }
    }

    /// Requests a small LTR refresh frame referencing the receiver's last acknowledged LTR frame;
    /// automatically falls back to a full IDR keyframe if LTR is inactive or no token has been acknowledged yet.
    func requestLTRRefresh() {
        controlLock.withLock { forceNextLTRRefresh = true }
    }

    func encode(pixelBuffer: CVPixelBuffer, pts: CMTime, dirtyRatio: Double, displayTimeNs: UInt64, arrivalNs: UInt64) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard let s = session else { return }

        let nowNs = tailDeskUptimeNs()
        // Prevent macOS 26 VideoToolbox XPC re-entrancy deadlock: do not submit Frame #2 into
        // a newly created VTCompressionSession while Frame #1 is still completing VTEncoderXPCService
        // initial setup (`RemoteVideoEncoder_EncodeFrame` <-> `VTEncoderSessionSetPixelBufferAttributes`).
        let canSubmit: Bool = outputLock.withLock {
            if sessionPrimed { return true }
            if primingInFlight {
                if nowNs &- primingStartedNs < 2_000_000_000 {
                    return false
                }
            }
            primingInFlight = true
            primingStartedNs = nowNs
            return true
        }
        guard canSubmit else { return }

        let pf = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let is10BitBuf = (pf == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                          pf == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)

        controlLock.lock()
        let rate = pendingRate
        pendingRate = nil
        let isLTR = ltrActive
        let ackTok = lastAckedLTRToken
        let ltrRefresh = forceNextLTRRefresh
        let kf = forceNextKeyframe || (ltrRefresh && (!isLTR || ackTok == 0))
        forceNextKeyframe = false
        forceNextLTRRefresh = false
        controlLock.unlock()

        let ptsUs = UInt64(max(0, pts.seconds * 1_000_000.0))
        let previousBudget = keyframePacing.budget
        let sync = keyframePacing.submit(ptsUs: ptsUs, fps: Int(currentFps), requested: kf,
                                         paced: wifiPacing, settle: displayTimeNs == 0 && dirtyRatio == 0)
        let prevCongested = congestionTightCap
        if let rate {
            // Keep ABR's actual target even during a bounded refresh.
            currentBitrateMbps = rate.mbps
            congestionTightCap = rate.congested
        }
        if rate != nil || keyframePacing.budget != previousBudget {
            applyDynamicPropertiesLocked(rateOnly: true, qualityChanged: congestionTightCap != prevCongested)
        }
        // Dynamic static/motion QP switching: keep text crisp during healthy scrolling (0.88),
        // temporarily trade motion QP (0.76) under Wi-Fi/WAN congestion to prevent retransmit stalls,
        // and always upgrade to 0.94 when static or on the 90ms post-scroll settle pass.
        let wantStatic = dirtyRatio < 0.015
        let wantMotion = dirtyRatio > 0.15
        let settleCrisp = (dirtyRatio == 0.0 && !dynamicStaticMode)
        if (wantStatic && !dynamicStaticMode) || (wantMotion && dynamicStaticMode) {
            if settleCrisp || (nowNs &- lastQualitySwitchNs >= 300_000_000) {
                dynamicStaticMode = wantStatic
                lastQualitySwitchNs = nowNs
                let q = desiredQualityLocked()
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_Quality, value: q as CFNumber)
            }
        }
        outputLock.withLock {
            if lastEncodeStartNs.count >= 64 { lastEncodeStartNs.removeAll(keepingCapacity: true) }
            lastEncodeStartNs[ptsUs] = (nowNs, displayTimeNs > 0 ? displayTimeNs : nowNs, arrivalNs, dirtyRatio)
        }

        // Preserve existing SCK color attachments (present on 8-bit 420v). On 10-bit x420/xf20,
        // SCK ignores colorMatrix, omits all three attachments, and encodes with BT.601 coefficients;
        // missing attachments also trigger a VT sRGB->BT.709 darkening pass (Y=502 -> 463).
        if CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil) == nil {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        }
        if CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) == nil {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        }
        if CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) == nil {
            let mat = is10BitBuf ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : kCVImageBufferYCbCrMatrix_ITU_R_709_2
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, mat, .shouldPropagate)
        }

        var props: [CFString: Any] = [:]
        if sync {
            props[kVTEncodeFrameOptionKey_ForceKeyFrame] = true
        } else if isLTR {
            if ackTok != 0 {
                props[kVTEncodeFrameOptionKey_AcknowledgedLTRTokens] = [NSNumber(value: Int32(bitPattern: ackTok))]
            }
            if ltrRefresh {
                props[kVTEncodeFrameOptionKey_ForceLTRRefresh] = kCFBooleanTrue
            }
        }
        let frameProps: CFDictionary? = props.isEmpty ? nil : (props as CFDictionary)
        let ref = Unmanaged.passUnretained(self).toOpaque()
        let result = VTCompressionSessionEncodeFrame(
            s,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProps,
            sourceFrameRefcon: ref,
            infoFlagsOut: nil
        )
        if result != noErr {
            outputLock.withLock {
                _ = lastEncodeStartNs.removeValue(forKey: ptsUs)
                if !sessionPrimed { primingInFlight = false }
            }
            requestKeyframe()
        }
    }

    func invalidate() {
        sessionLock.lock()
        let old = session
        session = nil
        warmedUp = false
        sessionLock.unlock()
        if let old {
            VTCompressionSessionInvalidate(old)
        }
        outputLock.withLock {
            lastEncodeStartNs.removeAll(keepingCapacity: true)
            warmupPtsUs = nil
            sessionPrimed = false
            primingInFlight = false
            primingStartedNs = 0
        }
        controlLock.withLock {
            pendingRate = nil
            lastAckedLTRToken = 0
            forceNextLTRRefresh = false
            forceNextKeyframe = true
        }
    }

    private func handleEncodeFailure() {
        let shouldSignalWarmup = outputLock.withLock { () -> Bool in
            primingInFlight = false
            if warmupPtsUs != nil {
                warmupPtsUs = nil
                return true
            }
            return false
        }
        if shouldSignalWarmup {
            warmupSem.signal()
        }
        requestKeyframe()
    }

    private func createSessionLocked() {
        // Note: M4 hardware probe proved `EnableLTR` requires `EnableLowLatencyRateControl = true`,
        // which disables `BaseLayerFrameRate` (SVC-lite) and adds +12.4ms HiDPI encode latency.
        // Default keeps SVC-lite (~3.4ms encode, <=30ms g2g); opt-in `TAILDESK_LTR=1` activates hardware LTR.
        var spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: false,
        ]
        if ltrEnabled {
            spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
        }
        ltrActive = false
        controlLock.withLock {
            lastAckedLTRToken = 0
            forceNextLTRRefresh = false
        }
        var out: VTCompressionSession?
        let callback: VTCompressionOutputCallback = { _, sourceFrameRefCon, status, _, sampleBuffer in
            guard let ref = sourceFrameRefCon else { return }
            let encoder = Unmanaged<HEVCEncoder>.fromOpaque(ref).takeUnretainedValue()
            guard status == noErr, let sb = sampleBuffer else {
                encoder.handleEncodeFailure()
                return
            }
            encoder.handleEncodedSampleBuffer(sb)
        }

        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: callback,
            refcon: nil,
            compressionSessionOut: &out
        )
        guard status == noErr, let s = out else {
            return
        }
        session = s

        let profile: CFString = use444
            ? ((use10Bit ? "HEVC_Main44410_AutoLevel" : "HEVC_Main444_AutoLevel") as CFString)
            : (use10Bit ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
        if VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: profile) != noErr {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
            use10Bit = false
            use444 = false
        }

        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowTemporalCompression, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaximizePowerEfficiency, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        // Long GOP (10s) avoids periodic IDR Wi-Fi bursts; PLI triggers instant IDR on loss.
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: KeyframePacing.gopSeconds as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowOpenGOP, value: kCFBooleanFalse)
        // Tag bitstream matrix to match actual output (BGRA->4:4:4 and 8-bit 420v = BT.709; SCK 10-bit x420 = BT.601).
        let targetMatrix: CFString = (!use444 && use10Bit)
            ? kCVImageBufferYCbCrMatrix_ITU_R_601_4
            : kCVImageBufferYCbCrMatrix_ITU_R_709_2
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_YCbCrMatrix, value: targetMatrix)
        if ltrEnabled {
            let rcLTR = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_EnableLTR, value: kCFBooleanTrue)
            ltrActive = (rcLTR == noErr)
        } else {
            // Spatial AQ sharpens desktop text/UI edges without hurting encode speed (requires LLRC disabled).
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_SpatialAdaptiveQPLevel, value: kVTQPModulationLevel_Default as CFNumber)
            // Hardware 2-layer Temporal Scalability (SVC-lite): verified rc=0 on Apple Silicon M4!
            // Half of all P-frames become droppable enhancement frames (IsDependedOnByOthers == false)
            // so TailLink can shed 40% bitrate in 1ms on congestion with zero decoder corruption or IDR storm!
            let baseFps = Double(max(15, currentFps / 2))
            _ = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_BaseLayerFrameRate, value: baseFps as CFNumber)
        }
        applyDynamicPropertiesLocked()
        VTCompressionSessionPrepareToEncodeFrames(s)
        requestKeyframe()

        let info = CodecStatus(
            codec: "HEVC (H.265)",
            chroma: use444 ? "4:4:4" : "4:2:0",
            bitDepth: use10Bit ? 10 : 8,
            width: UInt32(width),
            height: UInt32(height),
            supports444: capabilities.supports444,
            supports10Bit: capabilities.supports10Bit,
            hardwareAccelerated: true
        )
        onCodecInfo?(info)
    }

    private func desiredQualityLocked() -> Double {
        guard staticSharp else { return 0.78 }
        if dynamicStaticMode { return 0.94 }
        return congestionTightCap ? 0.76 : 0.88
    }

    private func applyDynamicPropertiesLocked(rateOnly: Bool = false, qualityChanged: Bool = false) {
        guard let s = session else { return }
        let target = keyframePacing.targetMbps(currentBitrateMbps)
        let bps = Int(target * 1_000_000.0)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
        // Allow short 500ms scroll bursts on healthy links (wider on Gigabit LAN high-rate tiers)
        // to keep HiDPI text sharp, and tighten burst window + motion QP immediately under Wi-Fi/WAN congestion.
        let highRateLAN = !congestionTightCap && currentBitrateMbps >= 65.0
        let burstMult: Double = congestionTightCap
            ? 1.15
            : (highRateLAN ? (currentFps >= 90 ? 1.85 : 1.80) : (currentFps >= 90 ? 1.65 : 1.55))
        let windowSec = congestionTightCap ? 0.30 : 0.50
        let peakBytesPerWindow = Int((target * burstMult * 1_000_000.0 / 8.0) * windowSec)
        let limits: [CFNumber] = [peakBytesPerWindow as CFNumber, windowSec as CFNumber]
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
        if qualityChanged && !dynamicStaticMode {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_Quality, value: desiredQualityLocked() as CFNumber)
        }
        if rateOnly { return }
        let gopFrames = Int(currentFps) * KeyframePacing.gopSeconds
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: gopFrames as CFNumber)
        // Hint >= 120 FPS to Apple Silicon AVE so power management does not clock down
        // to half speed (~15ms vs ~7.3ms) after ~3s of 60Hz streaming. VideoToolbox still
        // rate-controls against real PTS timestamps and keeps BaseLayerFrameRate = actualFps / 2.
        let clockHintFps = max(Int32(120), currentFps)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: clockHintFps as CFNumber)
        let baseFps = Double(max(15, currentFps / 2))
        _ = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_BaseLayerFrameRate, value: baseFps as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_Quality, value: desiredQualityLocked() as CFNumber)
    }

    private func handleEncodedSampleBuffer(_ sb: CMSampleBuffer) {
        guard let dataBuf = CMSampleBufferGetDataBuffer(sb) else { return }
        var isKeyframe = true
        var isDroppable = false
        var ltrToken: UInt32 = 0
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = arr.first {
            if let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
                isKeyframe = !notSync
            }
            if !isKeyframe, let depended = first[kCMSampleAttachmentKey_IsDependedOnByOthers] as? Bool {
                isDroppable = !depended
            }
            if let tok = first[kVTSampleAttachmentKey_RequireLTRAcknowledgementToken] as? NSNumber {
                ltrToken = UInt32(bitPattern: tok.int32Value)
            }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let ptsUs = UInt64(max(0, pts.seconds * 1_000_000.0))
        let isWarmFrame: Bool = outputLock.withLock {
            sessionPrimed = true
            primingInFlight = false
            if let wp = warmupPtsUs, wp == ptsUs {
                warmupPtsUs = nil
                return true
            }
            return false
        }
        if isWarmFrame {
            warmupSem.signal()
            return
        }
        let encDoneNs = tailDeskUptimeNs()
        var encodeMs = 0.0
        var displayNs: UInt64 = encDoneNs
        var dirtyRatio = 1.0
        outputLock.lock()
        let meta = lastEncodeStartNs.removeValue(forKey: ptsUs)
        if let meta {
            encodeMs = Double(encDoneNs &- meta.startNs) / 1_000_000.0
            displayNs = meta.displayNs
            dirtyRatio = meta.dirtyRatio
        }
        annexBBuffer.removeAll(keepingCapacity: true)
        let startCode: [UInt8] = [0, 0, 0, 1]

        // Prepend VPS/SPS/PPS parameter sets on every keyframe so recovery is immediate.
        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sb) {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                let rc = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if rc == noErr, let p = ptr, size > 0 {
                    annexBBuffer.append(contentsOf: startCode)
                    annexBBuffer.append(p, count: size)
                }
            }
        }

        var lengthAtOffset = 0
        var totalLen = 0
        var rawPtr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(
            dataBuf,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLen,
            dataPointerOut: &rawPtr
        ) == noErr, totalLen > 0 else {
            outputLock.unlock()
            return
        }

        func appendNALUs(from base: UnsafePointer<UInt8>, count: Int) {
            var offset = 0
            while offset + 4 <= count {
                let naluLen =
                    (Int(base[offset]) << 24) |
                    (Int(base[offset + 1]) << 16) |
                    (Int(base[offset + 2]) << 8) |
                    Int(base[offset + 3])
                offset += 4
                guard naluLen > 0, offset + naluLen <= count else { break }
                annexBBuffer.append(contentsOf: startCode)
                annexBBuffer.append(base.advanced(by: offset), count: naluLen)
                offset += naluLen
            }
        }

        if lengthAtOffset >= totalLen, let base = rawPtr {
            let u8 = UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self)
            appendNALUs(from: u8, count: totalLen)
        } else {
            // Multi-block CMBlockBuffer (possible on large HiDPI keyframes): copy to contiguous storage first.
            var contig = Data(count: totalLen)
            let copyRC = contig.withUnsafeMutableBytes { dst -> OSStatus in
                guard let addr = dst.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
                return CMBlockBufferCopyDataBytes(dataBuf, atOffset: 0, dataLength: totalLen, destination: addr)
            }
            if copyRC == noErr {
                contig.withUnsafeBytes { raw in
                    if let base = raw.bindMemory(to: UInt8.self).baseAddress {
                        appendNALUs(from: base, count: totalLen)
                    }
                }
            }
        }

        let payload = annexBBuffer.isEmpty ? nil : Data(annexBBuffer)
        outputLock.unlock()

        if let payload {
            FrameTraceRecorder.shared.record(bytes: payload.count, isKeyframe: isKeyframe, isDroppable: isDroppable,
                                             dirtyRatio: dirtyRatio, displayNs: displayNs, arrivalNs: meta?.arrivalNs ?? 0,
                                             startNs: meta?.startNs ?? 0, doneNs: encDoneNs)
            if isKeyframe && ProcessInfo.processInfo.environment["TAILDESK_LOG"] == "1" {
                let line = "[ENC] KF bytes=\(payload.count)\n"
                try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
            }
            let st = FrameStageTimestamps(displayNs: displayNs, encodeDoneNs: encDoneNs)
            onEncodedFrame?(payload, isKeyframe, isDroppable, ltrToken, ptsUs, encodeMs, st)
        }
    }
}

final class HEVCDecoder: @unchecked Sendable {
    var onDecodedFrame: ((CVPixelBuffer, UInt64, Double, FrameStageTimestamps?) -> Void)?
    var onDecodeError: (() -> Void)?
    var onReferenceDecoded: ((UInt32) -> Void)?
    var onResolution: ((Int, Int) -> Void)?

    private var formatDesc: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private let lock = NSLock()
    private var decodeStartByPts: [UInt64: (startNs: UInt64, token: UInt32, timing: FrameStageTimestamps?)] = [:]
    private var hvccBuffer = Data(capacity: 256 * 1024)
    private var expect10Bit = false
    private var expect444 = false
    private var decodeLogOnce = false
    // A token asks for an acknowledgement; it does not identify a clean refresh.
    private var awaitingCleanRefresh = false
    private var recoveryWaitStartNs: UInt64 = 0

    /// Spins up `VTDecoderXPCService` once off the connect critical path so the first
    /// received IDR does not pay a ~25ms cold hardware decoder initialization penalty.
    static func prewarmDriver() {
        DispatchQueue.global(qos: .userInitiated).async {
            var pb: CVPixelBuffer?
            guard CVPixelBufferCreate(nil, 128, 128, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb) == kCVReturnSuccess,
                  let dummy = pb else { return }
            let sem = DispatchSemaphore(value: 0)
            final class WarmBox: @unchecked Sendable { var desc: CMVideoFormatDescription?; let sem: DispatchSemaphore; init(_ s: DispatchSemaphore) { self.sem = s } }
            let box = WarmBox(sem)
            var enc: VTCompressionSession?
            let cb: VTCompressionOutputCallback = { _, ref, status, _, sb in
                guard let ref else { return }
                let b = Unmanaged<WarmBox>.fromOpaque(ref).takeUnretainedValue()
                if status == noErr, let sb { b.desc = CMSampleBufferGetFormatDescription(sb) }
                b.sem.signal()
            }
            guard VTCompressionSessionCreate(
                allocator: nil, width: 128, height: 128, codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary,
                imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: cb, refcon: nil, compressionSessionOut: &enc
            ) == noErr, let encSess = enc else { return }
            let ref = Unmanaged.passUnretained(box).toOpaque()
            let rc = VTCompressionSessionEncodeFrame(encSess, imageBuffer: dummy, presentationTimeStamp: .zero, duration: .invalid, frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary, sourceFrameRefcon: ref, infoFlagsOut: nil)
            if rc == noErr { _ = sem.wait(timeout: .now() + 0.5) }
            VTCompressionSessionInvalidate(encSess)
            guard let desc = box.desc else { return }
            var dec: VTDecompressionSession?
            let dst: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            if VTDecompressionSessionCreate(
                allocator: nil, formatDescription: desc,
                decoderSpecification: [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary,
                imageBufferAttributes: dst as CFDictionary, outputCallback: nil, decompressionSessionOut: &dec
            ) == noErr, let decSess = dec {
                VTDecompressionSessionInvalidate(decSess)
            }
        }
    }

    func enterRecoveryWait() {
        lock.lock()
        if !awaitingCleanRefresh { recoveryWaitStartNs = tailDeskUptimeNs() }
        awaitingCleanRefresh = true
        lock.unlock()
    }

    func setExpected10Bit(_ is10Bit: Bool) {
        setExpectedFormat(is10Bit: is10Bit, is444: lock.withLock { expect444 })
    }

    func setExpectedFormat(is10Bit: Bool, is444: Bool) {
        lock.lock()
        let changed = (expect10Bit != is10Bit) || (expect444 != is444)
        expect10Bit = is10Bit
        expect444 = is444
        if changed {
            decodeLogOnce = false
            let old = session
            let hadActiveSession = (old != nil || formatDesc != nil)
            session = nil
            formatDesc = nil
            if hadActiveSession {
                awaitingCleanRefresh = true
                recoveryWaitStartNs = tailDeskUptimeNs()
            }
            lock.unlock()
            if let old {
                VTDecompressionSessionInvalidate(old)
            }
            if hadActiveSession {
                onDecodeError?()
            }
            return
        }
        lock.unlock()
    }

    deinit {
        invalidate()
    }

    func decode(annexB: Data, ptsUs: UInt64, isKeyframe: Bool = false, ltrToken: UInt32 = 0, timing: FrameStageTimestamps? = nil) {
        var paramsChanged = false
        var hasVCL = false

        lock.lock()
        if awaitingCleanRefresh && !isKeyframe {
            let now = tailDeskUptimeNs()
            let retry = now &- recoveryWaitStartNs >= 350_000_000
            if retry { recoveryWaitStartNs = now }
            lock.unlock()
            if retry { onDecodeError?() }
            return
        }
        if isKeyframe { awaitingCleanRefresh = false }
        hvccBuffer.removeAll(keepingCapacity: true)

        annexB.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let n = raw.count
            var i = 0
            var naluStart: Int?

            func flush(_ end: Int) {
                guard let s = naluStart, s < end else { return }
                let len = end - s
                let nalType = (ptr[s] >> 1) & 0x3F
                switch nalType {
                case 32:
                    let d = Data(bytes: ptr.advanced(by: s), count: len)
                    if vps != d { vps = d; paramsChanged = true }
                case 33:
                    let d = Data(bytes: ptr.advanced(by: s), count: len)
                    if sps != d { sps = d; paramsChanged = true }
                case 34:
                    let d = Data(bytes: ptr.advanced(by: s), count: len)
                    if pps != d { pps = d; paramsChanged = true }
                default:
                    hasVCL = true
                    var lenBE = UInt32(len).bigEndian
                    withUnsafeBytes(of: &lenBE) { hvccBuffer.append(contentsOf: $0) }
                    hvccBuffer.append(ptr.advanced(by: s), count: len)
                }
            }

            while i + 3 <= n {
                let scLen: Int
                if i + 4 <= n && ptr[i] == 0 && ptr[i + 1] == 0 && ptr[i + 2] == 0 && ptr[i + 3] == 1 {
                    scLen = 4
                } else if ptr[i] == 0 && ptr[i + 1] == 0 && ptr[i + 2] == 1 {
                    scLen = 3
                } else {
                    i += 1
                    continue
                }
                flush(i)
                i += scLen
                naluStart = i
            }
            flush(n)
        }

        // Retire the old decoder after releasing the callback's metadata lock.
        var retired: VTDecompressionSession?
        defer {
            if let retired { VTDecompressionSessionInvalidate(retired) }
        }
        if paramsChanged || formatDesc == nil, let v = vps, let s = sps, let p = pps {
            retired = session
            session = nil
            formatDesc = nil
            rebuildSessionLocked(vps: v, sps: s, pps: p)
        }
        guard let fd = formatDesc, let sess = session, hasVCL, !hvccBuffer.isEmpty else {
            lock.unlock()
            return
        }

        let count = hvccBuffer.count
        var blockBuf: CMBlockBuffer?
        let rc1 = hvccBuffer.withUnsafeBytes { raw -> OSStatus in
            guard let ptr = raw.baseAddress else { return -1 }
            var copied: CMBlockBuffer?
            let st = CMBlockBufferCreateWithMemoryBlock(
                allocator: nil,
                memoryBlock: nil,
                blockLength: count,
                blockAllocator: nil,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: count,
                flags: 0,
                blockBufferOut: &copied
            )
            guard st == noErr, let bb = copied else { return st }
            let cp = CMBlockBufferReplaceDataBytes(with: ptr, blockBuffer: bb, offsetIntoDestination: 0, dataLength: count)
            blockBuf = bb
            return cp
        }
        if decodeStartByPts.count >= 64 { decodeStartByPts.removeAll(keepingCapacity: true) }
        decodeStartByPts[ptsUs] = (tailDeskUptimeNs(), ltrToken, timing)
        lock.unlock()

        guard rc1 == noErr, let bb = blockBuf else { return }

        var sampleBuf: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(ptsUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var size = count
        guard CMSampleBufferCreateReady(
            allocator: nil,
            dataBuffer: bb,
            formatDescription: fd,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sampleBuf
        ) == noErr, let sb = sampleBuf else { return }

        let ref = Unmanaged.passUnretained(self).toOpaque()
        let flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression, ._1xRealTimePlayback]
        let result = VTDecompressionSessionDecodeFrame(sess, sampleBuffer: sb, flags: flags, frameRefcon: ref, infoFlagsOut: nil)
        if result != noErr {
            lock.lock()
            decodeStartByPts.removeValue(forKey: ptsUs)
            lock.unlock()
            onDecodeError?()
        }
    }

    func invalidate() {
        lock.lock()
        let old = session
        session = nil
        formatDesc = nil
        vps = nil
        sps = nil
        pps = nil
        awaitingCleanRefresh = false
        decodeStartByPts.removeAll()
        lock.unlock()
        if let old {
            VTDecompressionSessionInvalidate(old)
        }
    }

    private func rebuildSessionLocked(vps: Data, sps: Data, pps: Data) {
        var newDesc: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { vRaw in
            sps.withUnsafeBytes { sRaw in
                pps.withUnsafeBytes { pRaw in
                    guard let vPtr = vRaw.bindMemory(to: UInt8.self).baseAddress,
                          let sPtr = sRaw.bindMemory(to: UInt8.self).baseAddress,
                          let pPtr = pRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                    let ptrs = [vPtr, sPtr, pPtr]
                    let sizes = [vps.count, sps.count, pps.count]
                    return ptrs.withUnsafeBufferPointer { ptrBuf in
                        sizes.withUnsafeBufferPointer { sizeBuf in
                            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: nil,
                                parameterSetCount: 3,
                                parameterSetPointers: ptrBuf.baseAddress!,
                                parameterSetSizes: sizeBuf.baseAddress!,
                                nalUnitHeaderLength: 4,
                                extensions: nil,
                                formatDescriptionOut: &newDesc
                            )
                        }
                    }
                }
            }
        }
        guard status == noErr, let desc = newDesc else { return }

        formatDesc = desc
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        onResolution?(Int(dims.width), Int(dims.height))

        // Zero-copy uncompressed bi-planar YUV output (420v / x420 / 444v / x444).
        // Without kCVPixelBufferPixelFormatTypeKey, Apple Silicon macOS 26 picks lossy `&8v0` at 4K+!
        let targetPixFmt: OSType
        if expect444 {
            targetPixFmt = expect10Bit
                ? kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
        } else {
            targetPixFmt = expect10Bit
                ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        let dstAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: targetPixFmt,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var cb = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { _, sourceFrameRefCon, status, _, imageBuffer, pts, _ in
                guard let ref = sourceFrameRefCon else { return }
                let dec = Unmanaged<HEVCDecoder>.fromOpaque(ref).takeUnretainedValue()
                guard status == noErr, let pb = imageBuffer else {
                    dec.onDecodeError?()
                    return
                }
                let ptsUs = UInt64(max(0, CMTimeConvertScale(pts, timescale: 1_000_000, method: .roundHalfAwayFromZero).value))
                var token: UInt32 = 0
                let decDoneNs = tailDeskUptimeNs()
                var decodeMs = 0.0
                var stageTiming: FrameStageTimestamps?
                dec.lock.lock()
                if let entry = dec.decodeStartByPts.removeValue(forKey: ptsUs) {
                    if !dec.awaitingCleanRefresh { token = entry.token }
                    decodeMs = Double(decDoneNs &- entry.startNs) / 1_000_000.0
                    if var st = entry.timing {
                        st.decodeDoneNs = decDoneNs
                        stageTiming = st
                    }
                }
                dec.lock.unlock()
                if token != 0 { dec.onReferenceDecoded?(token) }
                if !dec.decodeLogOnce && ProcessInfo.processInfo.environment["TAILDESK_LOG"] == "1" {
                    dec.decodeLogOnce = true
                    let pf = CVPixelBufferGetPixelFormatType(pb)
                    let chars = [
                        Character(UnicodeScalar((pf >> 24) & 0xFF)!),
                        Character(UnicodeScalar((pf >> 16) & 0xFF)!),
                        Character(UnicodeScalar((pf >> 8) & 0xFF)!),
                        Character(UnicodeScalar(pf & 0xFF)!),
                    ]
                    let fcc = String(chars)
                    let planes = CVPixelBufferGetPlaneCount(pb)
                    let w = CVPixelBufferGetWidth(pb)
                    let h = CVPixelBufferGetHeight(pb)
                    let mat = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil).map { "\($0)" } ?? "nil"
                    let line = "[DEC] \(w)x\(h) fmt=\(fcc) planes=\(planes) mat=\(mat)\n"
                    try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
                }
                dec.onDecodedFrame?(pb, ptsUs, decodeMs, stageTiming)
            },
            decompressionOutputRefCon: nil
        )
        var newSess: VTDecompressionSession?
        if VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: desc,
            decoderSpecification: [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary,
            imageBufferAttributes: dstAttrs as CFDictionary,
            outputCallback: &cb,
            decompressionSessionOut: &newSess
        ) == noErr, let s = newSess {
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_MaximizePowerEfficiency, value: kCFBooleanFalse)
            session = s
        }
    }
}
