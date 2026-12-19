import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

/// Converts ScreenCaptureKit audio `CMSampleBuffer` (48kHz stereo Float32) into compact
/// 48kHz stereo Int16 interleaved PCM chunks (<= 3840 bytes / 20ms) for low-latency WebRTC
/// unreliable DataChannel streaming with zero external codec dependencies.
enum AudioPCMCodec {
    static let sampleRate: Double = 48_000
    static let channels: UInt32 = 2
    /// 20ms @ 48kHz stereo Int16 = 960 frames * 2 ch * 2 bytes = 3840 bytes.
    static let packetFrames = 960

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

        let neededBytes = MemoryLayout<AudioBufferList>.size + max(0, chCount - 1) * MemoryLayout<AudioBuffer>.size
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

        var interleaved = [Int16](repeating: 0, count: numFrames * 2)
        rawABL.withUnsafeBytes { rawPtr in
            let abl = rawPtr.bindMemory(to: AudioBufferList.self).baseAddress!
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl))
            guard !buffers.isEmpty else { return }

            if isFloat && bits == 32 {
                if isNonInterleaved && buffers.count >= 2,
                   let lData = buffers[0].mData?.assumingMemoryBound(to: Float32.self),
                   let rData = buffers[1].mData?.assumingMemoryBound(to: Float32.self) {
                    for i in 0..<numFrames {
                        interleaved[i * 2] = floatToInt16(lData[i])
                        interleaved[i * 2 + 1] = floatToInt16(rData[i])
                    }
                } else if isNonInterleaved, let mData = buffers[0].mData?.assumingMemoryBound(to: Float32.self) {
                    for i in 0..<numFrames {
                        let s = floatToInt16(mData[i])
                        interleaved[i * 2] = s
                        interleaved[i * 2 + 1] = s
                    }
                } else if let fData = buffers[0].mData?.assumingMemoryBound(to: Float32.self) {
                    for i in 0..<numFrames {
                        let l = fData[i * chCount]
                        let r = chCount >= 2 ? fData[i * chCount + 1] : l
                        interleaved[i * 2] = floatToInt16(l)
                        interleaved[i * 2 + 1] = floatToInt16(r)
                    }
                }
            } else if !isFloat && bits == 16, let sData = buffers[0].mData?.assumingMemoryBound(to: Int16.self) {
                for i in 0..<numFrames {
                    let l = sData[i * chCount]
                    let r = chCount >= 2 ? sData[i * chCount + 1] : l
                    interleaved[i * 2] = l
                    interleaved[i * 2 + 1] = r
                }
            }
        }

        // Slice into <= 20ms packets so SCTP unreliable channel delivers smoothly.
        var packets: [Data] = []
        var offset = 0
        while offset < numFrames {
            let count = min(packetFrames, numFrames - offset)
            let sampleStart = offset * 2
            let sampleEnd = sampleStart + count * 2
            let chunk = interleaved[sampleStart..<sampleEnd].withUnsafeBufferPointer { buf in
                Data(bytes: buf.baseAddress!, count: buf.count * MemoryLayout<Int16>.size)
            }
            packets.append(chunk)
            offset += count
        }
        return packets
    }

    @inline(__always)
    private static func floatToInt16(_ v: Float32) -> Int16 {
        let clamped = max(-1.0, min(1.0, v))
        return Int16(clamped * 32767.0)
    }
}

/// Low-latency stereo PCM player using `AVAudioEngine` + `AVAudioPlayerNode`.
final class AudioPlayerEngine: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: AudioPCMCodec.sampleRate,
        channels: AudioPCMCodec.channels,
        interleaved: false
    )!
    private let queue = DispatchQueue(label: "com.taildesk.audio.play", qos: .userInteractive)
    private var started = false
    private var queuedBuffers = 0
    private let lock = NSLock()
    private var muted = false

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
            self.player.stop()
            self.engine.stop()
            self.engine.detach(self.player)
            self.started = false
            self.lock.lock()
            self.queuedBuffers = 0
            self.lock.unlock()
        }
    }

    func playPCM16(_ data: Data) {
        lock.lock()
        if muted || queuedBuffers > 8 {
            lock.unlock()
            return
        }
        lock.unlock()

        let frameCount = data.count / (2 * MemoryLayout<Int16>.size)
        guard frameCount > 0 else { return }

        queue.async { [weak self] in
            guard let self else { return }
            if !self.started {
                self.startLocked()
            }
            guard self.started,
                  let buffer = AVAudioPCMBuffer(pcmFormat: self.format, frameCapacity: AVAudioFrameCount(frameCount)),
                  let chL = buffer.floatChannelData?[0],
                  let chR = buffer.floatChannelData?[1] else { return }
            buffer.frameLength = AVAudioFrameCount(frameCount)

            data.withUnsafeBytes { raw in
                guard let samples = raw.bindMemory(to: Int16.self).baseAddress else { return }
                let inv: Float32 = 1.0 / 32768.0
                for i in 0..<frameCount {
                    chL[i] = Float32(samples[i * 2]) * inv
                    chR[i] = Float32(samples[i * 2 + 1]) * inv
                }
            }

            self.lock.lock()
            self.queuedBuffers += 1
            self.lock.unlock()

            self.player.scheduleBuffer(buffer) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.queuedBuffers = max(0, self.queuedBuffers - 1)
                self.lock.unlock()
            }
            if !self.player.isPlaying {
                self.player.play()
            }
        }
    }

    private func startLocked() {
        guard !started else { return }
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
    private var didMute = false
    private var previousMuted: UInt32 = 0

    func applyMute(_ shouldMute: Bool) {
        if shouldMute && !didMute {
            if let cur = getSystemMute() {
                previousMuted = cur
                if cur == 0 {
                    setSystemMute(1)
                }
                didMute = true
            }
        } else if !shouldMute && didMute {
            setSystemMute(previousMuted)
            didMute = false
        }
    }

    func restore() {
        applyMute(false)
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

    private func getSystemMute() -> UInt32? {
        guard let dev = defaultOutputDevice() else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let rc = AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &val)
        return rc == noErr ? val : nil
    }

    private func setSystemMute(_ muted: UInt32) {
        guard let dev = defaultOutputDevice() else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var val = muted
        let size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectSetPropertyData(dev, &addr, 0, nil, size, &val)
    }
}
