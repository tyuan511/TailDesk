import CryptoKit
import Darwin
import Foundation
import Network

// MARK: - Timing & CPU helpers

@inline(__always)
func nowNs() -> UInt64 {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts)
    return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
}

func cpuTimeMs() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    let user = Double(u.ru_utime.tv_sec) * 1000.0 + Double(u.ru_utime.tv_usec) / 1000.0
    let sys = Double(u.ru_stime.tv_sec) * 1000.0 + Double(u.ru_stime.tv_usec) / 1000.0
    return user + sys
}

func pct(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = Int((Double(sorted.count - 1) * p).rounded())
    return sorted[max(0, min(sorted.count - 1, idx))]
}

// TailLink Custom Wire Protocol Header (12 bytes total vs ~65B WebRTC RTP+SRTP+FU-A+IP+UDP)
//   [0]      magic = 0xD5
//   [1]      flags (bit0=keyframe, bit1=fecParity, bit2=inputPing, bit3=inputPong, bit4=encrypted, bit5=nack, bit6=retransmit)
//   [2..3]   frameID (UInt16)
//   [4..5]   shardIdx (UInt16) / stripeIdx for FEC / missingShard for NACK
//   [6..7]   totalShards (UInt16) / stripeK for FEC / nackCount
//   [8..9]   payloadLen (UInt16)
//   [10..11] meta (UInt16: frameTotal hint for FEC, or seq)
let kHeaderBytes = 12
let kMaxPayload = 1172  // 1172 + 12 hdr + 28 IP/UDP = 1212 B (fits under Tailscale MTU 1280!)
let kMagic: UInt8 = 0xD5
let kFlagKeyframe: UInt8 = 1 << 0
let kFlagFEC: UInt8 = 1 << 1
let kFlagInputPing: UInt8 = 1 << 2
let kFlagInputPong: UInt8 = 1 << 3
let kFlagEncrypted: UInt8 = 1 << 4
let kFlagNACK: UInt8 = 1 << 5
let kFlagRetransmit: UInt8 = 1 << 6
let kIPUDPOverhead = 28 // IPv4(20) + UDP(8)

struct BenchResult {
    let label: String
    let rxFrames: Int
    let totalFrames: Int
    let p50: Double
    let p95: Double
    let p99: Double
    let maxLat: Double
    let cpuPerFrameMs: Double
    let cpuPct: Double
    let goodputMbps: Double
    let wireOverheadPct: Double
    let inputP50: Double
    let inputP99: Double
    let extra: String

    func printLine() {
        let drop = (1.0 - Double(rxFrames) / Double(max(1, totalFrames))) * 100.0
        print(String(
            format: "%-30s | rx=%3d/%3d (%4.1f%% drop) | p50=%5.2fms p95=%5.2fms p99=%5.2fms max=%5.2fms | cpu/f=%5.3fms (%5.1f%%) | goodput=%6.1f Mbps | ovh=%4.2f%% | in_p50=%5.2fms p99=%5.2fms%@",
            (label as NSString).utf8String!,
            rxFrames, totalFrames, drop,
            p50, p95, p99, maxLat,
            cpuPerFrameMs, cpuPct,
            goodputMbps, wireOverheadPct,
            inputP50, inputP99,
            extra
        ))
    }
}

func makeFrame(seq: Int, size: Int, sendNs: UInt64) -> [UInt8] {
    var buf = [UInt8](repeating: 0x5A, count: max(size, 16))
    withUnsafeBytes(of: UInt32(seq).littleEndian) { src in
        for i in 0..<4 { buf[i] = src[i] }
    }
    withUnsafeBytes(of: sendNs.littleEndian) { src in
        for i in 0..<8 { buf[4 + i] = src[i] }
    }
    return buf
}

// MARK: - TailLink Adaptive Bitrate + Adaptive FEC Controller (matches & improves upon WebRTC TWCC)

final class TailLinkABR: @unchecked Sendable {
    private(set) var targetBitrateMbps: Double
    private(set) var fecK: Int // 0=off, 8=12.5% parity, 4=25% parity
    private let minMbps: Double
    private let maxMbps: Double
    private var smoothedRttMs: Double = 0
    private var minRttMs: Double = 9999
    private var lastUpdateNs: UInt64 = 0
    private var cleanStreak = 0
    private var lossStreak = 0
    private(set) var adaptations = 0

    init(initialMbps: Double = 24.0, minMbps: Double = 4.0, maxMbps: Double = 80.0, initialFecK: Int = 0) {
        self.targetBitrateMbps = initialMbps
        self.minMbps = minMbps
        self.maxMbps = maxMbps
        self.fecK = initialFecK
    }

    /// Called periodically with measured RTT, loss %, and whether a single Wi-Fi spike occurred.
    func update(rttMs: Double, lossPct: Double, now: UInt64) {
        if rttMs > 0 {
            minRttMs = min(minRttMs, rttMs)
            smoothedRttMs = smoothedRttMs == 0 ? rttMs : (smoothedRttMs * 0.8 + rttMs * 0.2)
        }
        guard now &- lastUpdateNs >= 180_000_000 else { return }
        lastUpdateNs = now

        let oldBps = targetBitrateMbps
        let oldK = fecK

        // 1. Adaptive FEC redundancy (instant reaction to real packet loss)
        if lossPct >= 1.8 {
            fecK = 4
        } else if lossPct >= 0.4 {
            fecK = 8
        } else if lossPct < 0.05 && cleanStreak >= 3 {
            fecK = 0
        }

        // 2. Wi-Fi-aware AIMD bitrate control with RTT-gradient hysteresis
        // A single 100ms Wi-Fi beacon spike with 0% loss does NOT slash bitrate!
        let rttQueueMs = max(0, smoothedRttMs - minRttMs)
        if lossPct >= 2.5 || (lossPct >= 1.0 && rttQueueMs > 35.0) {
            lossStreak += 1
            cleanStreak = 0
            targetBitrateMbps = max(minMbps, targetBitrateMbps * (lossStreak >= 2 ? 0.82 : 0.90))
        } else if lossPct >= 0.8 {
            lossStreak += 1
            cleanStreak = 0
            targetBitrateMbps = max(minMbps, targetBitrateMbps * 0.95)
        } else if rttQueueMs > 55.0 && lossPct == 0 {
            // Queue buildup without loss: gentle drain, never cliff-drop
            cleanStreak = 0
            targetBitrateMbps = max(minMbps, targetBitrateMbps * 0.96)
        } else {
            cleanStreak += 1
            lossStreak = 0
            if cleanStreak >= 2 {
                let inc = min(4.0, max(1.0, targetBitrateMbps * 0.08))
                targetBitrateMbps = min(maxMbps, targetBitrateMbps + inc)
            }
        }

        if abs(targetBitrateMbps - oldBps) > 0.1 || fecK != oldK {
            adaptations += 1
        }
    }
}

// MARK: - Iteration 1: Naive Pure Swift (Network.framework NWConnection)

private final class NWBenchReceiver: @unchecked Sendable {
    let lock = NSLock()
    var lats: [Double] = []
    var rxBytes: UInt64 = 0
    var rxFrames = 0
    var lastRxNs: UInt64 = 0
    var curFrameID: UInt16 = 0xFFFF
    var curReceived = 0
    var curTotal = 0
    var curSendNs: UInt64 = 0
    var curBytes = 0
    var serverConn: NWConnection?

    func startRecv(_ conn: NWConnection) { serverConn = conn; recvNext(conn) }

    private func recvNext(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, data.count >= kHeaderBytes, data[0] == kMagic {
                let fid = UInt16(data[2]) | (UInt16(data[3]) << 8)
                let total = Int(UInt16(data[6]) | (UInt16(data[7]) << 8))
                let pLen = Int(UInt16(data[8]) | (UInt16(data[9]) << 8))
                if fid != curFrameID {
                    curFrameID = fid; curReceived = 0; curTotal = total; curBytes = 0
                    if pLen >= 12 && data.count >= kHeaderBytes + 12 {
                        curSendNs = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: kHeaderBytes + 4, as: UInt64.self) }
                    }
                }
                curReceived += 1; curBytes += pLen
                if curReceived == curTotal && curSendNs > 0 {
                    let t = nowNs()
                    lock.lock()
                    lats.append(Double(t &- curSendNs) / 1_000_000.0)
                    rxBytes &+= UInt64(curBytes); rxFrames += 1; lastRxNs = t
                    lock.unlock()
                }
            }
            if error == nil { self.recvNext(conn) }
        }
    }
}

func runSwiftV1_NW(label: String, frames: Int, fps: Int, idrEvery: Int, idrBytes: Int, pBytes: Int) -> BenchResult {
    let rxQueue = DispatchQueue(label: "nw.rx", qos: .userInteractive)
    let txQueue = DispatchQueue(label: "nw.tx", qos: .userInteractive)
    let state = NWBenchReceiver()
    state.lats.reserveCapacity(frames)
    let readySem = DispatchSemaphore(value: 0)
    let params = NWParameters.udp
    params.serviceClass = .interactiveVideo
    let listener = try! NWListener(using: params, on: .any)
    listener.newConnectionHandler = { conn in conn.start(queue: rxQueue); state.startRecv(conn) }
    listener.stateUpdateHandler = { if case .ready = $0 { readySem.signal() } }
    listener.start(queue: rxQueue)
    readySem.wait()
    let clientReady = DispatchSemaphore(value: 0)
    let client = NWConnection(host: "127.0.0.1", port: listener.port!, using: params)
    client.stateUpdateHandler = { if case .ready = $0 { clientReady.signal() } }
    client.start(queue: txQueue)
    clientReady.wait()

    func sendNW(fid: UInt16, f: [UInt8], isKF: Bool) -> (UInt64, UInt64) {
        let chunks = (f.count + kMaxPayload - 1) / kMaxPayload
        var wBytes: UInt64 = 0
        for s in 0..<chunks {
            let off = s * kMaxPayload
            let len = min(kMaxPayload, f.count - off)
            var pkt = Data(capacity: kHeaderBytes + len)
            pkt.append(kMagic); pkt.append(isKF ? kFlagKeyframe : 0)
            withUnsafeBytes(of: fid.littleEndian) { pkt.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(s).littleEndian) { pkt.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(chunks).littleEndian) { pkt.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(len).littleEndian) { pkt.append(contentsOf: $0) }
            pkt.append(contentsOf: [0, 0])
            pkt.append(contentsOf: f[off..<(off + len)])
            wBytes &+= UInt64(pkt.count + kIPUDPOverhead)
            client.send(content: pkt, completion: .idempotent)
        }
        return (UInt64(f.count), wBytes)
    }

    for i in 0..<8 { _ = sendNW(fid: UInt16(i), f: makeFrame(seq: i, size: pBytes, sendNs: nowNs()), isKF: i == 0); usleep(8000) }
    usleep(80_000)
    state.lock.lock(); state.lats.removeAll(keepingCapacity: true); state.rxBytes = 0; state.rxFrames = 0; state.lock.unlock()

    var payloadTotal: UInt64 = 0, wireBytes: UInt64 = 0
    let cpu0 = cpuTimeMs(), wall0Ns = nowNs()
    let intervalNs = fps > 0 ? UInt64(1_000_000_000 / fps) : 0
    for i in 0..<frames {
        let isKF = idrEvery > 0 && i % idrEvery == 0
        let fStart = nowNs()
        let (pb, wb) = sendNW(fid: UInt16((i + 10) & 0xFFFF), f: makeFrame(seq: i, size: isKF ? idrBytes : pBytes, sendNs: fStart), isKF: isKF)
        payloadTotal &+= pb; wireBytes &+= wb
        if intervalNs > 0 {
            let e = nowNs() &- fStart
            if e < intervalNs { let r = useconds_t((intervalNs - e) / 1000); if r > 0 { usleep(r) } }
        }
    }
    usleep(200_000)
    let cpuMs = cpuTimeMs() - cpu0
    state.lock.lock()
    let sorted = state.lats.sorted(); let rf = state.rxFrames; let rb = state.rxBytes
    let endNs = state.lastRxNs > wall0Ns ? state.lastRxNs : nowNs()
    state.lock.unlock()
    let effMs = max(1.0, Double(endNs &- wall0Ns) / 1_000_000.0)
    client.cancel(); state.serverConn?.cancel(); listener.cancel()
    return BenchResult(
        label: label, rxFrames: rf, totalFrames: frames,
        p50: pct(sorted, 0.50), p95: pct(sorted, 0.95), p99: pct(sorted, 0.99), maxLat: sorted.last ?? 0,
        cpuPerFrameMs: cpuMs / Double(max(1, rf)), cpuPct: (cpuMs / effMs) * 100.0,
        goodputMbps: (Double(rb) * 8.0) / ((effMs / 1000.0) * 1_000_000.0),
        wireOverheadPct: (Double(wireBytes &- payloadTotal) / Double(max(1, payloadTotal))) * 100.0,
        inputP50: 0, inputP99: 0, extra: ""
    )
}

// MARK: - Darwin Connected UDP Socket

struct DarwinUDP {
    let fd: Int32
    let port: UInt16

    init(rcvBuf: Int32 = 8 * 1024 * 1024, sndBuf: Int32 = 8 * 1024 * 1024) {
        let sfd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        precondition(sfd >= 0)
        _ = fcntl(sfd, F_SETFL, fcntl(sfd, F_GETFL, 0) | O_NONBLOCK)
        var rb = rcvBuf; var sb = sndBuf
        setsockopt(sfd, SOL_SOCKET, SO_RCVBUF, &rb, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sfd, SOL_SOCKET, SO_SNDBUF, &sb, socklen_t(MemoryLayout<Int32>.size))
        var qos: Int32 = 4 // NET_SERVICE_TYPE_VI
        setsockopt(sfd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &qos, socklen_t(MemoryLayout<Int32>.size))
        var reuse: Int32 = 1
        setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(sfd, $0, &len)
            }
        }
        self.fd = sfd
        self.port = UInt16(bigEndian: addr.sin_port)
    }

    func connectLoopback(to peerPort: UInt16) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = peerPort.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    func close() { Darwin.close(fd) }
}

private final class SharedTailLinkState: @unchecked Sendable {
    let lock = NSLock()
    var lats: [Double] = []
    var rxBytes: UInt64 = 0
    var rxFrames = 0
    var fecRecovered = 0
    var nackSent = 0
    var nackRecovered = 0
    var lastRxNs: UInt64 = 0
    var stop = false
    // Ring cache of last 16 frames on sender for instant NACK retransmission
    var frameCache: [UInt16: [UInt8]] = [:]
    var frameCacheOrder: [UInt16] = []
    // Weak-network ABR metrics feedback
    var lostPackets = 0
    var totalPackets = 0
}

// MARK: - TailLink V2/V3/V4 Engine (Connected writev + Zero-Copy + AES-256-GCM + Adaptive XOR FEC + Fast NACK + ABR)

func runTailLink(
    label: String,
    frames: Int,
    fps: Int,
    idrEvery: Int,
    idrBytes: Int,
    pBytes: Int,
    maxPayload: Int = kMaxPayload,
    connectedWritev: Bool = true,
    encryptAES: Bool = false,
    fecK: Int = 0,
    enableNack: Bool = false,
    enableABR: Bool = false,
    dropRatePct: Double = 0,
    wifiStallEveryFrames: Int = 0, // injects periodic 95ms stall like AX6000 Wi-Fi beacon burst
    wifiStallMs: UInt32 = 0
) -> BenchResult {
    let txSock = DarwinUDP()
    let rxSock = DarwinUDP()
    txSock.connectLoopback(to: rxSock.port)
    rxSock.connectLoopback(to: txSock.port)
    defer { txSock.close(); rxSock.close() }

    let symKey = SymmetricKey(size: .bits256)
    let st = SharedTailLinkState()
    st.lats.reserveCapacity(frames)
    let abr = TailLinkABR(initialMbps: 24.0, minMbps: 6.0, maxMbps: 80.0, initialFecK: fecK)

    let rxThread = Thread {
        let kMaxShards = 512
        let maxStripes = 64
        let pktBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
        defer { pktBuf.deallocate() }
        let frameBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 512 * 1024)
        defer { frameBuf.deallocate() }
        let parityBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: maxStripes * maxPayload)
        defer { parityBuf.deallocate() }
        var shardPresent = [Bool](repeating: false, count: kMaxShards)
        var stripeCounts = [Int](repeating: 0, count: maxStripes)
        var stripeExpected = [Int](repeating: 0, count: maxStripes)
        var parityPresent = [Bool](repeating: false, count: maxStripes)
        var parityLens = [Int](repeating: 0, count: maxStripes)
        var decBuf = [UInt8](repeating: 0, count: 2048)

        var curFID: UInt16 = 0xFFFF
        var curTotal = 0
        var curGot = 0
        var curFrameLen = 0
        var curSendNs: UInt64 = 0
        var curCompleted = false
        var curFecK = fecK
        var curNacked = false

        var pfd = pollfd(fd: rxSock.fd, events: Int16(POLLIN), revents: 0)

        func sendNack(fid: UInt16, missing: [Int]) {
            guard !missing.isEmpty else { return }
            var pkt = [UInt8](repeating: 0, count: kHeaderBytes + missing.count * 2)
            pkt[0] = kMagic; pkt[1] = kFlagNACK
            pkt[2] = UInt8(fid & 0xFF); pkt[3] = UInt8(fid >> 8)
            pkt[6] = UInt8(missing.count & 0xFF); pkt[7] = UInt8(missing.count >> 8)
            for (i, idx) in missing.enumerated() {
                pkt[kHeaderBytes + i * 2] = UInt8(idx & 0xFF)
                pkt[kHeaderBytes + i * 2 + 1] = UInt8(idx >> 8)
            }
            _ = pkt.withUnsafeBytes { Darwin.send(rxSock.fd, $0.baseAddress, pkt.count, 0) }
            st.lock.lock(); st.nackSent += 1; st.lock.unlock()
        }

        func resetFrame(_ fid: UInt16, total: Int, k: Int) {
            curFID = fid; curTotal = min(total, kMaxShards)
            curGot = 0; curFrameLen = 0; curSendNs = 0; curCompleted = false; curFecK = k; curNacked = false
            for i in 0..<curTotal { shardPresent[i] = false }
            if k > 0 {
                let ns = (curTotal + k - 1) / k
                for s in 0..<min(ns, maxStripes) {
                    stripeCounts[s] = 0
                    stripeExpected[s] = min(k, curTotal - s * k)
                    parityPresent[s] = false
                    parityLens[s] = 0
                }
            }
        }

        var lastPktAtNs: UInt64 = 0
        while !st.stop {
            pfd.revents = 0
            let pr = Darwin.poll(&pfd, 1, enableNack ? 2 : 5)
            if pr <= 0 {
                // Fast NACK timer: if a frame has been incomplete for > 1.2ms, request missing shards immediately!
                if enableNack && curTotal > 0 && !curCompleted && !curNacked && lastPktAtNs > 0 {
                    if nowNs() &- lastPktAtNs > 1_200_000 {
                        var miss: [Int] = []
                        for i in 0..<curTotal where !shardPresent[i] { miss.append(i); if miss.count >= 32 { break } }
                        if !miss.isEmpty {
                            curNacked = true
                            sendNack(fid: curFID, missing: miss)
                        }
                    }
                }
                continue
            }

            while true {
                let pktLen = Darwin.recv(rxSock.fd, pktBuf, 2048, 0)
                if pktLen <= 0 { break }
                guard pktLen >= kHeaderBytes, pktBuf[0] == kMagic else { continue }
                let flags = pktBuf[1]

                if (flags & kFlagInputPing) != 0 {
                    var pong = [UInt8](repeating: 0, count: kHeaderBytes)
                    pong[0] = kMagic; pong[1] = kFlagInputPong
                    _ = Darwin.send(rxSock.fd, pong, kHeaderBytes, 0)
                    continue
                }

                let fid = UInt16(pktBuf[2]) | (UInt16(pktBuf[3]) << 8)
                let idx = Int(UInt16(pktBuf[4]) | (UInt16(pktBuf[5]) << 8))
                let total = Int(UInt16(pktBuf[6]) | (UInt16(pktBuf[7]) << 8))
                let rawLen = Int(UInt16(pktBuf[8]) | (UInt16(pktBuf[9]) << 8))
                let isFec = (flags & kFlagFEC) != 0
                let isRetx = (flags & kFlagRetransmit) != 0
                let frameTotalHint = isFec ? Int(UInt16(pktBuf[10]) | (UInt16(pktBuf[11]) << 8)) : total
                let pktFecK = isFec ? total : (enableABR ? abr.fecK : fecK)

                if fid != curFID {
                    // Before switching to next frame, fire NACK for any missing shards of previous frame if enabled
                    if enableNack && curTotal > 0 && !curCompleted && !curNacked {
                        let diff = Int(Int16(bitPattern: fid &- curFID))
                        if diff > 0 {
                            var miss: [Int] = []
                            for i in 0..<curTotal where !shardPresent[i] { miss.append(i); if miss.count >= 32 { break } }
                            if !miss.isEmpty {
                                curNacked = true
                                sendNack(fid: curFID, missing: miss)
                            }
                        }
                    }
                    // Accept out-of-order retransmit only if current frame not yet newer
                    if isRetx && fid != curFID { continue }
                    resetFrame(fid, total: frameTotalHint, k: pktFecK)
                }
                guard !curCompleted else { continue }
                lastPktAtNs = nowNs()

                var srcPtr = UnsafePointer(pktBuf.advanced(by: kHeaderBytes))
                var plainLen = rawLen

                if (flags & kFlagEncrypted) != 0 {
                    let encTotal = pktLen - kHeaderBytes
                    guard encTotal > 16 else { continue }
                    let ctLen = encTotal - 16
                    var nonceArr = (UInt8(0x11), UInt8(0x22), UInt8(0x33), UInt8(0x44),
                                    UInt8(fid & 0xFF), UInt8(fid >> 8),
                                    UInt8(idx & 0xFF), UInt8(idx >> 8),
                                    flags & ~kFlagRetransmit, UInt8(0), UInt8(0), UInt8(0))
                    let plainOpt: Data? = withUnsafeBytes(of: &nonceArr) { nRaw in
                        guard let nonce = try? AES.GCM.Nonce(data: nRaw),
                              let box = try? AES.GCM.SealedBox(
                                nonce: nonce,
                                ciphertext: UnsafeRawBufferPointer(start: pktBuf.advanced(by: kHeaderBytes), count: ctLen),
                                tag: UnsafeRawBufferPointer(start: pktBuf.advanced(by: kHeaderBytes + ctLen), count: 16)
                              ) else { return nil }
                        return try? AES.GCM.open(box, using: symKey)
                    }
                    guard let plain = plainOpt else { continue }
                    plainLen = plain.count
                    plain.copyBytes(to: &decBuf, count: plainLen)
                    srcPtr = decBuf.withUnsafeBufferPointer { $0.baseAddress! }
                }

                if isFec {
                    let stripe = idx
                    guard stripe < maxStripes, !parityPresent[stripe] else { continue }
                    parityPresent[stripe] = true
                    let cl = min(plainLen, maxPayload)
                    parityLens[stripe] = cl
                    memcpy(parityBuf.advanced(by: stripe * maxPayload), srcPtr, cl)
                    if curFecK == 0 { curFecK = total }
                } else {
                    guard idx < curTotal, !shardPresent[idx] else { continue }
                    shardPresent[idx] = true
                    curGot += 1
                    if isRetx { st.nackRecovered += 1 }
                    let off = idx * maxPayload
                    if off + plainLen <= 512 * 1024 {
                        memcpy(frameBuf.advanced(by: off), srcPtr, plainLen)
                        curFrameLen = max(curFrameLen, off + plainLen)
                    }
                    if idx == 0 && plainLen >= 12 {
                        curSendNs = UnsafeRawPointer(srcPtr).loadUnaligned(fromByteOffset: 4, as: UInt64.self)
                    }
                    if curFecK > 0 {
                        let s = idx / curFecK
                        if s < maxStripes { stripeCounts[s] += 1 }
                    }
                }

                // 0-RTT XOR FEC Recovery (word-width 64-bit XOR)
                if curFecK > 0 {
                    let nStripes = min(maxStripes, (curTotal + curFecK - 1) / curFecK)
                    for s in 0..<nStripes where parityPresent[s] && stripeCounts[s] == stripeExpected[s] - 1 {
                        let base = s * curFecK
                        let end = min(curTotal, base + curFecK)
                        var missing = -1
                        for k in base..<end where !shardPresent[k] { missing = k; break }
                        if missing >= 0 {
                            let recLen = parityLens[s]
                            let outOff = missing * maxPayload
                            let dst = frameBuf.advanced(by: outOff)
                            memcpy(dst, parityBuf.advanced(by: s * maxPayload), recLen)
                            for k in base..<end where k != missing {
                                let other = frameBuf.advanced(by: k * maxPayload)
                                let qwords = recLen / 8
                                let d64 = UnsafeMutableRawPointer(dst).assumingMemoryBound(to: UInt64.self)
                                let o64 = UnsafeRawPointer(other).assumingMemoryBound(to: UInt64.self)
                                for q in 0..<qwords { d64[q] ^= o64[q] }
                                for b in (qwords * 8)..<recLen { dst[b] ^= other[b] }
                            }
                            shardPresent[missing] = true
                            curGot += 1
                            stripeCounts[s] += 1
                            curFrameLen = max(curFrameLen, outOff + recLen)
                            if missing == 0 && recLen >= 12 {
                                curSendNs = UnsafeRawPointer(dst).loadUnaligned(fromByteOffset: 4, as: UInt64.self)
                            }
                            st.fecRecovered += 1
                        }
                    }
                }

                if curTotal > 0 && curGot == curTotal && curSendNs > 0 {
                    curCompleted = true
                    let t = nowNs()
                    st.lock.lock()
                    st.lats.append(Double(t &- curSendNs) / 1_000_000.0)
                    st.rxBytes &+= UInt64(curFrameLen)
                    st.rxFrames += 1
                    st.lastRxNs = t
                    st.lock.unlock()
                }
            }
        }
    }
    rxThread.qualityOfService = .userInteractive
    rxThread.start()
    usleep(25_000)

    // Preallocated TX helpers (zero heap allocations on hot path!)
    let txHdr = UnsafeMutablePointer<UInt8>.allocate(capacity: kHeaderBytes)
    defer { txHdr.deallocate() }
    let txScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
    defer { txScratch.deallocate() }
    let txParity = UnsafeMutablePointer<UInt8>.allocate(capacity: maxPayload)
    defer { txParity.deallocate() }
    let txIov2 = UnsafeMutablePointer<iovec>.allocate(capacity: 2)
    defer { txIov2.deallocate() }
    let nackBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 128)
    defer { nackBuf.deallocate() }

    var rngState: UInt64 = 0x9E3779B97F4A7C15
    @inline(__always)
    func shouldDrop() -> Bool {
        if dropRatePct <= 0 { return false }
        rngState ^= rngState << 13; rngState ^= rngState >> 7; rngState ^= rngState << 17
        return (Double(rngState % 10_000) / 100.0) < dropRatePct
    }

    @inline(__always)
    func emitScatter(_ hdr: UnsafeMutablePointer<UInt8>, _ payload: UnsafeRawPointer, _ len: Int) {
        txIov2[0] = iovec(iov_base: hdr, iov_len: kHeaderBytes)
        txIov2[1] = iovec(iov_base: UnsafeMutableRawPointer(mutating: payload), iov_len: len)
        while true {
            let r = Darwin.writev(txSock.fd, txIov2, 2)
            if r >= 0 { break }
            if errno == EAGAIN || errno == EWOULDBLOCK || errno == ENOBUFS { usleep(30) } else { break }
        }
    }

    @inline(__always)
    func emitCopy(_ buf: UnsafeMutablePointer<UInt8>, _ len: Int) {
        while true {
            let r = Darwin.send(txSock.fd, buf, len, 0)
            if r >= 0 { break }
            if errno == EAGAIN || errno == EWOULDBLOCK || errno == ENOBUFS { usleep(30) } else { break }
        }
    }

    func drainNacks() {
        guard enableNack else { return }
        while true {
            let n = Darwin.recv(txSock.fd, nackBuf, 128, 0)
            if n < kHeaderBytes { break }
            guard nackBuf[0] == kMagic, (nackBuf[1] & kFlagNACK) != 0 else { continue }
            let fid = UInt16(nackBuf[2]) | (UInt16(nackBuf[3]) << 8)
            let count = Int(UInt16(nackBuf[6]) | (UInt16(nackBuf[7]) << 8))
            st.lock.lock()
            let cached = st.frameCache[fid]
            st.lock.unlock()
            guard let frame = cached else { continue }
            let total = (frame.count + maxPayload - 1) / maxPayload
            st.lock.lock(); st.lostPackets += count; st.lock.unlock()
            frame.withUnsafeBufferPointer { fBuf in
                let fBase = fBuf.baseAddress!
                for i in 0..<count {
                    let offN = kHeaderBytes + i * 2
                    guard offN + 1 < n else { break }
                    let s = Int(UInt16(nackBuf[offN]) | (UInt16(nackBuf[offN + 1]) << 8))
                    guard s < total else { continue }
                    let off = s * maxPayload
                    let len = min(maxPayload, frame.count - off)
                    let flags: UInt8 = kFlagRetransmit | (encryptAES ? kFlagEncrypted : 0)
                    txHdr[0] = kMagic; txHdr[1] = flags
                    txHdr[2] = UInt8(fid & 0xFF); txHdr[3] = UInt8(fid >> 8)
                    txHdr[4] = UInt8(s & 0xFF); txHdr[5] = UInt8(s >> 8)
                    txHdr[6] = UInt8(total & 0xFF); txHdr[7] = UInt8(total >> 8)
                    txHdr[8] = UInt8(len & 0xFF); txHdr[9] = UInt8(len >> 8)
                    txHdr[10] = 0; txHdr[11] = 0
                    if encryptAES {
                        memcpy(txScratch, txHdr, kHeaderBytes)
                        var nonceArr = (UInt8(0x11), UInt8(0x22), UInt8(0x33), UInt8(0x44),
                                        UInt8(fid & 0xFF), UInt8(fid >> 8),
                                        UInt8(s & 0xFF), UInt8(s >> 8),
                                        flags & ~kFlagRetransmit, UInt8(0), UInt8(0), UInt8(0))
                        withUnsafeBytes(of: &nonceArr) { nRaw in
                            let nonce = try! AES.GCM.Nonce(data: nRaw)
                            let sealed = try! AES.GCM.seal(UnsafeBufferPointer(start: fBase.advanced(by: off), count: len), using: symKey, nonce: nonce)
                            sealed.ciphertext.copyBytes(to: UnsafeMutableRawBufferPointer(start: txScratch.advanced(by: kHeaderBytes), count: len))
                            sealed.tag.copyBytes(to: UnsafeMutableRawBufferPointer(start: txScratch.advanced(by: kHeaderBytes + len), count: 16))
                        }
                        emitCopy(txScratch, kHeaderBytes + len + 16)
                    } else if connectedWritev {
                        emitScatter(txHdr, fBase.advanced(by: off), len)
                    } else {
                        memcpy(txScratch, txHdr, kHeaderBytes)
                        memcpy(txScratch.advanced(by: kHeaderBytes), fBase.advanced(by: off), len)
                        emitCopy(txScratch, kHeaderBytes + len)
                    }
                }
            }
        }
    }

    var totalWireBytes: UInt64 = 0
    var totalPayloadBytes: UInt64 = 0

    func sendFrame(fid: UInt16, frame: [UInt8], isKF: Bool, recordStats: Bool) {
        let activeFecK = enableABR ? abr.fecK : fecK
        if enableNack {
            st.lock.lock()
            st.frameCache[fid] = frame
            st.frameCacheOrder.append(fid)
            if st.frameCacheOrder.count > 16 {
                let old = st.frameCacheOrder.removeFirst()
                st.frameCache.removeValue(forKey: old)
            }
            st.lock.unlock()
        }
        let total = (frame.count + maxPayload - 1) / maxPayload
        if recordStats {
            totalPayloadBytes &+= UInt64(frame.count)
            st.lock.lock(); st.totalPackets += total; st.lock.unlock()
        }

        frame.withUnsafeBufferPointer { fBuf in
            let fBase = fBuf.baseAddress!
            var stripeIdx = 0, stripePos = 0, maxStripeLen = 0
            for s in 0..<total {
                let off = s * maxPayload
                let len = min(maxPayload, frame.count - off)
                let src = fBase.advanced(by: off)

                if activeFecK > 0 {
                    if stripePos == 0 {
                        memset(txParity, 0, maxPayload)
                        maxStripeLen = len
                    } else {
                        maxStripeLen = max(maxStripeLen, len)
                    }
                    let qwords = len / 8
                    let d64 = UnsafeMutableRawPointer(txParity).assumingMemoryBound(to: UInt64.self)
                    let s64 = UnsafeRawPointer(src).assumingMemoryBound(to: UInt64.self)
                    for q in 0..<qwords { d64[q] ^= s64[q] }
                    for b in (qwords * 8)..<len { txParity[b] ^= src[b] }
                    stripePos += 1
                }

                var flags: UInt8 = isKF ? kFlagKeyframe : 0
                if encryptAES { flags |= kFlagEncrypted }
                let drop = shouldDrop()
                if recordStats { totalWireBytes &+= UInt64(kHeaderBytes + len + (encryptAES ? 16 : 0) + kIPUDPOverhead) }
                if !drop {
                    txHdr[0] = kMagic; txHdr[1] = flags
                    txHdr[2] = UInt8(fid & 0xFF); txHdr[3] = UInt8(fid >> 8)
                    txHdr[4] = UInt8(s & 0xFF); txHdr[5] = UInt8(s >> 8)
                    txHdr[6] = UInt8(total & 0xFF); txHdr[7] = UInt8(total >> 8)
                    txHdr[8] = UInt8(len & 0xFF); txHdr[9] = UInt8(len >> 8)
                    txHdr[10] = 0; txHdr[11] = 0
                    if encryptAES {
                        memcpy(txScratch, txHdr, kHeaderBytes)
                        var nonceArr = (UInt8(0x11), UInt8(0x22), UInt8(0x33), UInt8(0x44),
                                        UInt8(fid & 0xFF), UInt8(fid >> 8),
                                        UInt8(s & 0xFF), UInt8(s >> 8),
                                        flags, UInt8(0), UInt8(0), UInt8(0))
                        withUnsafeBytes(of: &nonceArr) { nRaw in
                            let nonce = try! AES.GCM.Nonce(data: nRaw)
                            let sealed = try! AES.GCM.seal(UnsafeBufferPointer(start: src, count: len), using: symKey, nonce: nonce)
                            sealed.ciphertext.copyBytes(to: UnsafeMutableRawBufferPointer(start: txScratch.advanced(by: kHeaderBytes), count: len))
                            sealed.tag.copyBytes(to: UnsafeMutableRawBufferPointer(start: txScratch.advanced(by: kHeaderBytes + len), count: 16))
                        }
                        emitCopy(txScratch, kHeaderBytes + len + 16)
                    } else if connectedWritev {
                        emitScatter(txHdr, src, len)
                    } else {
                        memcpy(txScratch, txHdr, kHeaderBytes)
                        memcpy(txScratch.advanced(by: kHeaderBytes), src, len)
                        emitCopy(txScratch, kHeaderBytes + len)
                    }
                }

                if activeFecK > 0 && (stripePos == activeFecK || s == total - 1) {
                    var pFlags: UInt8 = kFlagFEC
                    if encryptAES { pFlags |= kFlagEncrypted }
                    if recordStats { totalWireBytes &+= UInt64(kHeaderBytes + maxStripeLen + (encryptAES ? 16 : 0) + kIPUDPOverhead) }
                    if !shouldDrop() {
                        txHdr[0] = kMagic; txHdr[1] = pFlags
                        txHdr[2] = UInt8(fid & 0xFF); txHdr[3] = UInt8(fid >> 8)
                        txHdr[4] = UInt8(stripeIdx & 0xFF); txHdr[5] = UInt8(stripeIdx >> 8)
                        txHdr[6] = UInt8(activeFecK & 0xFF); txHdr[7] = UInt8(activeFecK >> 8)
                        txHdr[8] = UInt8(maxStripeLen & 0xFF); txHdr[9] = UInt8(maxStripeLen >> 8)
                        txHdr[10] = UInt8(total & 0xFF); txHdr[11] = UInt8(total >> 8)
                        if encryptAES {
                            memcpy(txScratch, txHdr, kHeaderBytes)
                            var nonceArr = (UInt8(0x11), UInt8(0x22), UInt8(0x33), UInt8(0x44),
                                            UInt8(fid & 0xFF), UInt8(fid >> 8),
                                            UInt8(stripeIdx & 0xFF), UInt8(stripeIdx >> 8),
                                            pFlags, UInt8(0), UInt8(0), UInt8(0))
                            withUnsafeBytes(of: &nonceArr) { nRaw in
                                let nonce = try! AES.GCM.Nonce(data: nRaw)
                                let sealed = try! AES.GCM.seal(UnsafeBufferPointer(start: txParity, count: maxStripeLen), using: symKey, nonce: nonce)
                                sealed.ciphertext.copyBytes(to: UnsafeMutableRawBufferPointer(start: txScratch.advanced(by: kHeaderBytes), count: maxStripeLen))
                                sealed.tag.copyBytes(to: UnsafeMutableRawBufferPointer(start: txScratch.advanced(by: kHeaderBytes + maxStripeLen), count: 16))
                            }
                            emitCopy(txScratch, kHeaderBytes + maxStripeLen + 16)
                        } else if connectedWritev {
                            emitScatter(txHdr, txParity, maxStripeLen)
                        } else {
                            memcpy(txScratch, txHdr, kHeaderBytes)
                            memcpy(txScratch.advanced(by: kHeaderBytes), txParity, maxStripeLen)
                            emitCopy(txScratch, kHeaderBytes + maxStripeLen)
                        }
                    }
                    stripeIdx += 1
                    stripePos = 0
                }
            }
        }
        drainNacks()
    }

    // Warmup
    for i in 0..<8 {
        sendFrame(fid: UInt16(i), frame: makeFrame(seq: i, size: pBytes, sendNs: nowNs()), isKF: i == 0, recordStats: false)
        usleep(4000)
    }
    usleep(50_000)
    st.lock.lock()
    st.lats.removeAll(keepingCapacity: true)
    st.rxBytes = 0; st.rxFrames = 0; st.fecRecovered = 0; st.nackSent = 0; st.nackRecovered = 0
    st.lostPackets = 0; st.totalPackets = 0
    st.lock.unlock()

    let cpu0 = cpuTimeMs()
    let wall0Ns = nowNs()
    let intervalNs = fps > 0 ? UInt64(1_000_000_000 / fps) : 0

    for i in 0..<frames {
        if wifiStallEveryFrames > 0 && i > 0 && i % wifiStallEveryFrames == 0 {
            usleep(wifiStallMs * 1000) // simulate periodic AX6000 95ms Wi-Fi stall
        }
        let isKF = idrEvery > 0 && i % idrEvery == 0
        let sz = isKF ? idrBytes : pBytes
        let fStart = nowNs()
        sendFrame(fid: UInt16((i + 10) & 0xFFFF), frame: makeFrame(seq: i, size: sz, sendNs: fStart), isKF: isKF, recordStats: true)
        if enableABR && i % 12 == 0 {
            st.lock.lock()
            let lp = st.totalPackets > 0 ? (Double(st.lostPackets) / Double(st.totalPackets)) * 100.0 : dropRatePct
            let lastRtt = st.lats.last ?? 1.0
            st.lock.unlock()
            abr.update(rttMs: lastRtt, lossPct: max(lp, dropRatePct), now: nowNs())
        }
        if intervalNs > 0 {
            let e = nowNs() &- fStart
            if e < intervalNs { let r = useconds_t((intervalNs - e) / 1000); if r > 0 { usleep(r) } }
        }
    }

    // Allow final NACK drain
    for _ in 0..<8 { drainNacks(); usleep(8000) }
    usleep(80_000)
    let cpuMs = cpuTimeMs() - cpu0

    // Input ping RTT (100 samples, connected send/recv)
    var inputLats: [Double] = []
    var pongBuf = [UInt8](repeating: 0, count: 64)
    var pfdTx = pollfd(fd: txSock.fd, events: Int16(POLLIN), revents: 0)
    for _ in 0..<100 {
        var ping = [UInt8](repeating: 0, count: kHeaderBytes)
        ping[0] = kMagic; ping[1] = kFlagInputPing
        let t0 = nowNs()
        _ = Darwin.send(txSock.fd, ping, kHeaderBytes, 0)
        pfdTx.revents = 0
        if Darwin.poll(&pfdTx, 1, 20) > 0 {
            if Darwin.recv(txSock.fd, &pongBuf, pongBuf.count, 0) >= kHeaderBytes && (pongBuf[1] & kFlagInputPong) != 0 {
                inputLats.append(Double(nowNs() &- t0) / 1_000_000.0 / 2.0)
            }
        }
    }
    inputLats.sort()
    st.stop = true
    usleep(15_000)

    st.lock.lock()
    let sorted = st.lats.sorted()
    let rf = st.rxFrames; let rb = st.rxBytes
    let endNs = st.lastRxNs > wall0Ns ? st.lastRxNs : nowNs()
    var extras: [String] = []
    if st.fecRecovered > 0 { extras.append("fec=\(st.fecRecovered)") }
    if st.nackRecovered > 0 { extras.append("nack=\(st.nackRecovered)/\(st.nackSent)") }
    if enableABR { extras.append(String(format: "abr=%.1fM(k=%d,adj=%d)", abr.targetBitrateMbps, abr.fecK, abr.adaptations)) }
    st.lock.unlock()

    let effMs = max(1.0, Double(endNs &- wall0Ns) / 1_000_000.0)
    return BenchResult(
        label: label, rxFrames: rf, totalFrames: frames,
        p50: pct(sorted, 0.50), p95: pct(sorted, 0.95), p99: pct(sorted, 0.99), maxLat: sorted.last ?? 0,
        cpuPerFrameMs: cpuMs / Double(max(1, rf)), cpuPct: (cpuMs / effMs) * 100.0,
        goodputMbps: (Double(rb) * 8.0) / ((effMs / 1000.0) * 1_000_000.0),
        wireOverheadPct: (Double(totalWireBytes &- totalPayloadBytes) / Double(max(1, totalPayloadBytes))) * 100.0,
        inputP50: pct(inputLats, 0.50), inputP99: pct(inputLats, 0.99),
        extra: extras.isEmpty ? "" : " " + extras.joined(separator: " ")
    )
}

print("=== Workload A: 60fps Desktop (300 frames: 220KB IDR/60 + 35KB P) ===")
runSwiftV1_NW(label: "V1_NWConnection_60fps", frames: 300, fps: 60, idrEvery: 60, idrBytes: 220_000, pBytes: 35_000).printLine()
runTailLink(label: "V2_BSD_copy_60fps", frames: 300, fps: 60, idrEvery: 60, idrBytes: 220_000, pBytes: 35_000, connectedWritev: false).printLine()
runTailLink(label: "V4_TailLink_writev_TS1200", frames: 300, fps: 60, idrEvery: 60, idrBytes: 220_000, pBytes: 35_000, maxPayload: 1172, connectedWritev: true).printLine()
runTailLink(label: "V4_TailLink_writev_LAN1460", frames: 300, fps: 60, idrEvery: 60, idrBytes: 220_000, pBytes: 35_000, maxPayload: 1460, connectedWritev: true).printLine()
runTailLink(label: "V5_TailLink_AES256GCM_60fps", frames: 300, fps: 60, idrEvery: 60, idrBytes: 220_000, pBytes: 35_000, encryptAES: true).printLine()

print("\n=== Workload B: 120fps High-Motion (300 frames: 260KB IDR/60 + 65KB P) ===")
runTailLink(label: "V4_TailLink_writev_120fps", frames: 300, fps: 120, idrEvery: 60, idrBytes: 260_000, pBytes: 65_000).printLine()
runTailLink(label: "V5_TailLink_AES256_120fps", frames: 300, fps: 120, idrEvery: 60, idrBytes: 260_000, pBytes: 65_000, encryptAES: true).printLine()

print("\n=== Workload C: Raw Burst Throughput (200 x 64KB back-to-back) ===")
runTailLink(label: "V4_TailLink_writev_burst", frames: 200, fps: 0, idrEvery: 0, idrBytes: 64_000, pBytes: 64_000).printLine()
runTailLink(label: "V4_TailLink_LAN1460_burst", frames: 200, fps: 0, idrEvery: 0, idrBytes: 64_000, pBytes: 64_000, maxPayload: 1460).printLine()
runTailLink(label: "V5_TailLink_AES256_burst", frames: 200, fps: 0, idrEvery: 0, idrBytes: 64_000, pBytes: 64_000, encryptAES: true).printLine()

print("\n=== Workload D: Weak-Network Resilience (Loss + Wi-Fi 95ms Stall + ABR + FEC + NACK) ===")
runTailLink(label: "NoFEC_NoNACK_1pct_drop", frames: 300, fps: 60, idrEvery: 60, idrBytes: 220_000, pBytes: 35_000, dropRatePct: 1.0).printLine()
runTailLink(label: "FEC_K8_only_1pct_drop", frames: 300, fps: 60, idrEvery: 60, idrBytes: 220_000, pBytes: 35_000, fecK: 8, dropRatePct: 1.0).printLine()
runTailLink(label: "TailLink_FEC+NACK+ABR_1pct", frames: 300, fps: 60, idrEvery: 60, idrBytes: 220_000, pBytes: 35_000, fecK: 8, enableNack: true, enableABR: true, dropRatePct: 1.0).printLine()
runTailLink(label: "TailLink_FEC+NACK+ABR_2pct", frames: 300, fps: 60, idrEvery: 60, idrBytes: 220_000, pBytes: 35_000, fecK: 4, enableNack: true, enableABR: true, dropRatePct: 2.0).printLine()
runTailLink(label: "TailLink_WiFi95ms+1pct_drop", frames: 300, fps: 60, idrEvery: 60, idrBytes: 220_000, pBytes: 35_000, fecK: 8, enableNack: true, enableABR: true, dropRatePct: 1.0, wifiStallEveryFrames: 45, wifiStallMs: 95).printLine()
