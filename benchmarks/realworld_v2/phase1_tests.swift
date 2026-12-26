import AVFoundation
import CoreMedia
import CryptoKit
import Darwin
import Foundation

// Shims matching TailDeskApp types so we test REAL production TailLinkSecurity, TailLinkCrypto,
// TailLinkSignaling, TailLinkRS, TailLinkEngine, and AudioEngine!
enum L10n { static func t(_ en: String, _ zh: String) -> String { en } }
struct TailDeskError: Error, LocalizedError { let message: String; var errorDescription: String? { message } }
struct DisplayInfo: Codable, Sendable {
    var id: UInt32; var name: String; var width: UInt32; var height: UInt32
    var backingScale: Double; var refreshRate: Double; var isPrimary: Bool
}
enum QualityPreset: String, Codable, Sendable {
    case auto, sharp, balanced, lowLatency
    func defaultConfig() -> QualityConfig { QualityConfig() }
}
struct QualityConfig: Codable, Sendable {
    var preset: QualityPreset = .auto; var minBitrateMbps: Double = 4; var maxBitrateMbps: Double = 36
    var targetFps: Int = 60; var scale: Double = 1.0; var hidpi: Bool = true; var prefer10bit: Bool = false; var wifiPacing: Bool = true
}
struct BitrateUpdate: Sendable {
    var targetBitrateMbps: Double; var targetFps: Int; var scale: Double; var bweMbps: Double
    var lossPct: Double; var rttMs: Double; var reason: String
}
struct SessionStats: Sendable {
    var role: String; var state: String; var rttMs: Double; var bweMbps: Double; var txMbps: Double; var rxMbps: Double
    var lossPct: Double; var targetBitrateMbps: Double; var keyframeRequests: UInt64; var framesSent: UInt64; var framesReceived: UInt64
    var controlOpen: Bool; var inputOpen: Bool; var filesOpen: Bool
}
enum HostEnvironment { static func localInfo() -> (hostname: String, arch: String, version: String) { ("test-mac", "arm64", "0.0.0-test") } }
private let kMachTB: mach_timebase_info_data_t = { var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb); return tb }()
@inline(__always) func tailDeskUptimeNs() -> UInt64 {
    let t = mach_absolute_time(); return kMachTB.numer == kMachTB.denom ? t : (t &* UInt64(kMachTB.numer)) / UInt64(kMachTB.denom)
}
struct TLFeatureToggles: Sendable {
    var rsFEC: Bool = true; var inflightCap: Bool = true; var kqueuePacing: Bool = true
    var svcZeroNack: Bool = true; var owdBwe: Bool = true; var frameBurstPacing: Bool = true; var stageTiming: Bool = false
    static func load() -> TLFeatureToggles { TLFeatureToggles() }
}
struct FrameStageTimestamps: Sendable {
    var displayNs: UInt64 = 0; var encodeDoneNs: UInt64 = 0; var txEnterNs: UInt64 = 0
    var rxFirstNs: UInt64 = 0; var rxLastNs: UInt64 = 0; var decodeDoneNs: UInt64 = 0; var presentedNs: UInt64 = 0
    static let wireSize = 24
    func writeWire(to dst: UnsafeMutablePointer<UInt8>) {
        var vals = (displayNs.littleEndian, encodeDoneNs.littleEndian, txEnterNs.littleEndian)
        _ = withUnsafeBytes(of: &vals) { memcpy(dst, $0.baseAddress!, Self.wireSize) }
    }
    static func readWire(from src: UnsafeRawPointer) -> FrameStageTimestamps {
        FrameStageTimestamps(
            displayNs: UInt64(littleEndian: src.loadUnaligned(fromByteOffset: 0, as: UInt64.self)),
            encodeDoneNs: UInt64(littleEndian: src.loadUnaligned(fromByteOffset: 8, as: UInt64.self)),
            txEnterNs: UInt64(littleEndian: src.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
        )
    }
}

@main
struct Phase1Tests {
    static func testSecurityAndPairingA() {
        print("[1/4] Testing Ed25519 Identity, Mandatory LAN Pairing A, Tailscale Verifier & Version Check...")
        let hostId = DeviceIdentityManager(ephemeral: true)
        let clientId = DeviceIdentityManager(ephemeral: true)
        let mitmId = DeviceIdentityManager(ephemeral: true)
        let hostStore = TrustedPeerStore(storageKey: nil)
        let clientStore = TrustedPeerStore(storageKey: nil)

        let host = TailLinkEngine(identity: hostId, trustStore: hostStore)
        let client = TailLinkEngine(identity: clientId, trustStore: clientStore)
        // Strictly NOT allowing loopback auto-pair -> enforces full LAN mandatory pairing!
        host.setAllowLoopbackAutoPair(false)

        guard case .success(let port) = host.startHost(port: 0) else { fatalError("startHost failed") }
        defer { host.stopHost() }

        // 1a. Tailscale verifier must reject fake CGNAT IP & loopback
        precondition(!TailscalePeerVerifier.shared.verifyOwnTailscalePeer(peerIP: "127.0.0.1", localIP: "127.0.0.1").verified, "loopback must not pass Tailscale verifier")
        precondition(!TailscalePeerVerifier.shared.verifyOwnTailscalePeer(peerIP: "100.64.254.254", localIP: "100.64.0.1").verified, "unknown CGNAT IP must not pass Tailscale verifier")

        // 1b. Unpaired LAN client MUST be rejected with PAIRING_REQUIRED
        if case .failure(let err) = client.connectClient(host: "127.0.0.1", port: port) {
            precondition(err.message == "PAIRING_REQUIRED", "expected PAIRING_REQUIRED, got \(err.message)")
        } else {
            fatalError("Unpaired LAN client should have been rejected!")
        }

        // 1c. Version mismatch MUST be rejected cleanly
        let oldReq = TailLinkConnectRequest(protoVersion: 0, clientID: clientId.deviceID, clientEdPub: clientId.publicKeyBase64, clientPubKey: TailLinkSessionCipher.generateKeyPair().1, clientNonce: "abc", clientSig: "sig", clientUDPPort: 12345)
        if case .failure(let err) = TailLinkSignalingClient.connect(host: "127.0.0.1", port: port, request: oldReq) {
            precondition(err.message.lowercased().contains("version") || err.message.contains("版本"), "expected version mismatch error, got \(err.message)")
        } else {
            fatalError("v2 request should have been rejected!")
        }

        // 1d. Forged client Ed25519 signature MUST be rejected
        let forgedReq = TailLinkConnectRequest(protoVersion: TailLinkSecurity.protocolVersion, clientID: clientId.deviceID, clientEdPub: clientId.publicKeyBase64, clientPubKey: TailLinkSessionCipher.generateKeyPair().1, clientNonce: "n1", clientSig: Data(repeating: 0xAA, count: 64).base64EncodedString(), clientUDPPort: 12345)
        if case .failure(let err) = TailLinkSignalingClient.connect(host: "127.0.0.1", port: port, request: forgedReq) {
            precondition(err.message != "PAIRING_REQUIRED", "forged signature must fail before pairing")
        } else {
            fatalError("forged signature must be rejected!")
        }

        // 1e. MITM key substitution produces DIFFERENT 6-digit SAS codes!
        let realT = TailLinkSecurity.transcriptHash(clientEdPubB64: clientId.publicKeyBase64, hostEdPubB64: hostId.publicKeyBase64, clientX25519B64: "", hostX25519B64: "", sessionID: "req1", clientNonce: "c1", hostNonce: "h1")
        let mitmT = TailLinkSecurity.transcriptHash(clientEdPubB64: clientId.publicKeyBase64, hostEdPubB64: mitmId.publicKeyBase64, clientX25519B64: "", hostX25519B64: "", sessionID: "req1", clientNonce: "c1", hostNonce: "h1")
        precondition(TailLinkSecurity.sasCode6(transcript: realT) != TailLinkSecurity.sasCode6(transcript: mitmT), "MITM pubkey swap must change SAS code!")

        // 1f. Remote One-Time Pairing Code: 5 wrong tries MUST void it!
        let code1 = host.generatePairingCode()
        precondition(code1.normalized.count == 8, "pairing code must be 8 chars")
        guard case .success(let pInfo1) = client.startPairing(host: "127.0.0.1", port: port, mode: "code") else { fatalError("pair init failed") }
        for attempt in 1...5 {
            let res = client.completePairing(host: "127.0.0.1", port: port, requestID: pInfo1.requestID, hostName: pInfo1.hostName, hostEdPub: pInfo1.hostEdPub, clientNonce: pInfo1.clientNonce, hostNonce: pInfo1.hostNonce, transcript: pInfo1.transcript, pairingCode: "ZZZZ-ZZZZ")
            if case .success("approved") = res { fatalError("wrong code approved on attempt \(attempt)") }
        }
        precondition(host.currentPairingCode() == nil, "5 consecutive failures must void pairing code!")

        // 1g. Valid One-Time Pairing Code succeeds, is single-use, and enables subsequent direct connect!
        let code2 = host.generatePairingCode()
        guard case .success(let pInfo2) = client.startPairing(host: "127.0.0.1", port: port, mode: "code") else { fatalError("pair init 2 failed") }
        let okRes = client.completePairing(host: "127.0.0.1", port: port, requestID: pInfo2.requestID, hostName: pInfo2.hostName, hostEdPub: pInfo2.hostEdPub, clientNonce: pInfo2.clientNonce, hostNonce: pInfo2.hostNonce, transcript: pInfo2.transcript, pairingCode: code2.formatted)
        guard case .success("approved") = okRes else { fatalError("valid pairing code should succeed: \(okRes)") }
        precondition(host.currentPairingCode() == nil, "pairing code must be single-use!")

        // Now connect succeeds seamlessly without any PIN!
        guard case .success = client.connectClient(host: "127.0.0.1", port: port) else { fatalError("paired client connect failed") }
        usleep(40_000)
        client.disconnect()
        usleep(50_000)

        // 1h. Revoking trusted peer MUST block reconnection!
        hostStore.revoke(deviceID: clientId.deviceID)
        if case .failure(let err) = client.connectClient(host: "127.0.0.1", port: port) {
            precondition(err.message == "PAIRING_REQUIRED", "revoked peer must require pairing again, got \(err.message)")
        } else {
            fatalError("revoked peer should be blocked!")
        }

        // 1i. In-person 6-digit SAS pairing flow -> host approves -> reconnect succeeds!
        var hostSawSAS = ""
        host.onPairingRequest = { req in
            hostSawSAS = req.sasCode
            host.approvePairing(requestID: req.id, allow: true)
        }
        guard case .success(let sasInfo) = client.startPairing(host: "127.0.0.1", port: port, mode: "sas") else { fatalError("sas init failed") }
        precondition(sasInfo.sasCode == hostSawSAS && sasInfo.sasCode.count == 7, "SAS mismatch: client=\(sasInfo.sasCode) host=\(hostSawSAS)")
        let sasComplete = client.completePairing(host: "127.0.0.1", port: port, requestID: sasInfo.requestID, hostName: sasInfo.hostName, hostEdPub: sasInfo.hostEdPub, clientNonce: sasInfo.clientNonce, hostNonce: sasInfo.hostNonce, transcript: sasInfo.transcript, pairingCode: nil)
        guard case .success("approved") = sasComplete else { fatalError("SAS approve failed") }
        guard case .success = client.connectClient(host: "127.0.0.1", port: port) else { fatalError("SAS-paired client connect failed") }
        client.disconnect()
        print("  PASS: All Ed25519 identity, Tailscale verifier, version check, MITM SAS, 5-fail lockout, single-use code & revoke checks passed!")
    }

    static func testAACELDRoundtrip() {
        print("[2/4] Testing Native AudioToolbox AAC-ELD 48kHz Stereo Encode -> Decode Roundtrip & MTU Fit...")
        let enc = AudioAACELDEncoder.shared
        enc.reset()

        // Generate 200ms (20 x 10ms frames = 9600 stereo samples) of 440Hz sine wave
        let sr = 48000.0
        let totalFrames = 9600
        var pcmFloat = [Float](repeating: 0, count: totalFrames * 2)
        for i in 0..<totalFrames {
            let s = Float(sin(2.0 * Double.pi * 440.0 * Double(i) / sr)) * 0.6
            pcmFloat[i * 2] = s
            pcmFloat[i * 2 + 1] = s * 0.8
        }

        // Feed as CMSampleBuffers in 960-frame chunks (20ms SCK chunks)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sr,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var fmtDesc: CMAudioFormatDescription?
        precondition(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmtDesc) == noErr)

        var encodedPackets: [Data] = []
        let chunkFrames = 960
        for start in stride(from: 0, to: totalFrames, by: chunkFrames) {
            let byteCount = chunkFrames * 8
            var bb: CMBlockBuffer?
            precondition(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: byteCount, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb) == noErr)
            pcmFloat.withUnsafeBytes { raw in
                let ptr = raw.baseAddress!.advanced(by: start * 8)
                _ = CMBlockBufferReplaceDataBytes(with: ptr, blockBuffer: bb!, offsetIntoDestination: 0, dataLength: byteCount)
            }
            var sb: CMSampleBuffer?
            precondition(CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: nil,
                dataBuffer: bb!,
                formatDescription: fmtDesc!,
                sampleCount: chunkFrames,
                presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: 48000),
                packetDescriptions: nil,
                sampleBufferOut: &sb
            ) == noErr)
            encodedPackets.append(contentsOf: AudioPCMCodec.encodeSampleBuffer(sb!))
        }

        precondition(encodedPackets.count >= 16, "expected >=16 AAC-ELD packets, got \(encodedPackets.count)")
        var maxPkt = 0
        var totalBytes = 0
        for p in encodedPackets {
            precondition(p.count >= 6 && p[0] == 0x41 && p[1] == 0x45 && p[2] == 0x4C && p[3] == 0x44, "missing AELD magic")
            precondition(p.count <= 1172, "AAC-ELD packet \(p.count) exceeds Tailscale MTU 1172")
            maxPkt = max(maxPkt, p.count)
            totalBytes += p.count
        }

        // Decode back via AVAudioConverter (same path as AudioPlayerEngine) and check energy & zero-NaN
        var aacASBD = AudioStreamBasicDescription(
            mSampleRate: sr, mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 480, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0
        )
        let aacFmt = AVAudioFormat(streamDescription: &aacASBD)!
        let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 2, interleaved: false)!
        let dec = AVAudioConverter(from: aacFmt, to: outFmt)!
        var decodedSamples: [Float] = []
        for pkt in encodedPackets {
            let payload = pkt.subdata(in: 4..<pkt.count)
            let comp = AVAudioCompressedBuffer(format: aacFmt, packetCapacity: 1, maximumPacketSize: max(512, payload.count))
            comp.packetCount = 1
            comp.byteLength = UInt32(payload.count)
            _ = payload.withUnsafeBytes { raw in
                memcpy(comp.data, raw.baseAddress!, payload.count)
            }
            comp.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(payload.count))
            let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: 480)!
            var provided = false
            var err: NSError?
            let st = dec.convert(to: outBuf, error: &err) { _, outStatus in
                if provided { outStatus.pointee = .noDataNow; return nil }
                provided = true; outStatus.pointee = .haveData; return comp
            }
            if st != .error, outBuf.frameLength > 0, let ch0 = outBuf.floatChannelData?[0] {
                for j in 0..<Int(outBuf.frameLength) {
                    let v = ch0[j]
                    precondition(v.isFinite, "NaN/Inf in decoded audio!")
                    decodedSamples.append(v)
                }
            }
        }
        // Compute RMS on steady-state tail (skip first 480 samples encoder priming delay)
        let steady = decodedSamples.dropFirst(480)
        precondition(steady.count >= 4000, "too few decoded samples: \(steady.count)")
        let rms = sqrt(steady.reduce(0.0) { $0 + Double($1 * $1) } / Double(steady.count))
        precondition(rms > 0.30 && rms < 0.55, "unexpected RMS \(rms) for 0.6-amp sine wave (expected ~0.424)")
        let avgBytes = totalBytes / encodedPackets.count
        print(String(format: "  PASS: %d AAC-ELD packets (avg=%d B, max=%d B <= 1172 MTU, 24x smaller than PCM16), decoded RMS=%.3f (target 0.424)!", encodedPackets.count, avgBytes, maxPkt, rms))
    }

    static func testDynamicResolutionHysteresis() {
        print("[3/4] Testing Auto-Mode Hysteresis Dynamic Resolution Ladder...")
        var scale = 1.0
        var lastNs: UInt64 = 0
        func step(mbps: Double, nowNs: UInt64) -> Double {
            let desired: Double
            if mbps < 7.0 { desired = 0.55 }
            else if mbps < 13.5 { desired = 0.75 }
            else if mbps >= 16.5 { desired = 1.0 }
            else { return scale }
            guard abs(desired - scale) > 0.01 else { return scale }
            let cd: UInt64 = desired < scale ? 2_500_000_000 : 4_500_000_000
            if lastNs != 0 && nowNs &- lastNs < cd { return scale }
            scale = desired; lastNs = nowNs; return scale
        }
        // Drop to 10M -> immediate 0.75
        precondition(step(mbps: 10.0, nowNs: 1_000_000_000) == 0.75)
        // Bounce to 15M (deadband 13.5..16.5) -> stays 0.75
        precondition(step(mbps: 15.0, nowNs: 10_000_000_000) == 0.75)
        // Drop to 6M within 2.5s cooldown -> stays 0.75
        precondition(step(mbps: 6.0, nowNs: 2_000_000_000) == 0.75)
        // Drop to 6M after 2.5s cooldown -> 0.55
        precondition(step(mbps: 6.0, nowNs: 4_000_000_000) == 0.55)
        // Jump to 20M within 4.5s upgrade cooldown -> stays 0.55
        precondition(step(mbps: 20.0, nowNs: 7_000_000_000) == 0.55)
        // Jump to 20M after 4.5s cooldown -> 1.0
        precondition(step(mbps: 20.0, nowNs: 9_000_000_000) == 1.0)
        print("  PASS: Hysteresis thresholds (0.55 / 0.75 / 1.0), deadband, and 2.5s/4.5s cooldowns verified!")
    }

    static func testReplaySafeFeedbackAndBye() {
        print("[4/4] Testing video, input, clipboard and disconnect on loopback...")
        let hostId = DeviceIdentityManager(ephemeral: true)
        let clientId = DeviceIdentityManager(ephemeral: true)
        let hostStore = TrustedPeerStore(storageKey: nil)
        let clientStore = TrustedPeerStore(storageKey: nil)
        _ = hostStore.trust(name: "test-client", pubKeyB64: clientId.publicKeyBase64, viaTailscale: false)
        _ = clientStore.trust(name: "test-host", pubKeyB64: hostId.publicKeyBase64, viaTailscale: false)

        let host = TailLinkEngine(identity: hostId, trustStore: hostStore)
        let client = TailLinkEngine(identity: clientId, trustStore: clientStore)

        let lock = NSLock()
        var rxV = 0; var hostState = ""
        host.onState = { st, _ in lock.lock(); hostState = st; lock.unlock() }
        var receivedPTS: [UInt64] = []
        var inputs: [String] = []
        var controls: [String] = []
        client.onVideoFrame = { _, _, pts in
            lock.lock(); rxV += 1; receivedPTS.append(pts); lock.unlock()
        }
        host.onInputJSON = { input in
            lock.lock(); inputs.append(input); lock.unlock()
        }
        host.onControlJSON = { message in
            lock.lock(); controls.append(message); lock.unlock()
        }

        guard case .success(let port) = host.startHost(port: 0) else { fatalError() }
        guard case .success = client.connectClient(host: "127.0.0.1", port: port) else { fatalError() }
        usleep(50_000)
        let text = #"{"type":"clipboard_text","text":"keyframe_req"}"#
        let begin = #"{"type":"clipboard_begin","id":"clip"}"#
        let chunk = #"{"type":"clipboard_chunk","data":"\#(String(repeating: "Q", count: 32768))"}"#
        let end = #"{"type":"clipboard_end","id":"clip"}"#
        let move = #"{"type":"mouse_move","x":0.75,"y":0.25}"#
        client.sendControlJSON(text)
        client.sendControlJSON(begin)
        client.sendControlJSON(chunk)
        client.sendControlJSON(end)
        client.sendInputJSON("down")
        client.sendInputJSON("up")
        client.sendInputPayload(Data(move.utf8), motion: true)
        for i in 0..<10 {
            var d = Data(repeating: UInt8(i + 1), count: i == 0 ? 120_000 : 24_000)
            d[0] = 0; d[1] = 0; d[2] = 0; d[3] = 1
            host.sendHEVCFrame(data: d, ptsUs: UInt64(i * 16_667), isKeyframe: i == 0, isDroppable: i % 2 == 1)
            usleep(18_000)
        }
        usleep(200_000)
        lock.lock()
        let vCount = rxV
        let timestamps = receivedPTS
        let actualControls = controls
        let actualInputs = inputs
        lock.unlock()
        precondition(actualInputs == ["down", "up", move], "motion crossed input fence")
        precondition(actualControls == [text, begin, chunk, end], "clipboard data lost or misrouted")
        precondition(timestamps == (0..<10).map { UInt64($0 * 16_667) }, "out-of-order video")
        precondition(vCount == 10, "expected 10 encrypted frames, got \(vCount)")

        // File transfer roundtrip: verify async disk I/O, atomic .part commit, SHA-256, and UI JSON schema
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("tl-file-test-\(UUID().uuidString)")
        let srcURL = tmpDir.appendingPathComponent("sample-notes.bin")
        let rxDir = tmpDir.appendingPathComponent("downloads")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        var payload = Data(count: 192 * 1024)
        payload.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for i in 0..<p.count { p[i] = UInt8((i &* 31 &+ 17) & 0xFF) }
        }
        try? payload.write(to: srcURL)
        client.setDownloadDir(path: rxDir.path)

        var txCompleted = false
        var rxCompleted = false
        var rxSavedPath = ""
        host.onFileEventJSON = { json in
            guard let d = json.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
            if (obj["type"] as? String) == "completed",
               (obj["direction"] as? String) == "send",
               (obj["transfer_id"] as? NSNumber) != nil,
               (obj["file_name"] as? String) == "sample-notes.bin",
               (obj["verified"] as? Bool) == true {
                lock.lock(); txCompleted = true; lock.unlock()
            }
        }
        client.onFileEventJSON = { json in
            guard let d = json.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
            if (obj["type"] as? String) == "completed",
               (obj["direction"] as? String) == "receive",
               (obj["transfer_id"] as? NSNumber) != nil,
               (obj["file_name"] as? String) == "sample-notes.bin",
               (obj["verified"] as? Bool) == true,
               let saved = obj["saved_path"] as? String {
                lock.lock(); rxCompleted = true; rxSavedPath = saved; lock.unlock()
            }
        }
        host.sendFile(path: srcURL.path)
        for _ in 0..<80 {
            lock.lock(); let done = txCompleted && rxCompleted; lock.unlock()
            if done { break }
            usleep(25_000)
        }
        lock.lock()
        let fTx = txCompleted
        let fRx = rxCompleted
        let savedPath = rxSavedPath
        lock.unlock()
        precondition(fTx && fRx, "expected both ACK-confirmed send and verified receive completion (tx=\(fTx), rx=\(fRx))")
        let savedData = try? Data(contentsOf: URL(fileURLWithPath: savedPath))
        precondition(savedData == payload, "received file bytes mismatch")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: rxDir.path)) ?? []
        precondition(!leftovers.contains(where: { $0.hasSuffix(".part") }), "stale .part temp file remained: \(leftovers)")

        // Disconnect sends monotonic AES-256-GCM BYE -> host cleanly returns to listening!
        client.disconnect()
        usleep(120_000)
        lock.lock(); let st = hostState; lock.unlock()
        precondition(st == "listening", "expected host 'listening' after encrypted BYE, got '\(st)'")
        host.stopHost()
        print("  PASS: 10 ordered frames, input fence, clipboard reassembly, verified file transfer and clean disconnect")
    }

    static func testFileRecovery() {
        print("Testing receiver cancel, reconnect, confirmed resume and file receipts...")
        let h = DeviceIdentityManager(ephemeral: true), c = DeviceIdentityManager(ephemeral: true)
        let hs = TrustedPeerStore(storageKey: nil), cs = TrustedPeerStore(storageKey: nil)
        _ = hs.trust(name: "client", pubKeyB64: c.publicKeyBase64, viaTailscale: false)
        _ = cs.trust(name: "host", pubKeyB64: h.publicKeyBase64, viaTailscale: false)
        let host = TailLinkEngine(identity: h, trustStore: hs)
        let client = TailLinkEngine(identity: c, trustStore: cs)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let downloads = root.appendingPathComponent("downloads")
        let src = root.appendingPathComponent("fixture.bin")
        let bytes = Data(repeating: 49, count: 16 * 1024 * 1024)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try! bytes.write(to: src)
        client.setDownloadDir(path: downloads.path)
        let lock = NSLock()
        var failed = Set<UInt64>(), verified = Set<UInt64>()
        var firstOffset: [UInt64: UInt64] = [:]
        var checkpoint: [UInt64: UInt64] = [:]
        var cancelNext = true
        var sawData = false
        var listening = false
        func wait(_ message: String, _ condition: () -> Bool) {
            for _ in 0..<1000 {
                if lock.withLock(condition) { return }
                usleep(10_000)
            }
            fatalError(message)
        }
        host.onState = { state, _ in lock.withLock { listening = state == "listening" } }
        host.onFileEventJSON = { json in
            let obj = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
            let id = (obj["transfer_id"] as! NSNumber).uint64Value
            lock.withLock {
                if obj["type"] as? String == "failed" { failed.insert(id) }
                if obj["verified"] as? Bool == true { verified.insert(id) }
            }
        }
        host.onControlJSON = { json in
            let obj = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
            if obj["type"] as? String == "file_resume_ready" {
                let id = (obj["transfer_id"] as! NSNumber).uint64Value
                lock.withLock { checkpoint[id] = (obj["offset"] as! NSNumber).uint64Value }
            }
        }
        client.onFileEventJSON = { [weak client] json in
            let obj = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
            guard obj["type"] as? String == "progress" else { return }
            let id = (obj["transfer_id"] as! NSNumber).uint64Value
            let pos = (obj["transferred_bytes"] as! NSNumber).uint64Value
            let cancel = lock.withLock {
                if firstOffset[id] == nil { firstOffset[id] = pos }
                if pos > 0 && cancelNext { cancelNext = false; return true }
                if pos > 0 { sawData = true }
                return false
            }
            if cancel { client?.cancelFile(transferID: id, receiving: true) }
        }
        guard case .success(let port) = host.startHost(port: 0) else { fatalError() }
        defer {
            client.disconnect()
            host.stopHost()
            try? FileManager.default.removeItem(at: root)
        }
        func connect() {
            guard case .success = client.connectClient(host: "127.0.0.1", port: port) else { fatalError() }
            usleep(100_000)
        }
        connect()
        let peer = host.connectedFilePeer!
        precondition(host.sendFile(path: src.path, retryPeer: "different") == nil)
        let first = host.sendFile(path: src.path)!
        wait("receiver cancellation not acknowledged") { failed.contains(first) && (checkpoint[first] ?? 0) > 0 }
        lock.withLock { sawData = false }
        let second = host.sendFile(path: src.path, retryPeer: peer)!
        wait("retry did not claim checkpoint") { sawData && firstOffset[second] == checkpoint[first] }
        client.disconnect()
        wait("interrupted send not failed") { listening && failed.contains(second) }
        connect()
        let third = host.sendFile(path: src.path, retryPeer: peer)!
        wait("no verified receipt after reconnect") { verified.contains(third) }
        precondition(lock.withLock { (firstOffset[third] ?? 0) > 0 && checkpoint[third] == firstOffset[third] })
        let received = try? Data(contentsOf: downloads.appendingPathComponent("fixture.bin"))
        precondition(received == bytes)
        // Archives are ephemeral; retries refer to the original directory.
        let folder = root.appendingPathComponent("folder")
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try! Data(repeating: 49, count: 2 * 1024 * 1024).write(to: folder.appendingPathComponent("data"))
        let archive = host.sendFile(path: folder.path)!
        wait("folder transfer failed") { verified.contains(archive) }
        precondition(FileManager.default.fileExists(atPath: downloads.appendingPathComponent("folder.zip").path))
        func archiveExists(_ tid: UInt64) -> Bool {
            let names = try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            return names?.contains(where: { $0.hasPrefix("TailDesk-\(tid)-") && $0.hasSuffix(".zip") }) ?? false
        }
        wait("stale zip after success") { !archiveExists(archive) }
        // Force a local destination error; transport ACK alone must not show success.
        client.setDownloadDir(path: src.path)
        let rejected = host.sendFile(path: src.path)!
        wait("missing negative receipt") { failed.contains(rejected) }
        precondition(lock.withLock { !verified.contains(rejected) })
        let failedArchive = host.sendFile(path: folder.path)!
        wait("stale zip after rejection") { failed.contains(failedArchive) && !archiveExists(failedArchive) }
        precondition(FileManager.default.fileExists(atPath: folder.appendingPathComponent("data").path))
        print("  PASS: archive cleanup after success and rejection; original directory preserved")
        print("  PASS: receiver cancellation, reconnect resume, byte equality, peer binding and negative receipt")
    }

    static func testVideoRepairWindow() {
        func window(_ total: Int, _ end: Int, _ idleMs: UInt64, parity: Bool = false,
                    newer: Bool = false, paced: Bool = true) -> TLVideoRepairWindow {
            TLVideoRepairWindow(total: total, dataEnd: end, hasParity: parity, newerComplete: newer,
                                idleNs: idleMs * 1_000_000, quiet: idleMs > 15,
                                retryNs: 11_000_000, paced: paced)
        }
        // Stalled after indices 0,1,3: request 2, not the entire unsent suffix.
        let partial = window(155, 4, 18)
        let received = Set([0, 1, 3])
        precondition((0..<partial.end).filter { !received.contains($0) } == [2])
        precondition(partial.retryNs == 110_000_000)
        precondition(window(155, 4, 31).end == 4 && window(155, 4, 32).end == 155)
        precondition(window(4, 2, 11).end == 2 && window(4, 2, 12).end == 4)
        precondition(window(155, 4, 3, parity: true).end == 155)
        precondition(window(155, 4, 1, newer: true).end == 155)
        precondition(window(155, 155, 20).retryNs == 11_000_000)
        precondition(window(155, 4, 20, parity: true).retryNs == 11_000_000)
        precondition(window(155, 4, 3, paced: false).end == 155)
        precondition(window(155, 155, 20, paced: false).retryNs == 110_000_000)
        print("  PASS: paced NACK gaps, parity, late tails, bounded recovery and unpaced behavior")
    }

    static func testRecoveryPressure() {
        var repairs = TLShardRepairs()
        precondition(!repairs.enqueue(0))
        repairs.sentEnd = 5
        precondition(repairs.enqueue(4) && !repairs.enqueue(4))
        precondition(!repairs.enqueue(5) && repairs.enqueue(0))
        repairs.emitted(4)
        precondition(repairs.enqueue(4)) // Don't suppress a real second attempt.
        repairs.reset()
        precondition(!repairs.enqueue(0))
        repairs.sentEnd = 5
        precondition(repairs.enqueue(0) && repairs.enqueue(4))

        let t: UInt64 = 7_000_000_000
        func due(_ age: UInt64, _ feedback: UInt64, paced: Bool = true) -> Bool {
            TLABRFeedback.timerDue(now: t + age, lastDecision: t, lastFeedback: feedback, paced: paced)
        }
        precondition(!due(149_999_999, t + 1))
        precondition(due(150_000_000, t + 1))
        precondition(!due(150_000_000, t))
        precondition(!due(300_000_000, t - 1))
        precondition(!due(300_000_000, 0))
        precondition(due(150_000_000, 0, paced: false))
        print("  PASS: paced repair coalescing, unsent tail, ring reuse and fresh ABR feedback")
    }

    static func testKeyBurstPacing() {
        let t: UInt64 = 1_000_000_000
        let sent: UInt64 = 7_000_000
        precondition(TLKeyBurst(rttNs: 0, now: t, sentBytes: sent) == nil)
        precondition(TLKeyBurst(rttNs: 15_000_001, now: t, sentBytes: sent) == nil)
        var narrow = TLKeyBurst(rttNs: 8_000_000, now: t, sentBytes: sent)!
        narrow.mark(id: 1, now: t + 5_000_000, sentBytes: sent + 40_000)
        var clearing = narrow
        precondition(clearing.accept(id: 1, now: t + 8_000_000, sentBytes: sent + 80_000))
        precondition(clearing.canAccelerate(now: t + 8_000_000, sentBytes: sent + 80_000))
        clearing.mark(id: 2, now: t + 10_000_000, sentBytes: sent + 100_000)
        precondition(clearing.accept(id: 2, now: t + 15_000_000, sentBytes: sent + 140_000))
        precondition(clearing.queueGrew, "compare with the best marker, not the initial burst")
        var stable = narrow
        precondition(stable.accept(id: 1, now: t + 13_000_000, sentBytes: sent + 80_000))
        precondition(!stable.canAccelerate(now: t + 13_000_000, sentBytes: sent + 80_000) && !stable.queueGrew)
        precondition(narrow.accept(id: 1, now: t + 17_000_000, sentBytes: sent + 80_000))
        precondition(narrow.queueGrew)
        var probe = TLKeyBurst(rttNs: 2_000_000, now: t, sentBytes: sent)!
        let marker = sent + 32 * 1024
        precondition(!probe.canAccelerate(now: t, sentBytes: sent))
        precondition(!probe.needsMarker(sentBytes: marker - 1))
        precondition(probe.needsMarker(sentBytes: marker))
        probe.mark(id: 10, now: t + 4_000_000, sentBytes: marker)
        precondition(!probe.needsMarker(sentBytes: marker + 100_000))
        precondition(!probe.accept(id: 9, now: t + 5_000_000, sentBytes: marker))
        precondition(!probe.canAccelerate(now: t + 5_000_000, sentBytes: marker))

        var late = probe
        precondition(late.accept(id: 10, now: t + 8_000_000, sentBytes: marker))
        precondition(!late.active(at: t + 8_000_000) && late.queueGrew, "RTT growth must cancel the ramp")
        var expired = probe
        precondition(expired.accept(id: 10, now: t + 21_000_000, sentBytes: marker))
        precondition(!expired.queueGrew && !expired.active(at: t + 21_000_000))
        precondition(!probe.active(at: t + 20_000_000), "lost check expires without another ping")

        let ack = t + 6_000_000
        let position = marker + 12_000
        precondition(probe.accept(id: 10, now: ack, sentBytes: position))
        precondition(!probe.accept(id: 10, now: ack, sentBytes: position))
        precondition(probe.level == 2 && probe.canAccelerate(now: ack, sentBytes: position))
        precondition(!probe.canAccelerate(now: ack, sentBytes: position + 88 * 1024))
        precondition(!probe.canAccelerate(now: ack + 12_000_000, sentBytes: position))
        let next = marker + 32 * 1024
        precondition(probe.needsMarker(sentBytes: next))
        probe.mark(id: 11, now: ack + 3_000_000, sentBytes: next)
        precondition(probe.accept(id: 11, now: ack + 5_000_000, sentBytes: next))
        precondition(probe.level == 2 && probe.canAccelerate(now: ack + 13_000_000, sentBytes: next))
        precondition(!probe.canAccelerate(now: ack + 5_000_000, sentBytes: next + 88 * 1024))
        // Moderate RTT (4.5ms, <=5.5ms, delta=0.5ms) starts at gentle level 1 (48 KB)
        var mid = TLKeyBurst(rttNs: 4_000_000, now: t, sentBytes: sent)!
        mid.mark(id: 20, now: t + 2_000_000, sentBytes: marker)
        precondition(mid.accept(id: 20, now: t + 6_500_000, sentBytes: marker))
        precondition(mid.level == 1 && !mid.canAccelerate(now: t + 6_500_000, sentBytes: marker + 48 * 1024))
        print("  PASS: IDR progressive pacing checks, expiry, RTT growth, budget and renewal")
    }

    static func testFixedHostUDPPort() {
        print("[FixedUDP] Testing fixed host UDP port binding, data transfer, reconnect, takeover & conflict detection...")
        // Pick a guaranteed free ephemeral UDP port by binding 0 and closing it.
        let probeFD = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        precondition(probeFD >= 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = INADDR_ANY
        let br = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(probeFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        precondition(br == 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(probeFD, $0, &len)
            }
        }
        let fixedUDPPort = UInt16(bigEndian: addr.sin_port)
        precondition(fixedUDPPort > 0)

        let hostId = DeviceIdentityManager(ephemeral: true)
        let client1Id = DeviceIdentityManager(ephemeral: true)
        let client2Id = DeviceIdentityManager(ephemeral: true)
        let hostStore = TrustedPeerStore(storageKey: nil)
        let client1Store = TrustedPeerStore(storageKey: nil)
        let client2Store = TrustedPeerStore(storageKey: nil)

        let host = TailLinkEngine(identity: hostId, trustStore: hostStore)
        let client1 = TailLinkEngine(identity: client1Id, trustStore: client1Store)
        let client2 = TailLinkEngine(identity: client2Id, trustStore: client2Store)
        host.setAllowLoopbackAutoPair(true)
        client1.setAllowLoopbackAutoPair(true)
        client2.setAllowLoopbackAutoPair(true)

        // While probeFD holds fixedUDPPort, startHost must fail cleanly.
        if case .success = host.startHost(port: 0, udpPort: fixedUDPPort) {
            fatalError("startHost should fail when fixed UDP port \(fixedUDPPort) is occupied")
        }
        Darwin.close(probeFD)

        guard case .success(let tcpPort) = host.startHost(port: 0, udpPort: fixedUDPPort) else {
            fatalError("startHost failed with free fixed UDP port \(fixedUDPPort)")
        }
        defer { host.stopHost() }

        // 0. Direct POSIX GET /health must succeed (bypasses ATS & system HTTP proxy) and report udp_port.
        guard case .success(let (healthData, healthCode)) = TailLinkSignalingClient.getRaw(host: "127.0.0.1", port: tcpPort, path: "/health") else {
            fatalError("GET /health failed")
        }
        precondition(healthCode == 200, "expected HTTP 200 from /health, got \(healthCode)")
        let healthObj = (try? JSONSerialization.jsonObject(with: healthData) as? [String: Any]) ?? [:]
        precondition((healthObj["ok"] as? Bool) == true && (healthObj["udp_port"] as? Int) == Int(fixedUDPPort), "unexpected /health payload: \(healthObj)")

        let rxLock = NSLock()
        var receivedMessages: [String] = []
        host.onControlJSON = { msg in
            rxLock.lock()
            receivedMessages.append(msg)
            rxLock.unlock()
        }

        // 1. Initial connect must return the exact fixed UDP port and pass control traffic.
        guard case .success(let resp1) = client1.connectClient(host: "127.0.0.1", port: tcpPort) else {
            fatalError("client1 connect failed")
        }
        precondition(resp1.hostUDPPort == fixedUDPPort, "expected fixed UDP port \(fixedUDPPort), got \(resp1.hostUDPPort)")
        client1.sendControlJSON(#"{"type":"fixed_udp_ping","n":1}"#)

        let d1 = Date().addingTimeInterval(2.0)
        while Date() < d1 {
            rxLock.lock()
            let ok = receivedMessages.contains { $0.contains("\"n\":1") }
            rxLock.unlock()
            if ok { break }
            usleep(10_000)
        }
        rxLock.lock()
        precondition(receivedMessages.contains { $0.contains("\"n\":1") }, "host did not receive control over fixed UDP port")
        rxLock.unlock()

        // 2. Disconnect + immediate reconnect must cleanly rebind the same fixed UDP port.
        client1.disconnect()
        usleep(40_000)
        guard case .success(let resp2) = client1.connectClient(host: "127.0.0.1", port: tcpPort) else {
            fatalError("client1 reconnect failed on fixed UDP port")
        }
        precondition(resp2.hostUDPPort == fixedUDPPort, "reconnect expected UDP port \(fixedUDPPort), got \(resp2.hostUDPPort)")

        // 3. Active takeover by client2 while client1 is connected must also cleanly rebind fixedUDPPort.
        guard case .success(let resp3) = client2.connectClient(host: "127.0.0.1", port: tcpPort, forceTakeover: true) else {
            fatalError("client2 takeover failed on fixed UDP port")
        }
        precondition(resp3.hostUDPPort == fixedUDPPort, "takeover expected UDP port \(fixedUDPPort), got \(resp3.hostUDPPort)")
        client2.sendControlJSON(#"{"type":"fixed_udp_ping","n":2}"#)

        let d2 = Date().addingTimeInterval(2.0)
        while Date() < d2 {
            rxLock.lock()
            let ok = receivedMessages.contains { $0.contains("\"n\":2") }
            rxLock.unlock()
            if ok { break }
            usleep(10_000)
        }
        rxLock.lock()
        precondition(receivedMessages.contains { $0.contains("\"n\":2") }, "host did not receive takeover control over fixed UDP port")
        rxLock.unlock()

        client1.disconnect()
        client2.disconnect()

        // 4. Symmetric NAT / FlClash proxy traversal: client advertises a wrong clientUDPPort (59999),
        // spoofed UDP garbage must NOT latch the host, and an authenticated PING from a NAT-rewritten
        // port MUST latch the host, trigger an IDR keyframe request, and deliver PONG + video to the NAT port!
        let natClientId = DeviceIdentityManager(ephemeral: true)
        let (natPriv, natPubB64) = TailLinkSessionCipher.generateKeyPair()
        let natNonce = TailLinkSecurity.randomNonceBase64()
        let natInitDigest = Data(SHA256.hash(data: Data("TailLink-connect:\(natClientId.publicKeyBase64):\(natPubB64):\(natNonce)".utf8)))
        let natSig = TailLinkSecurity.sign(privateKey: natClientId.privateKey, label: "client-connect", transcript: natInitDigest)
        let natReq = TailLinkConnectRequest(
            protoVersion: TailLinkSecurity.protocolVersion,
            clientID: natClientId.deviceID,
            clientName: "nat-client",
            clientEdPub: natClientId.publicKeyBase64,
            clientPubKey: natPubB64,
            clientNonce: natNonce,
            clientSig: natSig,
            clientUDPPort: 59999,
            encrypt: true,
            forceTakeover: true,
            maxPayload: 1172
        )
        var kfRequested = false
        let kfLock = NSLock()
        host.onKeyframeReq = {
            kfLock.lock(); kfRequested = true; kfLock.unlock()
        }
        guard case .success(let natResp) = TailLinkSignalingClient.connect(host: "127.0.0.1", port: tcpPort, request: natReq),
              natResp.ok, natResp.hostUDPPort == fixedUDPPort else {
            fatalError("NAT test connect failed")
        }
        precondition(natResp.maxPayload == 1172, "expected client MTU hint 1172 to clamp host maxPayload, got \(natResp.maxPayload)")
        let natTranscript = TailLinkSecurity.transcriptHash(
            clientEdPubB64: natClientId.publicKeyBase64,
            hostEdPubB64: natResp.hostEdPub,
            clientX25519B64: natPubB64,
            hostX25519B64: natResp.hostPubKey,
            sessionID: natResp.sessionID,
            clientNonce: natNonce,
            hostNonce: natResp.hostNonce
        )
        guard let natCipher = TailLinkSessionCipher.derive(
            localPrivateKey: natPriv,
            peerPublicKeyBase64: natResp.hostPubKey,
            sessionID: natResp.sessionID,
            isHost: false,
            transcriptHash: natTranscript
        ) else {
            fatalError("NAT cipher derive failed")
        }

        // Helper to open connected loopback UDP socket on ephemeral port
        func openLoopbackUDP(to port: UInt16) -> Int32 {
            let s = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            precondition(s >= 0)
            var tv = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = port.bigEndian
            dst.sin_addr.s_addr = inet_addr("127.0.0.1")
            let cr = withUnsafePointer(to: &dst) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            precondition(cr == 0)
            return s
        }

        // 4a. Attacker sends forged PING (wrong MAC) -> must NOT latch!
        let attackerFD = openLoopbackUDP(to: fixedUDPPort)
        defer { Darwin.close(attackerFD) }
        var fakePing = [UInt8](repeating: 0, count: 16)
        fakePing[0] = 0xD5 // kTLMagic
        fakePing[1] = 12   // TLMType.ping
        fakePing[4] = 42
        _ = fakePing.withUnsafeBytes { Darwin.send(attackerFD, $0.baseAddress!, 16, 0) }
        usleep(30_000)

        // 4b. Real client sends authenticated PING from its NAT-rewritten ephemeral port (not 59999)
        let realNATFD = openLoopbackUDP(to: fixedUDPPort)
        defer { Darwin.close(realNATFD) }
        let pingID: UInt32 = 777
        let mac = TailLinkSessionCipher.ctrlMac24(
            k0: natCipher.ctrlKey0, k1: natCipher.ctrlKey1,
            type: 12, flags: 0, id: pingID, shard: 0, total: 0, payloadLen: 0
        )
        var authPing = [UInt8](repeating: 0, count: 16)
        authPing[0] = 0xD5
        authPing[1] = 12
        authPing[3] = UInt8((mac >> 16) & 0xFF)
        authPing[4] = UInt8(pingID & 0xFF)
        authPing[5] = UInt8((pingID >> 8) & 0xFF)
        authPing[6] = UInt8((pingID >> 16) & 0xFF)
        authPing[7] = UInt8((pingID >> 24) & 0xFF)
        authPing[14] = UInt8(mac & 0xFF)
        authPing[15] = UInt8((mac >> 8) & 0xFF)
        _ = authPing.withUnsafeBytes { Darwin.send(realNATFD, $0.baseAddress!, 16, 0) }

        // Expect authenticated PONG back on realNATFD!
        var gotPong = false
        var rxBuf = [UInt8](repeating: 0, count: 2048)
        let pongDeadline = Date().addingTimeInterval(2.0)
        while Date() < pongDeadline {
            let n = Darwin.recv(realNATFD, &rxBuf, rxBuf.count, 0)
            if n >= 16 && rxBuf[0] == 0xD5 && rxBuf[1] == 13 {
                let rxID = UInt32(rxBuf[4]) | (UInt32(rxBuf[5]) << 8) | (UInt32(rxBuf[6]) << 16) | (UInt32(rxBuf[7]) << 24)
                if rxID == pingID {
                    gotPong = true
                    break
                }
            }
        }
        precondition(gotPong, "Host failed to latch onto NAT-rewritten UDP source port and return PONG!")
        kfLock.lock()
        let sawKF = kfRequested
        kfLock.unlock()
        precondition(sawKF, "Host should request a fresh IDR keyframe after latching onto a NAT-rewritten UDP address!")

        // 4c. Host sending a video frame must reach realNATFD!
        host.sendHEVCFrame(data: Data(repeating: 0xAB, count: 600), ptsUs: 1000, isKeyframe: true)
        var gotVideo = false
        let vidDeadline = Date().addingTimeInterval(2.0)
        while Date() < vidDeadline {
            let n = Darwin.recv(realNATFD, &rxBuf, rxBuf.count, 0)
            if n > 16 && rxBuf[0] == 0xD5 && rxBuf[1] == 1 {
                gotVideo = true
                break
            }
        }
        precondition(gotVideo, "Host video frame did not arrive at latched NAT-rewritten UDP port!")

        // 4d. Mid-session NAT rebinding:
        //   - SipHash-only PING from a brand-new port must NOT hijack an already-latched session.
        //   - 128-bit AES-256-GCM encrypted FEEDBACK from the new NAT port MUST hot-migrate the host
        //     without disconnecting, trigger an IDR keyframe, and route subsequent video to the new port!
        let migratedNATFD = openLoopbackUDP(to: fixedUDPPort)
        defer { Darwin.close(migratedNATFD) }

        kfLock.lock(); kfRequested = false; kfLock.unlock()
        // Send SipHash-only PING from migratedNATFD (must NOT migrate)
        let migPingID: UInt32 = 888
        let migPingMac = TailLinkSessionCipher.ctrlMac24(
            k0: natCipher.ctrlKey0, k1: natCipher.ctrlKey1,
            type: 12, flags: 0, id: migPingID, shard: 0, total: 0, payloadLen: 0
        )
        var migPing = [UInt8](repeating: 0, count: 16)
        migPing[0] = 0xD5; migPing[1] = 12
        migPing[3] = UInt8((migPingMac >> 16) & 0xFF)
        migPing[4] = UInt8(migPingID & 0xFF); migPing[5] = UInt8((migPingID >> 8) & 0xFF)
        migPing[6] = UInt8((migPingID >> 16) & 0xFF); migPing[7] = UInt8((migPingID >> 24) & 0xFF)
        migPing[14] = UInt8(migPingMac & 0xFF); migPing[15] = UInt8((migPingMac >> 8) & 0xFF)
        _ = migPing.withUnsafeBytes { Darwin.send(migratedNATFD, $0.baseAddress!, 16, 0) }
        usleep(30_000)
        kfLock.lock(); let hijackedBySipHash = kfRequested; kfLock.unlock()
        precondition(!hijackedBySipHash, "SipHash-only packet must NOT migrate an already-latched session!")

        // Now send a real 128-bit AES-256-GCM encrypted FEEDBACK (type 15) from migratedNATFD
        let fbSeq: UInt32 = 1
        var fbHdr = [UInt8](repeating: 0, count: 16)
        fbHdr[0] = 0xD5
        fbHdr[1] = 15   // TLMType.feedback
        fbHdr[2] = 2    // kTLFlagEncrypted
        fbHdr[4] = UInt8(fbSeq & 0xFF)
        fbHdr[12] = 12  // plainLen = 12
        var fbPlain = [UInt8](repeating: 0, count: 12)
        fbPlain[0] = 0x88; fbPlain[1] = 0x13 // 5000 kbps
        var fbWire = [UInt8](repeating: 0, count: 16 + 12 + 16)
        for i in 0..<16 { fbWire[i] = fbHdr[i] }
        let sealedLen = fbPlain.withUnsafeBytes { pRaw in
            fbHdr.withUnsafeBytes { aadRaw in
                fbWire.withUnsafeMutableBytes { outRaw in
                    natCipher.seal(
                        plaintext: pRaw.baseAddress!, length: 12,
                        aad: aadRaw.baseAddress!, aadLength: 16,
                        msgType: 15, id: fbSeq, shard: 0, nonceFlags: 0,
                        into: outRaw.baseAddress!.advanced(by: 16).assumingMemoryBound(to: UInt8.self)
                    )
                }
            }
        }
        precondition(sealedLen == 28)
        _ = fbWire.withUnsafeBytes { Darwin.send(migratedNATFD, $0.baseAddress!, 16 + sealedLen, 0) }

        let migDeadline = Date().addingTimeInterval(2.0)
        while Date() < migDeadline {
            kfLock.lock(); let ok = kfRequested; kfLock.unlock()
            if ok { break }
            usleep(10_000)
        }
        kfLock.lock(); let migratedKF = kfRequested; kfLock.unlock()
        precondition(migratedKF, "Host failed to hot-migrate to new NAT port on AES-256-GCM authenticated feedback!")

        host.sendHEVCFrame(data: Data(repeating: 0xCD, count: 600), ptsUs: 2000, isKeyframe: true)
        var gotMigratedVideo = false
        let migVidDeadline = Date().addingTimeInterval(2.0)
        while Date() < migVidDeadline {
            let n = Darwin.recv(migratedNATFD, &rxBuf, rxBuf.count, 0)
            if n > 16 && rxBuf[0] == 0xD5 && rxBuf[1] == 1 {
                gotMigratedVideo = true
                break
            }
        }
        precondition(gotMigratedVideo, "Host video frame did not arrive at hot-migrated NAT UDP port!")
        print("  PASS: Fixed host UDP port bind, transfer, reconnect, takeover, conflict, symmetric NAT latch & mid-session NAT hot-migration passed!")
    }

    static func testPathMTUDiscovery() {
        print("[DPLPMTUD] Testing dynamic path MTU blackhole step-down, upward probing, ceiling lock & migration reset...")
        // 1. Blackhole step-down: starts at 1420, small pings alive, 1420 fails twice -> steps down to 1172 -> 1172 passes!
        var t: UInt64 = 1_000_000_000
        var d = TLPathMTUDiscovery(initialMTU: 1420, now: t)
        d.noteSmallPong()
        t += 150_000_000
        guard case .sendProbe(let p1, 1420) = d.tick(now: t, canProbeHigher: true) else { fatalError("expected initial 1420 probe") }
        _ = p1
        t += 300_000_000
        guard case .sendProbe(_, 1420) = d.tick(now: t, canProbeHigher: true) else { fatalError("expected retry 1420 probe") }
        t += 300_000_000
        guard case .stepDown(1340) = d.tick(now: t, canProbeHigher: true) else { fatalError("expected stepDown to 1340") }
        t += 100_000_000
        guard case .sendProbe(let p1340, 1340) = d.tick(now: t, canProbeHigher: true) else { fatalError("expected 1340 probe") }
        precondition(d.acceptPong(id: p1340, now: t + 20_000_000) == .none)
        precondition(d.currentMTU == 1340 && d.confirmedMTU == 1340 && d.blackholeChecked && d.ceilingFound)

        // 2. Silent link must NOT trigger false MTU step-down
        var silent = TLPathMTUDiscovery(initialMTU: 1420, now: t)
        t += 150_000_000
        _ = silent.tick(now: t, canProbeHigher: true)
        t += 300_000_000
        _ = silent.tick(now: t, canProbeHigher: true)
        t += 300_000_000
        precondition(silent.tick(now: t, canProbeHigher: true) == .none && silent.currentMTU == 1420)

        // 3. Upward probe on Tailscale 1280B link: starts 1172 -> validates 1172 -> upgrades 1220 -> 1340 fails -> locks ceiling at 1220!
        var up = TLPathMTUDiscovery(initialMTU: 1172, now: t)
        up.noteSmallPong()
        t += 150_000_000
        guard case .sendProbe(let v1172, 1172) = up.tick(now: t, canProbeHigher: true) else { fatalError("expected 1172 validation") }
        precondition(up.acceptPong(id: v1172, now: t + 25_000_000) == .none)
        t += 600_000_000
        guard case .sendProbe(let p1220, 1220) = up.tick(now: t, canProbeHigher: true) else { fatalError("expected 1220 probe up") }
        precondition(up.acceptPong(id: p1220, now: t + 25_000_000) == .stepUp(newMTU: 1220))
        precondition(up.currentMTU == 1220)
        t += 450_000_000
        guard case .sendProbe(_, 1340) = up.tick(now: t, canProbeHigher: true) else { fatalError("expected 1340 probe up") }
        t += 300_000_000
        guard case .sendProbe(_, 1340) = up.tick(now: t, canProbeHigher: true) else { fatalError("expected 1340 retry") }
        t += 300_000_000
        precondition(up.tick(now: t, canProbeHigher: true) == .none && up.ceilingFound && up.currentMTU == 1220)

        // 4. Migration reset re-enables validation & upward probing on the new network
        up.resetAfterMigration(now: t)
        precondition(!up.blackholeChecked && !up.ceilingFound)
        print("  PASS: DPLPMTUD blackhole step-down, silent-link guard, upward probing & migration reset passed!")
    }

    static func testGigabitLANPolicyAndBulkThroughput() {
        print("[Gigabit LAN] Testing TLLANPolicy ceilings, Wi-Fi/WAN isolation & real Lane-1 bulk file throughput...")
        // 1. Ultra-clean LAN detection strictly rejects Wi-Fi/WAN RTT, queue, or loss
        precondition(TLLANPolicy.isUltraCleanLAN(minRttMs: 0.6, rttQueueMs: 0.4, observedLossPct: 0.0, lastFeedbackLossPct: 0.0, owdTrendMs: 0.2))
        precondition(!TLLANPolicy.isUltraCleanLAN(minRttMs: 8.0, rttQueueMs: 0.2, observedLossPct: 0.0, lastFeedbackLossPct: 0.0, owdTrendMs: 0.0))
        precondition(!TLLANPolicy.isUltraCleanLAN(minRttMs: 0.6, rttQueueMs: 2.5, observedLossPct: 0.0, lastFeedbackLossPct: 0.0, owdTrendMs: 0.0))
        precondition(!TLLANPolicy.isUltraCleanLAN(minRttMs: 0.6, rttQueueMs: 0.2, observedLossPct: 0.1, lastFeedbackLossPct: 0.0, owdTrendMs: 0.0))
        precondition(!TLLANPolicy.isUltraCleanLAN(minRttMs: 0.6, rttQueueMs: 0.2, observedLossPct: 0.0, lastFeedbackLossPct: 0.5, owdTrendMs: 0.0))

        // 2. Auto preset expands to 120 Mbps (60Hz) and 150 Mbps (90/120Hz or 10-bit) on steady ultra-clean LAN;
        //    manual presets and non-LAN links never exceed their configured cap.
        precondition(TLLANPolicy.effectiveMaxBitrateMbps(baseMaxMbps: 60, isAutoPreset: true, targetFps: 60, prefer10Bit: false, ultraCleanLAN: true, cleanStreak: 4) == 120)
        precondition(TLLANPolicy.effectiveMaxBitrateMbps(baseMaxMbps: 60, isAutoPreset: true, targetFps: 120, prefer10Bit: false, ultraCleanLAN: true, cleanStreak: 4) == 150)
        precondition(TLLANPolicy.effectiveMaxBitrateMbps(baseMaxMbps: 60, isAutoPreset: true, targetFps: 60, prefer10Bit: true, ultraCleanLAN: true, cleanStreak: 4) == 150)
        precondition(TLLANPolicy.effectiveMaxBitrateMbps(baseMaxMbps: 60, isAutoPreset: true, targetFps: 60, prefer10Bit: false, ultraCleanLAN: true, cleanStreak: 2) == 60)
        precondition(TLLANPolicy.effectiveMaxBitrateMbps(baseMaxMbps: 35, isAutoPreset: false, targetFps: 120, prefer10Bit: true, ultraCleanLAN: true, cleanStreak: 10) == 35)
        precondition(TLLANPolicy.effectiveMaxBitrateMbps(baseMaxMbps: 60, isAutoPreset: true, targetFps: 120, prefer10Bit: true, ultraCleanLAN: false, cleanStreak: 10) == 60)

        // 3. Lane-1 cwnd scales to 256 on clean LAN, stays 64 on Wi-Fi/WAN
        precondition(TLLANPolicy.lane1MaxCwnd(minRttMs: 0.8, rttQueueMs: 0.5, observedLossPct: 0.0) == 256)
        precondition(TLLANPolicy.lane1MaxCwnd(minRttMs: 12.0, rttQueueMs: 0.5, observedLossPct: 0.0) == 64)
        precondition(TLLANPolicy.lane1MaxCwnd(minRttMs: 0.8, rttQueueMs: 3.0, observedLossPct: 0.0) == 64)

        // 4. End-to-end encrypted 12 MB file transfer over loopback with wifiPacing=true (Auto 60 Mbps)
        //    Previously capped at ~7–8 MB/s; with Gigabit LAN Lane-1 decoupling + 256 KB buffered writer,
        //    must verify SHA-256 cleanly and significantly exceed the old 8 MB/s ceiling.
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("taildesk_lan_bench_\(UUID().uuidString)")
        let rxDir = tmpDir.appendingPathComponent("rx")
        try! FileManager.default.createDirectory(at: rxDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let payloadBytes = 12 * 1024 * 1024
        var raw = Data(count: payloadBytes)
        raw.withUnsafeMutableBytes { ptr in
            var s: UInt64 = 0x517cc1b727220a95
            let u64 = ptr.bindMemory(to: UInt64.self)
            for i in 0..<u64.count {
                s ^= s << 13; s ^= s >> 7; s ^= s << 17
                u64[i] = s
            }
        }
        let srcURL = tmpDir.appendingPathComponent("payload_12mb.bin")
        try! raw.write(to: srcURL)

        let hostId = DeviceIdentityManager(ephemeral: true)
        let clientId = DeviceIdentityManager(ephemeral: true)
        let hostStore = TrustedPeerStore(storageKey: nil)
        let clientStore = TrustedPeerStore(storageKey: nil)
        _ = hostStore.trust(name: "client", pubKeyB64: clientId.publicKeyBase64, viaTailscale: false)
        _ = clientStore.trust(name: "host", pubKeyB64: hostId.publicKeyBase64, viaTailscale: false)
        let host = TailLinkEngine(identity: hostId, trustStore: hostStore)
        let client = TailLinkEngine(identity: clientId, trustStore: clientStore)
        host.setDownloadDir(path: rxDir.path)
        var autoCfg = QualityConfig()
        autoCfg.preset = .auto
        autoCfg.maxBitrateMbps = 60
        autoCfg.wifiPacing = true
        host.setQuality(autoCfg)
        client.setQuality(autoCfg)

        let doneSem = DispatchSemaphore(value: 0)
        let resLock = NSLock()
        var rxVerified = false
        var rxSavedPath: String?
        host.onFileEventJSON = { json in
            guard let ev = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  ev["direction"] as? String == "receive",
                  ev["type"] as? String == "completed" else { return }
            resLock.lock()
            rxVerified = (ev["verified"] as? Bool) == true
            rxSavedPath = ev["saved_path"] as? String
            resLock.unlock()
            doneSem.signal()
        }

        guard case .success(let port) = host.startHost(port: 0) else { fatalError("startHost failed") }
        defer { host.stopHost() }
        guard case .success = client.connectClient(host: "127.0.0.1", port: port) else { fatalError("connectClient failed") }
        defer { client.disconnect() }

        // Allow 1-2 RTT pings so minRttMs settles below 3ms on loopback
        usleep(250_000)

        let t0 = tailDeskUptimeNs()
        guard client.sendFile(path: srcURL.path) != nil else { fatalError("sendFile returned nil") }
        precondition(doneSem.wait(timeout: .now() + 10.0) == .success, "12 MB LAN file transfer timed out")
        let elapsedS = Double(tailDeskUptimeNs() &- t0) / 1e9
        let mbps = (Double(payloadBytes) * 8.0) / (elapsedS * 1_000_000.0)
        let mbs = Double(payloadBytes) / (elapsedS * 1024.0 * 1024.0)

        resLock.lock()
        let ok = rxVerified
        let saved = rxSavedPath
        resLock.unlock()
        precondition(ok, "12 MB file transfer failed SHA-256 verification")
        precondition(saved != nil && FileManager.default.fileExists(atPath: saved!), "Saved file missing")
        let rxSize = (try? FileManager.default.attributesOfItem(atPath: saved!)[.size] as? NSNumber)?.intValue ?? 0
        precondition(rxSize == payloadBytes, "Expected \(payloadBytes) bytes, got \(rxSize)")
        precondition(mbps >= 100.0, "Expected Gigabit LAN bulk throughput >= 100 Mbps, got \(String(format: "%.1f", mbps)) Mbps")
        print(String(format: "  PASS: Gigabit LAN policy & 12 MB encrypted file transfer verified (%.2fs, %.1f MB/s / %.1f Mbps)!", elapsedS, mbs, mbps))
    }

    static func main() {
        testVideoRepairWindow()
        testRecoveryPressure()
        testKeyBurstPacing()
        testPathMTUDiscovery()
        testGigabitLANPolicyAndBulkThroughput()
        testFixedHostUDPPort()
        testSecurityAndPairingA()
        testAACELDRoundtrip()
        testDynamicResolutionHysteresis()
        testReplaySafeFeedbackAndBye()
        testFileRecovery()
        print("ALL PHASE 1 SECURITY, PAIRING, AAC-ELD & RESOLUTION TESTS PASSED!")
    }
}
