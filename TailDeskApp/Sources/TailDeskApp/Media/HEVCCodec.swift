import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

enum HEVCProbe {
    struct Capabilities: Sendable {
        var supportsHEVC: Bool
        var supports10Bit: Bool
        var supports444: Bool
    }

    static func probe() -> Capabilities {
        let hw = testSession(profile: kVTProfileLevel_HEVC_Main_AutoLevel, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let main10 = testSession(profile: kVTProfileLevel_HEVC_Main10_AutoLevel, pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        let main444 = testSession(profile: "HEVC_Main444_10_AutoLevel" as CFString, pixelFormat: kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange)
        return Capabilities(supportsHEVC: hw, supports10Bit: main10, supports444: main444)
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
    var onEncodedFrame: ((Data, Bool, UInt64, Double) -> Void)?
    var onCodecInfo: ((CodecStatus) -> Void)?

    private var session: VTCompressionSession?
    private var width: Int32 = 0
    private var height: Int32 = 0
    private var currentBitrateMbps: Double = 16.0
    private var currentFps: Int32 = 60
    private var forceNextKeyframe = true
    private var use10Bit = false
    private var use444 = false
    private var staticSharp = true
    private let lock = NSLock()
    private let capabilities: HEVCProbe.Capabilities

    private var lastEncodeStartNs: [UInt64: UInt64] = [:]
    // Reusable Annex-B output buffer eliminates per-frame allocations at 60fps.
    private var annexBBuffer = Data(capacity: 256 * 1024)

    init() {
        self.capabilities = HEVCProbe.probe()
    }

    deinit {
        invalidate()
    }

    var probedCapabilities: HEVCProbe.Capabilities { capabilities }

    func configure(width: Int32, height: Int32, config: QualityConfig) {
        lock.lock()
        defer { lock.unlock() }
        let target10 = config.prefer10bit && capabilities.supports10Bit
        let target444 = config.prefer444 && capabilities.supports444
        self.staticSharp = config.staticSharp
        self.currentFps = Int32(max(15, min(120, config.targetFps)))

        if session == nil || self.width != width || self.height != height || self.use10Bit != target10 || self.use444 != target444 {
            invalidateLocked()
            self.width = max(64, width & ~1)
            self.height = max(64, height & ~1)
            self.use10Bit = target10
            self.use444 = target444
            createSessionLocked()
        } else {
            applyDynamicPropertiesLocked()
        }
    }

    func updateBitrate(mbps: Double, fps: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        currentBitrateMbps = max(1.0, min(60.0, mbps))
        currentFps = Int32(max(15, min(120, fps)))
        applyDynamicPropertiesLocked()
    }

    func requestKeyframe() {
        lock.lock()
        forceNextKeyframe = true
        lock.unlock()
    }

    func encode(pixelBuffer: CVPixelBuffer, pts: CMTime) {
        lock.lock()
        guard let s = session else {
            lock.unlock()
            return
        }
        let kf = forceNextKeyframe
        forceNextKeyframe = false
        let ptsUs = UInt64(max(0, pts.seconds * 1_000_000.0))
        let nowNs = DispatchTime.now().uptimeNanoseconds
        lastEncodeStartNs[ptsUs] = nowNs
        if lastEncodeStartNs.count > 64 {
            lastEncodeStartNs.removeAll(keepingCapacity: true)
        }
        lock.unlock()

        let frameProps: CFDictionary? = kf ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary) : nil
        let ref = Unmanaged.passUnretained(self).toOpaque()
        VTCompressionSessionEncodeFrame(
            s,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProps,
            sourceFrameRefcon: ref,
            infoFlagsOut: nil
        )
    }

    func invalidate() {
        lock.lock()
        invalidateLocked()
        lock.unlock()
    }

    private func invalidateLocked() {
        if let s = session {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
            session = nil
        }
    }

    private func createSessionLocked() {
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: false,
        ]
        var out: VTCompressionSession?
        let callback: VTCompressionOutputCallback = { _, sourceFrameRefCon, status, _, sampleBuffer in
            guard status == noErr, let ref = sourceFrameRefCon, let sb = sampleBuffer else { return }
            let encoder = Unmanaged<HEVCEncoder>.fromOpaque(ref).takeUnretainedValue()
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
            ? ("HEVC_Main444_10_AutoLevel" as CFString)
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
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        // Long GOP (10s) avoids periodic IDR Wi-Fi bursts; PLI triggers instant IDR on loss.
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (currentFps * 10) as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 10.0 as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowOpenGOP, value: kCFBooleanFalse)
        // Spatial AQ sharpens desktop text/UI edges without hurting encode speed (requires LLRC disabled).
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_SpatialAdaptiveQPLevel, value: kVTQPModulationLevel_Default as CFNumber)
        applyDynamicPropertiesLocked()
        VTCompressionSessionPrepareToEncodeFrames(s)
        forceNextKeyframe = true

        let info = CodecStatus(
            codec: "HEVC (H.265)",
            chroma: use444 ? "4:4:4" : "4:2:0",
            bitDepth: (use10Bit || use444) ? 10 : 8,
            width: UInt32(width),
            height: UInt32(height),
            supports444: capabilities.supports444,
            supports10Bit: capabilities.supports10Bit,
            hardwareAccelerated: true
        )
        onCodecInfo?(info)
    }

    private func applyDynamicPropertiesLocked() {
        guard let s = session else { return }
        let bps = Int(currentBitrateMbps * 1_000_000.0)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
        // Soft burst cap prevents 100ms Wi-Fi beacon queue bloat.
        let peakBytesPerSec = Int((currentBitrateMbps * 1.2 * 1_000_000.0) / 8.0)
        let limits: [CFNumber] = [peakBytesPerSec as CFNumber, 1.0 as CFNumber]
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: currentFps as CFNumber)
        let q: Double = staticSharp ? 0.85 : 0.65
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_Quality, value: q as CFNumber)
    }

    private func handleEncodedSampleBuffer(_ sb: CMSampleBuffer) {
        guard let dataBuf = CMSampleBufferGetDataBuffer(sb) else { return }
        var isKeyframe = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = arr.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let ptsUs = UInt64(max(0, pts.seconds * 1_000_000.0))
        var encodeMs = 0.0
        lock.lock()
        if let startNs = lastEncodeStartNs.removeValue(forKey: ptsUs) {
            encodeMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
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

        var totalLen = 0
        var rawPtr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(dataBuf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &rawPtr) == noErr,
              let base = rawPtr else {
            lock.unlock()
            return
        }

        var offset = 0
        while offset + 4 <= totalLen {
            let naluLen =
                (Int(UInt8(bitPattern: base[offset])) << 24) |
                (Int(UInt8(bitPattern: base[offset + 1])) << 16) |
                (Int(UInt8(bitPattern: base[offset + 2])) << 8) |
                Int(UInt8(bitPattern: base[offset + 3]))
            offset += 4
            guard naluLen > 0, offset + naluLen <= totalLen else { break }
            annexBBuffer.append(contentsOf: startCode)
            let bytes = UnsafeRawPointer(base.advanced(by: offset)).assumingMemoryBound(to: UInt8.self)
            annexBBuffer.append(bytes, count: naluLen)
            offset += naluLen
        }

        let payload = annexBBuffer.isEmpty ? nil : Data(annexBBuffer)
        lock.unlock()

        if let payload {
            onEncodedFrame?(payload, isKeyframe, ptsUs, encodeMs)
        }
    }
}

final class HEVCDecoder: @unchecked Sendable {
    var onDecodedFrame: ((CVPixelBuffer, UInt64, Double) -> Void)?
    var onResolution: ((Int, Int) -> Void)?

    private var formatDesc: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private let lock = NSLock()
    private var decodeStartByPts: [UInt64: UInt64] = [:]
    private var hvccBuffer = Data(capacity: 256 * 1024)

    deinit {
        invalidate()
    }

    func decode(annexB: Data, ptsUs: UInt64) {
        var paramsChanged = false
        var hasVCL = false

        lock.lock()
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

        if paramsChanged || formatDesc == nil, let v = vps, let s = sps, let p = pps {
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
        decodeStartByPts[ptsUs] = DispatchTime.now().uptimeNanoseconds
        if decodeStartByPts.count > 64 {
            decodeStartByPts.removeAll(keepingCapacity: true)
        }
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
        VTDecompressionSessionDecodeFrame(sess, sampleBuffer: sb, flags: flags, frameRefcon: ref, infoFlagsOut: nil)
    }

    func invalidate() {
        lock.lock()
        if let s = session {
            VTDecompressionSessionWaitForAsynchronousFrames(s)
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
        formatDesc = nil
        lock.unlock()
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

        if let s = session {
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
        formatDesc = desc
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        onResolution?(Int(dims.width), Int(dims.height))

        // Zero-copy native bi-planar YUV output (NV12 / P010):
        // Avoids full-frame BGRA conversion and cuts memory bandwidth by up to 62.5%!
        let dstAttrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var cb = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { _, sourceFrameRefCon, status, _, imageBuffer, pts, _ in
                guard status == noErr, let ref = sourceFrameRefCon, let pb = imageBuffer else { return }
                let dec = Unmanaged<HEVCDecoder>.fromOpaque(ref).takeUnretainedValue()
                let ptsUs = UInt64(max(0, pts.seconds * 1_000_000.0))
                var decodeMs = 0.0
                dec.lock.lock()
                if let startNs = dec.decodeStartByPts.removeValue(forKey: ptsUs) {
                    decodeMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
                }
                dec.lock.unlock()
                dec.onDecodedFrame?(pb, ptsUs, decodeMs)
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
        ) == noErr {
            session = newSess
        }
    }
}
