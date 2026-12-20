import AudioToolbox
import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

/// Wire prefix identifying hardware-accelerated AAC-ELD 48kHz stereo 10ms frames (`~80–180 bytes`).
private let kAudioMagicAELD: [UInt8] = [0x41, 0x45, 0x4C, 0x44] // "AELD"

/// Stateful thread-safe `AudioToolbox` `kAudioFormatMPEG4AAC_ELD` encoder (48kHz stereo, 480 frames = 10ms, 128 kbps).
/// Shrinks audio bandwidth by 12×–24× vs raw PCM16 (`1.54 Mbps -> ~0.10 Mbps`) and guarantees every packet
/// fits well below Tailscale/LAN MTU (`~120 B << 1172 B`).
final class AudioAACELDEncoder: @unchecked Sendable {
    static let shared = AudioAACELDEncoder()
    static let frameSamples = 480 // 10ms @ 48kHz

    private let lock = NSLock()
    private let pcmFmt: AVAudioFormat
    private let aacFmt: AVAudioFormat?
    private let converter: AVAudioConverter?
    private var ringL: [Float32] = []
    private var ringR: [Float32] = []

    init() {
        let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioPCMCodec.sampleRate, channels: AudioPCMCodec.channels, interleaved: false)!
        self.pcmFmt = pcm
        var asbd = AudioStreamBasicDescription(
            mSampleRate: AudioPCMCodec.sampleRate,
            mFormatID: kAudioFormatMPEG4AAC_ELD,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.frameSamples),
            mBytesPerFrame: 0,
            mChannelsPerFrame: AudioPCMCodec.channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        let aac = AVAudioFormat(streamDescription: &asbd)
        self.aacFmt = aac
        if let aac, let conv = AVAudioConverter(from: pcm, to: aac) {
            conv.bitRate = 128_000
            self.converter = conv
        } else {
            self.converter = nil
        }
        ringL.reserveCapacity(4096)
        ringR.reserveCapacity(4096)
    }

    func reset() {
        lock.lock()
        ringL.removeAll(keepingCapacity: true)
        ringR.removeAll(keepingCapacity: true)
        converter?.reset()
        lock.unlock()
    }

    var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return converter != nil && aacFmt != nil
    }

    func encode(left: [Float32], right: [Float32]) -> [Data] {
        guard !left.isEmpty, left.count == right.count else { return [] }
        lock.lock()
        defer { lock.unlock() }

        guard let aacFmt, let conv = converter else { return [] }
        ringL.append(contentsOf: left)
        ringR.append(contentsOf: right)
        // Bound buffer if encoder ever falls behind
        if ringL.count > Self.frameSamples * 8 {
            let drop = ringL.count - Self.frameSamples * 4
            ringL.removeFirst(drop)
            ringR.removeFirst(drop)
        }

        var outPackets: [Data] = []
        let maxPktSize = max(512, conv.maximumOutputPacketSize)
        while ringL.count >= Self.frameSamples {
            guard let inBuf = AVAudioPCMBuffer(pcmFormat: pcmFmt, frameCapacity: AVAudioFrameCount(Self.frameSamples)),
                  let chL = inBuf.floatChannelData?[0],
                  let chR = inBuf.floatChannelData?[1] else { break }
            inBuf.frameLength = AVAudioFrameCount(Self.frameSamples)
            for i in 0..<Self.frameSamples {
                chL[i] = ringL[i]
                chR[i] = ringR[i]
            }
            ringL.removeFirst(Self.frameSamples)
            ringR.removeFirst(Self.frameSamples)

            let compBuf = AVAudioCompressedBuffer(format: aacFmt, packetCapacity: 1, maximumPacketSize: maxPktSize)
            var provided = false
            var err: NSError?
            let st = conv.convert(to: compBuf, error: &err) { _, outStatus in
                if provided { outStatus.pointee = .noDataNow; return nil }
                provided = true
                outStatus.pointee = .haveData
                return inBuf
            }
            if st != .error, compBuf.byteLength > 0 {
                let len = Int(compBuf.byteLength)
                var pkt = Data(capacity: 4 + len)
                pkt.append(contentsOf: kAudioMagicAELD)
                pkt.append(compBuf.data.assumingMemoryBound(to: UInt8.self), count: len)
                outPackets.append(pkt)
            }
        }
        return outPackets
    }
}

/// Converts ScreenCaptureKit audio `CMSampleBuffer` (48kHz stereo Float32) into compact
/// hardware-encoded `AAC-ELD` 10ms frames (`~80–180 bytes`, zero external deps) for ultra-low-latency streaming.
enum AudioPCMCodec {
    static let sampleRate: Double = 48_000
    static let channels: UInt32 = 2
    /// Fallback raw PCM slice size (5ms @ 48kHz stereo Int16 = 960 bytes <= MTU).
    static let packetFrames = 240

    static func encodeSampleBuffer(_ sampleBuffer: CMSampleBuffer) -> [Data] {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else {
            return []
        }
        let asbd = asbdPtr.pointee
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return [] }

        let chCount = Int(max(1, asbd.mChannelsPerFrame))
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bits = asbd.mBitsPerChannel

        var neededBytes = 0
        _ = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededBytes,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard neededBytes > 0 else { return [] }
        var rawABL = Data(count: neededBytes)
        var blockBuffer: CMBlockBuffer?

        let status = rawABL.withUnsafeMutableBytes { rawPtr -> OSStatus in
            let abl = rawPtr.bindMemory(to: AudioBufferList.self).baseAddress!
            return CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer,
                bufferListSizeNeededOut: nil,
                bufferListOut: abl,
                bufferListSize: neededBytes,
                blockBufferAllocator: nil,
                blockBufferMemoryAllocator: nil,
                flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                blockBufferOut: &blockBuffer
            )
        }
        guard status == noErr else { return [] }

        var left = [Float32](repeating: 0, count: numFrames)
        var right = [Float32](repeating: 0, count: numFrames)
        withExtendedLifetime(blockBuffer) {
            rawABL.withUnsafeBytes { rawPtr in
                let abl = rawPtr.bindMemory(to: AudioBufferList.self).baseAddress!
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl))
                guard !buffers.isEmpty else { return }

                if isFloat && bits == 32 {
                    if isNonInterleaved && buffers.count >= 2,
                       let lData = buffers[0].mData?.assumingMemoryBound(to: Float32.self),
                       let rData = buffers[1].mData?.assumingMemoryBound(to: Float32.self) {
                        let maxN = min(numFrames, Int(buffers[0].mDataByteSize) / 4, Int(buffers[1].mDataByteSize) / 4)
                        for i in 0..<maxN {
                            left[i] = max(-1.0, min(1.0, lData[i]))
                            right[i] = max(-1.0, min(1.0, rData[i]))
                        }
                    } else if isNonInterleaved, let mData = buffers[0].mData?.assumingMemoryBound(to: Float32.self) {
                        let maxN = min(numFrames, Int(buffers[0].mDataByteSize) / 4)
                        for i in 0..<maxN {
                            let s = max(-1.0, min(1.0, mData[i]))
                            left[i] = s; right[i] = s
                        }
                    } else if let fData = buffers[0].mData?.assumingMemoryBound(to: Float32.self) {
                        let maxN = min(numFrames, Int(buffers[0].mDataByteSize) / (4 * chCount))
                        for i in 0..<maxN {
                            let l = max(-1.0, min(1.0, fData[i * chCount]))
                            let r = chCount >= 2 ? max(-1.0, min(1.0, fData[i * chCount + 1])) : l
                            left[i] = l; right[i] = r
                        }
                    }
                } else if !isFloat && bits == 16, let sData = buffers[0].mData?.assumingMemoryBound(to: Int16.self) {
                    let maxN = min(numFrames, Int(buffers[0].mDataByteSize) / (2 * chCount))
                    let inv: Float32 = 1.0 / 32768.0
                    for i in 0..<maxN {
                        let l = Float32(sData[i * chCount]) * inv
                        let r = chCount >= 2 ? Float32(sData[i * chCount + 1]) * inv : l
                        left[i] = l; right[i] = r
                    }
                }
            }
        }

        // Primary path: native hardware AAC-ELD (~80–180 bytes / 10ms = 12×–24× bandwidth reduction).
        // When AAC-ELD is active, partial/priming buffers legitimately return [] while buffering;
        // NEVER fall through to PCM16 or the same samples would be emitted twice!
        if AudioAACELDEncoder.shared.isAvailable {
            return AudioAACELDEncoder.shared.encode(left: left, right: right)
        }

        // Fallback: MTU-safe 5ms PCM16 packets (960 bytes)
        var packets: [Data] = []
        var offset = 0
        while offset < numFrames {
            let count = min(packetFrames, numFrames - offset)
            var chunk = [Int16](repeating: 0, count: count * 2)
            for i in 0..<count {
                chunk[i * 2] = Int16(left[offset + i] * 32767.0)
                chunk[i * 2 + 1] = Int16(right[offset + i] * 32767.0)
            }
            let d = chunk.withUnsafeBufferPointer { buf in
                Data(bytes: buf.baseAddress!, count: buf.count * MemoryLayout<Int16>.size)
            }
            packets.append(d)
            offset += count
        }
        return packets
    }
}

/// Low-latency stereo audio player supporting both `AAC-ELD` (`"AELD"` magic) and legacy raw `PCM16`,
/// equipped with an adaptive 20–60ms Jitter Buffer and smooth cosine fade-out PLC on Wi-Fi stalls.
final class AudioPlayerEngine: @unchecked Sendable {
    private lazy var engine = AVAudioEngine()
    private lazy var player = AVAudioPlayerNode()
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: AudioPCMCodec.sampleRate,
        channels: AudioPCMCodec.channels,
        interleaved: false
    )!
    private var aacFmt: AVAudioFormat?
    private var aacDecoder: AVAudioConverter?
    private var aacInitialized = false
    private let queue = DispatchQueue(label: "com.taildesk.audio.play", qos: .userInteractive)
    private var started = false
    private var generation: UInt64 = 0
    private var configObserver: NSObjectProtocol?
    private var queuedBuffers = 0
    private var prefillQueue: [AVAudioPCMBuffer] = []
    private var isBuffering = true
    private var highWaterStreak = 0
    private var lastArrivalNs: UInt64 = 0
    private var jitterMs: Double = 0
    private var lastGoodL: [Float32] = []
    private var lastGoodR: [Float32] = []
    private let lock = NSLock()
    private var muted = false

    init() {}

    deinit {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func ensureAACDecoderLocked() {
        guard !aacInitialized else { return }
        aacInitialized = true
        var asbd = AudioStreamBasicDescription(
            mSampleRate: AudioPCMCodec.sampleRate,
            mFormatID: kAudioFormatMPEG4AAC_ELD,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(AudioAACELDEncoder.frameSamples),
            mBytesPerFrame: 0,
            mChannelsPerFrame: AudioPCMCodec.channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        let aac = AVAudioFormat(streamDescription: &asbd)
        self.aacFmt = aac
        if let aac {
            self.aacDecoder = AVAudioConverter(from: aac, to: self.format)
        }
    }

    func setMuted(_ isMuted: Bool) {
        lock.lock()
        muted = isMuted
        lock.unlock()
    }

    func start() {
        queue.async { [weak self] in
            self?.startLocked()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self, self.started else { return }
            self.lock.lock()
            self.generation &+= 1
            self.queuedBuffers = 0
            self.lock.unlock()
            self.player.stop()
            self.engine.stop()
            self.engine.detach(self.player)
            self.started = false
            self.prefillQueue.removeAll()
            self.isBuffering = true
            self.highWaterStreak = 0
            self.lastArrivalNs = 0
            self.jitterMs = 0
            self.aacDecoder?.reset()
        }
    }

    /// Plays either an `"AELD"`-prefixed AAC-ELD packet or legacy raw Int16 stereo PCM16 bytes.
    func playPCM16(_ data: Data) {
        lock.lock()
        if muted || queuedBuffers > 12 {
            lock.unlock()
            return
        }
        lock.unlock()
        guard data.count >= 4 else { return }

        queue.async { [weak self] in
            guard let self else { return }
            if !self.started {
                self.startLocked()
            }
            guard self.started else { return }

            // Measure arrival jitter to size adaptive jitter buffer (20ms clean -> 50ms jittery Wi-Fi)
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if self.lastArrivalNs > 0 {
                let deltaMs = Double(nowNs &- self.lastArrivalNs) / 1_000_000.0
                let dev = abs(deltaMs - 10.0)
                self.jitterMs = self.jitterMs * 0.85 + min(80.0, dev) * 0.15
            }
            self.lastArrivalNs = nowNs

            guard let buffer = self.decodeToPCMBuffer(data) else { return }
            let targetPrefill = self.jitterMs > 20.0 ? 5 : (self.jitterMs > 8.0 ? 3 : 2)

            if self.isBuffering {
                self.highWaterStreak = 0
                self.prefillQueue.append(buffer)
                if self.prefillQueue.count >= targetPrefill {
                    self.isBuffering = false
                    for b in self.prefillQueue {
                        self.scheduleOneBuffer(b)
                    }
                    self.prefillQueue.removeAll(keepingCapacity: true)
                }
            } else {
                // Smooth clock-drift / burst recovery: trim one frame (preferring silence)
                // before the buffer hits the hard drop cap (> 120 ms).
                self.lock.lock()
                let depth = self.queuedBuffers
                self.lock.unlock()
                if depth >= targetPrefill + 3 {
                    self.highWaterStreak += 1
                    let rms = self.bufferRMS(buffer)
                    if (rms < 0.002 && self.highWaterStreak >= 8) || self.highWaterStreak >= 80 {
                        self.highWaterStreak = 0
                        return
                    }
                } else {
                    self.highWaterStreak = 0
                }
                self.scheduleOneBuffer(buffer)
            }
        }
    }

    private func bufferRMS(_ buf: AVAudioPCMBuffer) -> Float {
        let n = Int(buf.frameLength)
        guard n > 0, let l = buf.floatChannelData?[0], let r = buf.floatChannelData?[1] else { return 0 }
        var sum: Float = 0
        let step = max(1, n / 48)
        var count = 0
        var i = 0
        while i < n {
            let lv = l[i], rv = r[i]
            sum += lv * lv + rv * rv
            count += 1
            i += step
        }
        return count > 0 ? sqrtf(sum / Float(count * 2)) : 0
    }

    private func decodeToPCMBuffer(_ data: Data) -> AVAudioPCMBuffer? {
        // Check for "AELD" magic prefix
        if data.count > 4 &&
            data[data.startIndex] == kAudioMagicAELD[0] &&
            data[data.startIndex + 1] == kAudioMagicAELD[1] &&
            data[data.startIndex + 2] == kAudioMagicAELD[2] &&
            data[data.startIndex + 3] == kAudioMagicAELD[3] {
            ensureAACDecoderLocked()
            guard let aacFmt, let dec = aacDecoder else { return nil }
            let payloadLen = data.count - 4
            let compBuf = AVAudioCompressedBuffer(format: aacFmt, packetCapacity: 1, maximumPacketSize: max(512, payloadLen))
            compBuf.byteLength = UInt32(payloadLen)
            compBuf.packetCount = 1
            if let desc = compBuf.packetDescriptions {
                desc[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(payloadLen))
            }
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                memcpy(compBuf.data, base.advanced(by: 4), payloadLen)
            }
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(AudioAACELDEncoder.frameSamples)) else { return nil }
            var provided = false
            var err: NSError?
            let st = dec.convert(to: outBuf, error: &err) { _, outStatus in
                if provided { outStatus.pointee = .noDataNow; return nil }
                provided = true
                outStatus.pointee = .haveData
                return compBuf
            }
            guard st != .error, outBuf.frameLength > 0 else { return nil }
            cacheLastGood(outBuf)
            return outBuf
        }

        // Legacy raw Int16 stereo PCM16 fallback
        let frameCount = data.count / (2 * MemoryLayout<Int16>.size)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let chL = buffer.floatChannelData?[0],
              let chR = buffer.floatChannelData?[1] else { return nil }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        data.withUnsafeBytes { raw in
            guard let samples = raw.bindMemory(to: Int16.self).baseAddress else { return }
            let inv: Float32 = 1.0 / 32768.0
            for i in 0..<frameCount {
                chL[i] = Float32(samples[i * 2]) * inv
                chR[i] = Float32(samples[i * 2 + 1]) * inv
            }
        }
        cacheLastGood(buffer)
        return buffer
    }

    private func cacheLastGood(_ buf: AVAudioPCMBuffer) {
        let n = Int(buf.frameLength)
        guard n > 0, let l = buf.floatChannelData?[0], let r = buf.floatChannelData?[1] else { return }
        if lastGoodL.count != n {
            lastGoodL = [Float32](repeating: 0, count: n)
            lastGoodR = [Float32](repeating: 0, count: n)
        }
        for i in 0..<n { lastGoodL[i] = l[i]; lastGoodR[i] = r[i] }
    }

    private func makeFadeOutPLC() -> AVAudioPCMBuffer? {
        let n = lastGoodL.count
        guard n > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
              let chL = buf.floatChannelData?[0],
              let chR = buf.floatChannelData?[1] else { return nil }
        buf.frameLength = AVAudioFrameCount(n)
        for i in 0..<n {
            // Smooth cosine decay from 0.55 -> 0.0 eliminates harsh click/pop on Wi-Fi stall underrun
            let gain = Float32(0.55 * 0.5 * (1.0 + cos(Double.pi * Double(i) / Double(max(1, n - 1)))))
            chL[i] = lastGoodL[i] * gain
            chR[i] = lastGoodR[i] * gain
        }
        return buf
    }

    private func scheduleOneBuffer(_ buffer: AVAudioPCMBuffer) {
        // Handle macOS audio route changes (headphones/AirPods/BT HFP) where AVAudioEngine auto-stops.
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                return
            }
        }
        lock.lock()
        queuedBuffers += 1
        let gen = generation
        lock.unlock()

        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self.generation == gen else {
                self.lock.unlock()
                return
            }
            self.queuedBuffers = max(0, self.queuedBuffers - 1)
            let rem = self.queuedBuffers
            self.lock.unlock()
            if rem == 0 {
                self.queue.async { [weak self] in
                    guard let self, self.started, !self.isBuffering, self.engine.isRunning else { return }
                    self.lock.lock()
                    let stillEmpty = (self.generation == gen && self.queuedBuffers == 0)
                    self.lock.unlock()
                    if stillEmpty, let plc = self.makeFadeOutPLC() {
                        self.isBuffering = true
                        self.player.scheduleBuffer(plc)
                    }
                }
            }
        }
        if engine.isRunning && !player.isPlaying {
            player.play()
        }
    }

    private func startLocked() {
        guard !started else { return }
        if configObserver == nil {
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self, self.started else { return }
                    self.lock.lock()
                    self.generation &+= 1
                    self.queuedBuffers = 0
                    self.lock.unlock()
                    self.prefillQueue.removeAll()
                    self.isBuffering = true
                    if !self.engine.isRunning {
                        try? self.engine.start()
                    }
                }
            }
        }
        lock.lock()
        generation &+= 1
        queuedBuffers = 0
        lock.unlock()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            player.play()
            started = true
        } catch {
            engine.detach(player)
        }
    }
}

/// Temporarily mutes the host Mac's physical speaker output during remote audio streaming,
/// restoring the original mute state cleanly on disconnect or stop.
@MainActor
final class SystemAudioMuteController {
    // Hold an advisory lock while we own the mute. A second app instance must
    // not undo a live session. A crash releases the lock but leaves the UID.
    private var journal: FileHandle?

    private func openJournal() -> FileHandle? {
        let dir = URL.applicationSupportDirectory.appendingPathComponent("TailDesk", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch { return nil }
        let fd = open(dir.appendingPathComponent("speaker-mute").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func uid(of device: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                               mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }

    // Only an originally unmuted device ever gets a journal entry.
    private func recover(_ file: FileHandle) throws -> Bool {
        try file.seek(toOffset: 0)
        guard let data = try file.read(upToCount: 4096), !data.isEmpty else { return true }
        guard let saved = String(data: data, encoding: .utf8) else { return false }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                               mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &devices) == noErr,
              let original = devices.first(where: { uid(of: $0) == saved }),
              let muted = getSystemMute(device: original),
              muted == 0 || setSystemMute(0, device: original) else { return false }
        try file.truncate(atOffset: 0)
        try file.synchronize()
        return true
    }

    func recoverAfterCrash() {
        guard journal == nil, let file = openJournal() else { return }
        _ = try? recover(file)
    }

    func applyMute(_ shouldMute: Bool) {
        guard shouldMute else { restore(); return }
        guard journal == nil, let file = openJournal(), (try? recover(file)) == true,
              let dev = defaultOutputDevice(), getSystemMute(device: dev) == 0,
              let id = uid(of: dev), !id.isEmpty else { return }
        do {
            try file.seek(toOffset: 0)
            try file.write(contentsOf: Data(id.utf8))
            try file.synchronize()
            guard setSystemMute(1, device: dev) else {
                try file.truncate(atOffset: 0)
                return
            }
            journal = file
        } catch {
            try? file.truncate(atOffset: 0)
        }
    }

    func restore() {
        guard let file = journal else { return }
        _ = try? recover(file)
        journal = nil
    }

    private func defaultOutputDevice() -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let rc = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        return rc == noErr && devID != 0 ? devID : nil
    }

    private func getSystemMute(device dev: AudioObjectID) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let rc = AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &val)
        return rc == noErr ? val : nil
    }

    private func setSystemMute(_ muted: UInt32, device dev: AudioObjectID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var val = muted
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(dev, &addr, 0, nil, size, &val) == noErr
    }
}

/// Reads and adjusts the host Mac's default output volume (`0.0 ... 1.0`) for remote volume controls.
enum SystemVolumeController {
    static func defaultOutputDevice() -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let rc = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        return rc == noErr && devID != 0 ? devID : nil
    }

    static func getVolume() -> Float? {
        guard let dev = defaultOutputDevice() else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let rc = AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &vol)
        return rc == noErr ? vol : nil
    }

    static func setVolume(_ value: Float) {
        guard let dev = defaultOutputDevice() else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var vol = max(0.0, min(1.0, value))
        let size = UInt32(MemoryLayout<Float32>.size)
        AudioObjectSetPropertyData(dev, &addr, 0, nil, size, &vol)
    }

    static func adjustVolume(by delta: Float) -> Float {
        let cur = getVolume() ?? 0.5
        let next = max(0.0, min(1.0, cur + delta))
        setVolume(next)
        return next
    }
}

/// Captures local Mac microphone input and encodes to hardware AAC-ELD 48kHz stereo 10ms frames
/// for two-way voice passthrough (client -> host).
final class MicrophoneCaptureEngine: @unchecked Sendable {
    var onEncodedPacket: ((Data) -> Void)?

    private let engine = AVAudioEngine()
    private let encoder = AudioAACELDEncoder()
    private let lock = NSLock()
    private var running = false
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: AudioPCMCodec.sampleRate,
        channels: AudioPCMCodec.channels,
        interleaved: false
    )!

    func start() -> Bool {
        lock.lock()
        if running { lock.unlock(); return true }
        lock.unlock()

        let input = engine.inputNode
        let hwFmt = input.outputFormat(forBus: 0)
        guard hwFmt.sampleRate > 0, hwFmt.channelCount > 0 else { return false }
        let needsConvert = (hwFmt != targetFormat)
        let converter = needsConvert ? AVAudioConverter(from: hwFmt, to: targetFormat) : nil
        if needsConvert && converter == nil { return false }
        if let converter, hwFmt.channelCount == 1 {
            // Duplicate mono mic into both stereo channels so right channel isn't silent.
            converter.channelMap = [0, 0]
        }
        encoder.reset()

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 960, format: hwFmt) { [weak self] buffer, _ in
            guard let self else { return }
            let outBuf: AVAudioPCMBuffer
            if let converter {
                let ratio = self.targetFormat.sampleRate / max(1.0, hwFmt.sampleRate)
                let cap = AVAudioFrameCount(max(480, Int((Double(buffer.frameLength) * ratio).rounded(.up)) + 64))
                guard let converted = AVAudioPCMBuffer(pcmFormat: self.targetFormat, frameCapacity: cap) else { return }
                var provided = false
                var err: NSError?
                let st = converter.convert(to: converted, error: &err) { _, outStatus in
                    if provided { outStatus.pointee = .noDataNow; return nil }
                    provided = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                guard st != .error, converted.frameLength > 0 else { return }
                outBuf = converted
            } else {
                outBuf = buffer
            }

            let n = Int(outBuf.frameLength)
            guard n > 0, let channels = outBuf.floatChannelData else { return }
            let chL = channels[0]
            let chR = outBuf.format.channelCount >= 2 ? channels[1] : chL
            var left = [Float32](repeating: 0, count: n)
            var right = [Float32](repeating: 0, count: n)
            for i in 0..<n {
                left[i] = max(-1.0, min(1.0, chL[i]))
                right[i] = max(-1.0, min(1.0, chR[i]))
            }
            for pkt in self.encoder.encode(left: left, right: right) {
                self.onEncodedPacket?(pkt)
            }
        }

        do {
            try engine.start()
            lock.lock(); running = true; lock.unlock()
            return true
        } catch {
            input.removeTap(onBus: 0)
            return false
        }
    }

    func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        lock.unlock()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        encoder.reset()
    }
}
