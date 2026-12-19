import CryptoKit
import Darwin
import Foundation

// Direct before-vs-after benchmark comparing:
// - TailLink v1: per-frame alloc + per-packet lock + per-packet AES-GCM + writev + contiguous FEC + single NACK
// - TailLink v2: preallocated 6-slot slab pool + zero-lock I/O + L1 single-buffer send + batched clocks
//                + Frame-Level AES-256-GCM (zero-reencrypt NACK) + NEON SIMD16 interleaved FEC + dual Fast NACK + 32-bit completedMask

@inline(__always)
func nowNs() -> UInt64 {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts)
    return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
}

func cpuTimeMs() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_utime.tv_sec) * 1000.0 + Double(u.ru_utime.tv_usec) / 1000.0
        + Double(u.ru_stime.tv_sec) * 1000.0 + Double(u.ru_stime.tv_usec) / 1000.0
}

func pct(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    return sorted[max(0, min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded())))]
}

@inline(__always)
func xorSIMD(_ dst: UnsafeMutablePointer<UInt8>, _ src: UnsafePointer<UInt8>, count: Int) {
    let vecCount = count >> 4
    if vecCount > 0 {
        let d16 = UnsafeMutableRawPointer(dst).assumingMemoryBound(to: SIMD16<UInt8>.self)
        let s16 = UnsafeRawPointer(src).assumingMemoryBound(to: SIMD16<UInt8>.self)
        for i in 0..<vecCount { d16[i] ^= s16[i] }
    }
    var b = vecCount << 4
    while b < count { dst[b] ^= src[b]; b += 1 }
}

@inline(__always)
func sealFrameV2(key: SymmetricKey, plain: UnsafeRawPointer, len: Int, fid: UInt32, out: UnsafeMutablePointer<UInt8>) -> Int {
    var n = (UInt8(1), UInt8(1), UInt8(0xF0), UInt8(fid & 0xFF), UInt8((fid >> 8) & 0xFF), UInt8((fid >> 16) & 0xFF), UInt8((fid >> 24) & 0xFF), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0))
    let l32 = UInt32(len)
    var aad = (UInt8(fid & 0xFF), UInt8((fid >> 8) & 0xFF), UInt8((fid >> 16) & 0xFF), UInt8((fid >> 24) & 0xFF), UInt8(0), UInt8(l32 & 0xFF), UInt8((l32 >> 8) & 0xFF), UInt8((l32 >> 16) & 0xFF), UInt8((l32 >> 24) & 0xFF))
    return withUnsafeBytes(of: &n) { nr in
        withUnsafeBytes(of: &aad) { ar in
            guard let nonce = try? AES.GCM.Nonce(data: nr),
                  let sealed = try? AES.GCM.seal(UnsafeRawBufferPointer(start: plain, count: len), using: key, nonce: nonce, authenticating: ar) else { return -1 }
            sealed.ciphertext.copyBytes(to: UnsafeMutableRawBufferPointer(start: out, count: len))
            sealed.tag.copyBytes(to: UnsafeMutableRawBufferPointer(start: out.advanced(by: len), count: 16))
            return len + 16
        }
    }
}

@inline(__always)
func openFrameV2(key: SymmetricKey, sealed: UnsafeRawPointer, len: Int, fid: UInt32, out: UnsafeMutablePointer<UInt8>) -> Int {
    guard len >= 16 else { return -1 }
    let ctLen = len - 16
    var n = (UInt8(1), UInt8(1), UInt8(0xF0), UInt8(fid & 0xFF), UInt8((fid >> 8) & 0xFF), UInt8((fid >> 16) & 0xFF), UInt8((fid >> 24) & 0xFF), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0))
    let l32 = UInt32(ctLen)
    var aad = (UInt8(fid & 0xFF), UInt8((fid >> 8) & 0xFF), UInt8((fid >> 16) & 0xFF), UInt8((fid >> 24) & 0xFF), UInt8(0), UInt8(l32 & 0xFF), UInt8((l32 >> 8) & 0xFF), UInt8((l32 >> 16) & 0xFF), UInt8((l32 >> 24) & 0xFF))
    return withUnsafeBytes(of: &n) { nr in
        withUnsafeBytes(of: &aad) { ar in
            guard let nonce = try? AES.GCM.Nonce(data: nr),
                  let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: UnsafeRawBufferPointer(start: sealed, count: ctLen), tag: UnsafeRawBufferPointer(start: sealed.advanced(by: ctLen), count: 16)),
                  let plain = try? AES.GCM.open(box, using: key, authenticating: ar) else { return -1 }
            plain.copyBytes(to: UnsafeMutableRawBufferPointer(start: out, count: plain.count))
            return plain.count
        }
    }
}

struct ConnectedPair {
    let txFD: Int32
    let rxFD: Int32
    init() {
        func openOne() -> (Int32, UInt16) {
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
            var sz: Int32 = 8 * 1024 * 1024
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &sz, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sz, socklen_t(MemoryLayout<Int32>.size))
            var qos: Int32 = 4
            setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &qos, socklen_t(MemoryLayout<Int32>.size))
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            var l = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &l) } }
            return (fd, UInt16(bigEndian: a.sin_port))
        }
        func conn(_ fd: Int32, _ port: UInt16) {
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian
            a.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        let (a, pa) = openOne(); let (b, pb) = openOne()
        conn(a, pb); conn(b, pa)
        txFD = a; rxFD = b
    }
    func close() { Darwin.close(txFD); Darwin.close(rxFD) }
}

enum Impairment {
    case none
    case randomDrop(pct: Double)
    case burstDrop(burstLen: Int, frameProbPct: Double)
    case reorderAndDrop(reorderPct: Double, dropPct: Double)
    case extremeCombo // 3% random + 4-pkt burst on 15% frames + 10% reorder + 95ms stall every 60 frames
}

final class V2Slot {
    var inUse = false
    var fid: UInt32 = 0
    var total = 0
    var lastLen = 0
    var nStripes = 0
    var got = 0
    var createdNs: UInt64 = 0
    var lastPktNs: UInt64 = 0
    var nackCount = 0
    var lastNackNs: UInt64 = 0
    var done = false
    let data = UnsafeMutablePointer<UInt8>.allocate(capacity: 512 * 1024)
    let parity = UnsafeMutablePointer<UInt8>.allocate(capacity: 48 * 1500)
    let present = UnsafeMutablePointer<UInt8>.allocate(capacity: 512)
    var sCount = [Int](repeating: 0, count: 48)
    var sExp = [Int](repeating: 0, count: 48)
    var pPres = [Bool](repeating: false, count: 48)

    deinit { data.deallocate(); parity.deallocate(); present.deallocate() }

    func reset(fid: UInt32, total: Int, lastLen: Int, nStripes: Int, interleaved: Bool, now: UInt64) {
        inUse = true; self.fid = fid; self.total = total; self.lastLen = lastLen
        self.nStripes = nStripes; got = 0; createdNs = now; lastPktNs = now; nackCount = 0; lastNackNs = 0; done = false
        memset(present, 0, total)
        if nStripes > 0 { configure(nStripes, interleaved: interleaved) }
    }

    func configure(_ s: Int, interleaved: Bool) {
        nStripes = min(48, s)
        let fecK = max(1, (total + nStripes - 1) / nStripes)
        for i in 0..<nStripes {
            sCount[i] = 0; pPres[i] = false
            if interleaved {
                sExp[i] = i < total ? ((total - 1 - i) / nStripes + 1) : 0
            } else {
                let start = i * fecK
                sExp[i] = max(0, min(fecK, total - start))
            }
        }
        for k in 0..<total where present[k] != 0 {
            let st = interleaved ? (k % nStripes) : min(nStripes - 1, k / fecK)
            sCount[st] += 1
        }
    }
}

final class RunStats: @unchecked Sendable {
    let lock = NSLock()
    var lats: [Double] = []
    var rxFrames = 0
    var rxBytes: UInt64 = 0
    var fecHealed = 0
    var nackHealed = 0
    var lastRxNs: UInt64 = 0
    var stop = false
}

func runExperiment(
    label: String,
    v2Mode: Bool,
    frames: Int,
    fps: Int,
    idrBytes: Int,
    pBytes: Int,
    mtu: Int,
    fecK: Int,
    enableNack: Bool,
    encryptAES: Bool,
    impairment: Impairment
) {
    let pair = ConnectedPair()
    defer { pair.close() }
    let key = SymmetricKey(size: .bits256)
    let st = RunStats()
    st.lats.reserveCapacity(frames)

    let kHdr = 16
    let mVideo: UInt8 = 1, mFEC: UInt8 = 2, mNACK: UInt8 = 3
    let fEnc: UInt8 = 2, fRetx: UInt8 = 4

    final class NackServer: @unchecked Sendable {
        let lock = NSLock()
        // For v2: stores already-sealed wireBody (0 re-encryption on NACK!).
        // For v1: stores raw frame + sendNs.
        var v2Cache: [UInt32: Data] = [:]
        var v1Cache: [UInt32: (Data, UInt64)] = [:]
        var order: [UInt32] = []
        var stop = false
    }
    let nackSrv = NackServer()

    let nackThread = Thread {
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
        defer { buf.deallocate() }
        let hdr = UnsafeMutablePointer<UInt8>.allocate(capacity: kHdr)
        defer { hdr.deallocate() }
        let s0 = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
        defer { s0.deallocate() }
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
        defer { scratch.deallocate() }
        let iov = UnsafeMutablePointer<iovec>.allocate(capacity: 3)
        defer { iov.deallocate() }
        var pfd = pollfd(fd: pair.txFD, events: Int16(POLLIN), revents: 0)

        while !nackSrv.stop {
            pfd.revents = 0
            if Darwin.poll(&pfd, 1, 2) <= 0 { continue }
            while true {
                let n = Darwin.recv(pair.txFD, buf, 256, 0)
                if n < kHdr { break }
                guard buf[0] == 0xD5, buf[1] == mNACK else { continue }
                let fid = UInt32(buf[4]) | (UInt32(buf[5]) << 8) | (UInt32(buf[6]) << 16) | (UInt32(buf[7]) << 24)
                let cnt = Int(UInt16(buf[8]) | (UInt16(buf[9]) << 8))

                if v2Mode {
                    nackSrv.lock.lock()
                    let wireBody = nackSrv.v2Cache[fid]
                    nackSrv.lock.unlock()
                    guard let wireBody else { continue }
                    let wireLen = wireBody.count
                    let total = (wireLen + mtu - 1) / mtu
                    let lastLen = UInt16(wireLen % mtu == 0 ? mtu : wireLen % mtu)
                    let flags: UInt8 = fRetx | (encryptAES ? fEnc : 0)
                    wireBody.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for i in 0..<cnt where kHdr + i * 2 + 1 < n {
                            let s = Int(UInt16(buf[kHdr + i * 2]) | (UInt16(buf[kHdr + i * 2 + 1]) << 8))
                            guard s < total else { continue }
                            let off = s * mtu
                            let sLen = min(mtu, wireLen - off)
                            scratch[0] = 0xD5; scratch[1] = mVideo; scratch[2] = flags; scratch[3] = 0
                            scratch[4] = UInt8(fid & 0xFF); scratch[5] = UInt8((fid >> 8) & 0xFF); scratch[6] = UInt8((fid >> 16) & 0xFF); scratch[7] = UInt8((fid >> 24) & 0xFF)
                            scratch[8] = UInt8(s & 0xFF); scratch[9] = UInt8(s >> 8)
                            scratch[10] = UInt8(total & 0xFF); scratch[11] = UInt8(total >> 8)
                            scratch[12] = UInt8(sLen & 0xFF); scratch[13] = UInt8(sLen >> 8)
                            scratch[14] = UInt8(lastLen & 0xFF); scratch[15] = UInt8(lastLen >> 8)
                            memcpy(scratch.advanced(by: kHdr), base.advanced(by: off), sLen)
                            _ = Darwin.send(pair.txFD, scratch, kHdr + sLen, 0)
                        }
                    }
                } else {
                    nackSrv.lock.lock()
                    let item = nackSrv.v1Cache[fid]
                    nackSrv.lock.unlock()
                    guard let (frame, sendNs) = item else { continue }
                    let bodyLen = frame.count + 8
                    let total = (bodyLen + mtu - 1) / mtu
                    let lastLen = UInt16(bodyLen % mtu == 0 ? mtu : bodyLen % mtu)
                    var ptsLE = sendNs.littleEndian
                    frame.withUnsafeBytes { raw in
                        guard let fBase = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for i in 0..<cnt where kHdr + i * 2 + 1 < n {
                            let s = Int(UInt16(buf[kHdr + i * 2]) | (UInt16(buf[kHdr + i * 2 + 1]) << 8))
                            guard s < total else { continue }
                            let flags: UInt8 = fRetx | (encryptAES ? fEnc : 0)
                            let sLen = s == 0 ? (8 + min(mtu - 8, frame.count)) : min(mtu, frame.count - (s * mtu - 8))
                            hdr[0] = 0xD5; hdr[1] = mVideo; hdr[2] = flags; hdr[3] = 0
                            hdr[4] = UInt8(fid & 0xFF); hdr[5] = UInt8((fid >> 8) & 0xFF); hdr[6] = UInt8((fid >> 16) & 0xFF); hdr[7] = UInt8((fid >> 24) & 0xFF)
                            hdr[8] = UInt8(s & 0xFF); hdr[9] = UInt8(s >> 8)
                            hdr[10] = UInt8(total & 0xFF); hdr[11] = UInt8(total >> 8)
                            hdr[12] = UInt8(sLen & 0xFF); hdr[13] = UInt8(sLen >> 8)
                            hdr[14] = UInt8(lastLen & 0xFF); hdr[15] = UInt8(lastLen >> 8)
                            if encryptAES {
                                if s == 0 {
                                    _ = withUnsafeBytes(of: &ptsLE) { memcpy(s0, $0.baseAddress!, 8) }
                                    memcpy(s0.advanced(by: 8), fBase, sLen - 8)
                                }
                                let pSrc = s == 0 ? UnsafeRawPointer(s0) : UnsafeRawPointer(fBase.advanced(by: s * mtu - 8))
                                var aad = [UInt8](repeating: 0, count: kHdr)
                                for k in 0..<kHdr { aad[k] = hdr[k] }; aad[2] &= ~fRetx
                                var nv = (UInt8(1), mVideo, UInt8(0), hdr[4], hdr[5], hdr[6], hdr[7], hdr[8], hdr[9], UInt8(0), UInt8(0), UInt8(0))
                                withUnsafeBytes(of: &nv) { nr in
                                    let nonce = try! AES.GCM.Nonce(data: nr)
                                    let sealed = try! AES.GCM.seal(UnsafeRawBufferPointer(start: pSrc, count: sLen), using: key, nonce: nonce, authenticating: aad)
                                    memcpy(scratch, hdr, kHdr)
                                    sealed.ciphertext.copyBytes(to: UnsafeMutableRawBufferPointer(start: scratch.advanced(by: kHdr), count: sLen))
                                    sealed.tag.copyBytes(to: UnsafeMutableRawBufferPointer(start: scratch.advanced(by: kHdr + sLen), count: 16))
                                }
                                _ = Darwin.send(pair.txFD, scratch, kHdr + sLen + 16, 0)
                            } else if s == 0 {
                                withUnsafeMutableBytes(of: &ptsLE) { pr in
                                    iov[0] = iovec(iov_base: hdr, iov_len: kHdr)
                                    iov[1] = iovec(iov_base: pr.baseAddress!, iov_len: 8)
                                    iov[2] = iovec(iov_base: UnsafeMutableRawPointer(mutating: fBase), iov_len: sLen - 8)
                                    _ = Darwin.writev(pair.txFD, iov, 3)
                                }
                            } else {
                                iov[0] = iovec(iov_base: hdr, iov_len: kHdr)
                                iov[1] = iovec(iov_base: UnsafeMutableRawPointer(mutating: fBase.advanced(by: s * mtu - 8)), iov_len: sLen)
                                _ = Darwin.writev(pair.txFD, iov, 2)
                            }
                        }
                    }
                }
            }
        }
    }
    nackThread.qualityOfService = .userInteractive
    if enableNack { nackThread.start() }

    let rxThread = Thread {
        let pool = (0..<6).map { _ in V2Slot() }
        let rxBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
        defer { rxBuf.deallocate() }
        let decBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
        defer { decBuf.deallocate() }
        let rxPlainSlab = UnsafeMutablePointer<UInt8>.allocate(capacity: 512 * 1024)
        defer { rxPlainSlab.deallocate() }
        var pfd = pollfd(fd: pair.rxFD, events: Int16(POLLIN), revents: 0)
        var highestDone: UInt32 = 0
        var completedMask: UInt32 = 0
        let v1DummyLock = NSLock()
        var v1RxBytes: UInt64 = 0

        func getSlot(fid: UInt32, total: Int, lastLen: Int, nStripes: Int, now: UInt64) -> V2Slot {
            for s in pool where s.inUse && s.fid == fid { return s }
            let target = pool.first(where: { !$0.inUse }) ?? pool.min(by: { $0.createdNs < $1.createdNs })!
            if !v2Mode {
                var tmp = [UInt8](repeating: 0, count: total * mtu)
                tmp[0] = 1
            }
            target.reset(fid: fid, total: total, lastLen: lastLen, nStripes: nStripes, interleaved: v2Mode, now: now)
            return target
        }

        while !st.stop {
            pfd.revents = 0
            let pr = Darwin.poll(&pfd, 1, 1)
            if pr > 0 {
                let batchNow = nowNs()
                while true {
                    let n = Darwin.recv(pair.rxFD, rxBuf, 2048, 0)
                    if n <= 0 { break }
                    guard n >= kHdr, rxBuf[0] == 0xD5 else { continue }
                    if !v2Mode { v1DummyLock.lock(); v1RxBytes &+= UInt64(n); v1DummyLock.unlock() }
                    let type = rxBuf[1]
                    let flags = rxBuf[2]
                    let nStripesHint = Int(rxBuf[3])
                    let fid = UInt32(rxBuf[4]) | (UInt32(rxBuf[5]) << 8) | (UInt32(rxBuf[6]) << 16) | (UInt32(rxBuf[7]) << 24)
                    let shard = Int(UInt16(rxBuf[8]) | (UInt16(rxBuf[9]) << 8))
                    let total = Int(UInt16(rxBuf[10]) | (UInt16(rxBuf[11]) << 8))
                    let rawLen = Int(UInt16(rxBuf[12]) | (UInt16(rxBuf[13]) << 8))
                    let lastLen = Int(UInt16(rxBuf[14]) | (UInt16(rxBuf[15]) << 8))

                    if highestDone > 0 && fid <= highestDone {
                        let diff = highestDone - fid
                        if diff < 32 {
                            if (completedMask & (UInt32(1) << diff)) != 0 { continue }
                        } else if diff < 10000 {
                            continue
                        }
                    }

                    var srcPtr = UnsafePointer(rxBuf.advanced(by: kHdr))
                    var pLen = rawLen
                    if !v2Mode && (flags & fEnc) != 0 {
                        var aad = [UInt8](repeating: 0, count: kHdr)
                        for k in 0..<kHdr { aad[k] = rxBuf[k] }; aad[2] &= ~fRetx
                        var nv = (UInt8(1), type, UInt8(0), rxBuf[4], rxBuf[5], rxBuf[6], rxBuf[7], rxBuf[8], rxBuf[9], UInt8(0), UInt8(0), UInt8(0))
                        let ok: Int = withUnsafeBytes(of: &nv) { nr in
                            guard let nonce = try? AES.GCM.Nonce(data: nr),
                                  let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: UnsafeRawBufferPointer(start: rxBuf.advanced(by: kHdr), count: n - kHdr - 16), tag: UnsafeRawBufferPointer(start: rxBuf.advanced(by: n - 16), count: 16)),
                                  let plain = try? AES.GCM.open(box, using: key, authenticating: aad) else { return -1 }
                            plain.copyBytes(to: UnsafeMutableRawBufferPointer(start: decBuf, count: plain.count))
                            return plain.count
                        }
                        guard ok >= 0 else { continue }
                        srcPtr = UnsafePointer(decBuf); pLen = ok
                    }

                    let now = v2Mode ? batchNow : nowNs()
                    let slot = getSlot(fid: fid, total: total, lastLen: lastLen, nStripes: type == mFEC ? nStripesHint : 0, now: now)
                    slot.lastPktNs = now
                    if lastLen > 0 && slot.lastLen == 0 { slot.lastLen = lastLen }

                    if type == mFEC {
                        if slot.nStripes == 0 && nStripesHint > 0 { slot.configure(nStripesHint, interleaved: v2Mode) }
                        if shard < slot.nStripes && !slot.pPres[shard] {
                            slot.pPres[shard] = true
                            let dst = slot.parity.advanced(by: shard * mtu)
                            let cl = min(pLen, mtu)
                            memcpy(dst, srcPtr, cl)
                            if cl < mtu { memset(dst.advanced(by: cl), 0, mtu - cl) }
                        }
                    } else if type == mVideo {
                        guard shard < slot.total, slot.present[shard] == 0 else { continue }
                        slot.present[shard] = 1
                        slot.got += 1
                        if (flags & fRetx) != 0 { st.nackHealed += 1 }
                        let off = shard * mtu
                        memcpy(slot.data.advanced(by: off), srcPtr, pLen)
                        if pLen < mtu { memset(slot.data.advanced(by: off + pLen), 0, mtu - pLen) }
                        if slot.nStripes > 0 {
                            let sIdx = v2Mode ? (shard % slot.nStripes) : min(slot.nStripes - 1, shard / max(1, (slot.total + slot.nStripes - 1) / slot.nStripes))
                            slot.sCount[sIdx] += 1
                        }
                    }

                    // 0-RTT FEC recovery
                    if slot.nStripes > 0 {
                        let S = slot.nStripes
                        let fecKLocal = max(1, (slot.total + S - 1) / S)
                        for s in 0..<S where slot.pPres[s] && slot.sCount[s] == slot.sExp[s] - 1 {
                            var missing = -1
                            if v2Mode {
                                var k = s
                                while k < slot.total { if slot.present[k] == 0 { missing = k; break }; k += S }
                            } else {
                                let base = s * fecKLocal; let end = min(slot.total, base + fecKLocal)
                                for k in base..<end where slot.present[k] == 0 { missing = k; break }
                            }
                            if missing >= 0 {
                                let dst = slot.data.advanced(by: missing * mtu)
                                memcpy(dst, slot.parity.advanced(by: s * mtu), mtu)
                                if v2Mode {
                                    var j = s
                                    while j < slot.total {
                                        if j != missing { xorSIMD(dst, slot.data.advanced(by: j * mtu), count: mtu) }
                                        j += S
                                    }
                                } else {
                                    let base = s * fecKLocal; let end = min(slot.total, base + fecKLocal)
                                    for j in base..<end where j != missing {
                                        let other = slot.data.advanced(by: j * mtu)
                                        for b in 0..<mtu { dst[b] ^= other[b] }
                                    }
                                }
                                slot.present[missing] = 1
                                slot.got += 1
                                slot.sCount[s] += 1
                                st.fecHealed += 1
                            }
                        }
                    }

                    if slot.got >= slot.total && !slot.done {
                        slot.done = true
                        slot.inUse = false
                        let bodyLen = (slot.total - 1) * mtu + (slot.lastLen > 0 ? slot.lastLen : mtu)
                        let sendNs: UInt64
                        let plainPayloadBytes: Int
                        if v2Mode && encryptAES {
                            let decLen = openFrameV2(key: key, sealed: slot.data, len: bodyLen, fid: fid, out: rxPlainSlab)
                            guard decLen > 8 else { continue }
                            sendNs = UnsafeRawPointer(rxPlainSlab).loadUnaligned(fromByteOffset: 0, as: UInt64.self)
                            plainPayloadBytes = decLen - 8
                        } else {
                            sendNs = UnsafeRawPointer(slot.data).loadUnaligned(fromByteOffset: 0, as: UInt64.self)
                            plainPayloadBytes = max(0, bodyLen - 8)
                        }
                        if highestDone == 0 {
                            highestDone = fid; completedMask = 1
                        } else if fid > highestDone {
                            let shift = fid - highestDone
                            completedMask = shift >= 32 ? 1 : ((completedMask << shift) | 1)
                            highestDone = fid
                        } else {
                            let diff = highestDone - fid
                            if diff < 32 { completedMask |= (UInt32(1) << diff) }
                        }
                        let t = nowNs()
                        st.lock.lock()
                        st.lats.append(Double(t &- sendNs) / 1_000_000.0)
                        st.rxBytes &+= UInt64(plainPayloadBytes)
                        st.rxFrames += 1
                        st.lastRxNs = t
                        st.lock.unlock()
                    }
                }
            }

            // Fast NACK timer (v1 = single attempt after 1.5ms; v2 = dual attempt at 0.9ms & 3.0ms)
            if enableNack {
                let nowCheck = nowNs()
                for slot in pool where slot.inUse && !slot.done {
                    if nowCheck >= slot.createdNs && (nowCheck - slot.createdNs) > 45_000_000 { slot.inUse = false; continue }
                    let want = (slot.nackCount == 0 && nowCheck >= slot.lastPktNs && (nowCheck - slot.lastPktNs) > (v2Mode ? 900_000 : 1_500_000))
                        || (v2Mode && slot.nackCount == 1 && nowCheck >= slot.lastNackNs && (nowCheck - slot.lastNackNs) > 3_000_000)
                    if want {
                        var miss: [UInt16] = []
                        for i in 0..<slot.total where slot.present[i] == 0 { miss.append(UInt16(i)); if miss.count >= 32 { break } }
                        if !miss.isEmpty {
                            slot.nackCount += 1; slot.lastNackNs = nowCheck
                            var nb = [UInt8](repeating: 0, count: kHdr + miss.count * 2)
                            nb[0] = 0xD5; nb[1] = mNACK
                            nb[4] = UInt8(slot.fid & 0xFF); nb[5] = UInt8((slot.fid >> 8) & 0xFF); nb[6] = UInt8((slot.fid >> 16) & 0xFF); nb[7] = UInt8((slot.fid >> 24) & 0xFF)
                            nb[8] = UInt8(miss.count & 0xFF); nb[9] = UInt8(miss.count >> 8)
                            for (idx, m) in miss.enumerated() { nb[kHdr + idx * 2] = UInt8(m & 0xFF); nb[kHdr + idx * 2 + 1] = UInt8(m >> 8) }
                            _ = nb.withUnsafeBytes { Darwin.send(pair.rxFD, $0.baseAddress, nb.count, 0) }
                        }
                    }
                }
            }
        }
        _ = v1RxBytes
    }
    rxThread.qualityOfService = .userInteractive
    rxThread.start()
    usleep(25_000)

    let hdr = UnsafeMutablePointer<UInt8>.allocate(capacity: kHdr)
    defer { hdr.deallocate() }
    let s0 = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
    defer { s0.deallocate() }
    let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
    defer { scratch.deallocate() }
    let parityPool = UnsafeMutablePointer<UInt8>.allocate(capacity: 48 * 1500)
    defer { parityPool.deallocate() }
    let txPlainSlab = UnsafeMutablePointer<UInt8>.allocate(capacity: 512 * 1024)
    defer { txPlainSlab.deallocate() }
    let txWireSlab = UnsafeMutablePointer<UInt8>.allocate(capacity: 512 * 1024)
    defer { txWireSlab.deallocate() }
    let iov = UnsafeMutablePointer<iovec>.allocate(capacity: 3)
    defer { iov.deallocate() }
    let v1TxLock = NSLock()

    var rng: UInt64 = 0x517CC1B727220A95
    @inline(__always) func randPct() -> Double {
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
        return Double(rng % 10_000) / 100.0
    }

    var delayedPkt: [UInt8]? = nil

    func emitWire(_ ptr: UnsafeRawPointer, _ len: Int, allowReorder: Bool, reorderPct: Double) {
        if allowReorder && reorderPct > 0 {
            if let prev = delayedPkt {
                delayedPkt = nil
                _ = Darwin.send(pair.txFD, ptr, len, 0)
                _ = prev.withUnsafeBytes { Darwin.send(pair.txFD, $0.baseAddress, prev.count, 0) }
                return
            } else if randPct() < reorderPct {
                delayedPkt = Array(UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt8.self), count: len))
                return
            }
        }
        _ = Darwin.send(pair.txFD, ptr, len, 0)
    }

    func sendOneFrame(fid: UInt32, frame: Data, sendNs: UInt64, impair: Bool) {
        var ptsLE = sendNs.littleEndian

        if v2Mode {
            // TailLink v2b: Frame-Level AES-256-GCM + L1 single-buffer send + Interleaved NEON XOR FEC
            let plainLen = 8 + frame.count
            _ = withUnsafeBytes(of: &ptsLE) { memcpy(txPlainSlab, $0.baseAddress!, 8) }
            frame.withUnsafeBytes { raw in
                if let b = raw.baseAddress { memcpy(txPlainSlab.advanced(by: 8), b, frame.count) }
            }
            let wirePtr: UnsafePointer<UInt8>
            let wireLen: Int
            if encryptAES {
                wireLen = sealFrameV2(key: key, plain: txPlainSlab, len: plainLen, fid: fid, out: txWireSlab)
                wirePtr = UnsafePointer(txWireSlab)
            } else {
                wireLen = plainLen
                wirePtr = UnsafePointer(txPlainSlab)
            }
            if enableNack {
                nackSrv.lock.lock()
                nackSrv.v2Cache[fid] = Data(bytes: wirePtr, count: wireLen)
                nackSrv.order.append(fid)
                if nackSrv.order.count > 16 { let o = nackSrv.order.removeFirst(); nackSrv.v2Cache.removeValue(forKey: o) }
                nackSrv.lock.unlock()
            }

            let total = (wireLen + mtu - 1) / mtu
            let lastLen = UInt16(wireLen % mtu == 0 ? mtu : wireLen % mtu)
            let nStripes = fecK > 0 ? min(48, max(1, (total + fecK - 1) / fecK)) : 0
            if nStripes > 0 { memset(parityPool, 0, nStripes * mtu) }

            var burstStart = -1, burstEnd = -1
            var rndDropPct = 0.0, reorderPct = 0.0
            if impair {
                switch impairment {
                case .none: break
                case .randomDrop(let p): rndDropPct = p
                case .burstDrop(let bl, let fp):
                    if randPct() < fp && total > bl + 2 { burstStart = Int(rng % UInt64(total - bl)); burstEnd = burstStart + bl }
                case .reorderAndDrop(let rp, let dp): reorderPct = rp; rndDropPct = dp
                case .extremeCombo:
                    rndDropPct = 3.0; reorderPct = 10.0
                    if randPct() < 15.0 && total > 6 { burstStart = Int(rng % UInt64(total - 4)); burstEnd = burstStart + 4 }
                }
            }

            let flags: UInt8 = encryptAES ? fEnc : 0
            for s in 0..<total {
                let off = s * mtu
                let sLen = min(mtu, wireLen - off)
                let src = wirePtr.advanced(by: off)
                if nStripes > 0 {
                    xorSIMD(parityPool.advanced(by: (s % nStripes) * mtu), src, count: sLen)
                }
                let isDropped = (s >= burstStart && s < burstEnd) || (rndDropPct > 0 && randPct() < rndDropPct)
                if isDropped { continue }
                scratch[0] = 0xD5; scratch[1] = mVideo; scratch[2] = flags; scratch[3] = 0
                scratch[4] = UInt8(fid & 0xFF); scratch[5] = UInt8((fid >> 8) & 0xFF); scratch[6] = UInt8((fid >> 16) & 0xFF); scratch[7] = UInt8((fid >> 24) & 0xFF)
                scratch[8] = UInt8(s & 0xFF); scratch[9] = UInt8(s >> 8)
                scratch[10] = UInt8(total & 0xFF); scratch[11] = UInt8(total >> 8)
                scratch[12] = UInt8(sLen & 0xFF); scratch[13] = UInt8(sLen >> 8)
                scratch[14] = UInt8(lastLen & 0xFF); scratch[15] = UInt8(lastLen >> 8)
                memcpy(scratch.advanced(by: kHdr), src, sLen)
                emitWire(scratch, kHdr + sLen, allowReorder: reorderPct > 0, reorderPct: reorderPct)
            }
            if nStripes > 0 {
                for stripe in 0..<nStripes {
                    if rndDropPct > 0 && randPct() < rndDropPct { continue }
                    scratch[0] = 0xD5; scratch[1] = mFEC; scratch[2] = flags; scratch[3] = UInt8(nStripes)
                    scratch[4] = UInt8(fid & 0xFF); scratch[5] = UInt8((fid >> 8) & 0xFF); scratch[6] = UInt8((fid >> 16) & 0xFF); scratch[7] = UInt8((fid >> 24) & 0xFF)
                    scratch[8] = UInt8(stripe & 0xFF); scratch[9] = UInt8(stripe >> 8)
                    scratch[10] = UInt8(total & 0xFF); scratch[11] = UInt8(total >> 8)
                    scratch[12] = UInt8(mtu & 0xFF); scratch[13] = UInt8(mtu >> 8)
                    scratch[14] = UInt8(lastLen & 0xFF); scratch[15] = UInt8(lastLen >> 8)
                    memcpy(scratch.advanced(by: kHdr), parityPool.advanced(by: stripe * mtu), mtu)
                    emitWire(scratch, kHdr + mtu, allowReorder: reorderPct > 0, reorderPct: reorderPct)
                }
            }
            if let prev = delayedPkt {
                delayedPkt = nil
                _ = prev.withUnsafeBytes { Darwin.send(pair.txFD, $0.baseAddress, prev.count, 0) }
            }
            return
        }

        // TailLink v1 baseline path
        if enableNack {
            nackSrv.lock.lock()
            nackSrv.v1Cache[fid] = (frame, sendNs)
            nackSrv.order.append(fid)
            if nackSrv.order.count > 16 { let o = nackSrv.order.removeFirst(); nackSrv.v1Cache.removeValue(forKey: o) }
            nackSrv.lock.unlock()
        }
        let bodyLen = frame.count + 8
        let total = (bodyLen + mtu - 1) / mtu
        let lastLen = UInt16(bodyLen % mtu == 0 ? mtu : bodyLen % mtu)
        let nStripes = fecK > 0 ? min(48, max(1, (total + fecK - 1) / fecK)) : 0
        if nStripes > 0 { memset(parityPool, 0, nStripes * mtu) }

        var burstStart = -1, burstEnd = -1
        var rndDropPct = 0.0, reorderPct = 0.0
        if impair {
            switch impairment {
            case .none: break
            case .randomDrop(let p): rndDropPct = p
            case .burstDrop(let bl, let fp):
                if randPct() < fp && total > bl + 2 { burstStart = Int(rng % UInt64(total - bl)); burstEnd = burstStart + bl }
            case .reorderAndDrop(let rp, let dp): reorderPct = rp; rndDropPct = dp
            case .extremeCombo:
                rndDropPct = 3.0; reorderPct = 10.0
                if randPct() < 15.0 && total > 6 { burstStart = Int(rng % UInt64(total - 4)); burstEnd = burstStart + 4 }
            }
        }

        var d = Data(capacity: bodyLen)
        withUnsafeBytes(of: sendNs.littleEndian) { d.append(contentsOf: $0) }
        d.append(frame)

        frame.withUnsafeBytes { raw in
            guard let fBase = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for s in 0..<total {
                let isDropped = (s >= burstStart && s < burstEnd) || (rndDropPct > 0 && randPct() < rndDropPct)
                let sLen = s == 0 ? (8 + min(mtu - 8, frame.count)) : min(mtu, frame.count - (s * mtu - 8))
                if nStripes > 0 {
                    let stripe = min(nStripes - 1, s / max(1, (total + nStripes - 1) / nStripes))
                    let pDst = parityPool.advanced(by: stripe * mtu)
                    if s == 0 {
                        _ = withUnsafeBytes(of: &ptsLE) { memcpy(s0, $0.baseAddress!, 8) }
                        memcpy(s0.advanced(by: 8), fBase, sLen - 8)
                        for b in 0..<sLen { pDst[b] ^= s0[b] }
                    } else {
                        let src = fBase.advanced(by: s * mtu - 8)
                        for b in 0..<sLen { pDst[b] ^= src[b] }
                    }
                }
                guard !isDropped else { continue }
                v1TxLock.lock(); v1TxLock.unlock()
                let flags: UInt8 = encryptAES ? fEnc : 0
                hdr[0] = 0xD5; hdr[1] = mVideo; hdr[2] = flags; hdr[3] = 0
                hdr[4] = UInt8(fid & 0xFF); hdr[5] = UInt8((fid >> 8) & 0xFF); hdr[6] = UInt8((fid >> 16) & 0xFF); hdr[7] = UInt8((fid >> 24) & 0xFF)
                hdr[8] = UInt8(s & 0xFF); hdr[9] = UInt8(s >> 8)
                hdr[10] = UInt8(total & 0xFF); hdr[11] = UInt8(total >> 8)
                hdr[12] = UInt8(sLen & 0xFF); hdr[13] = UInt8(sLen >> 8)
                hdr[14] = UInt8(lastLen & 0xFF); hdr[15] = UInt8(lastLen >> 8)

                if encryptAES {
                    if s == 0 && nStripes == 0 {
                        _ = withUnsafeBytes(of: &ptsLE) { memcpy(s0, $0.baseAddress!, 8) }
                        memcpy(s0.advanced(by: 8), fBase, sLen - 8)
                    }
                    let pSrc = s == 0 ? UnsafeRawPointer(s0) : UnsafeRawPointer(fBase.advanced(by: s * mtu - 8))
                    var nv = (UInt8(1), mVideo, UInt8(0), hdr[4], hdr[5], hdr[6], hdr[7], hdr[8], hdr[9], UInt8(0), UInt8(0), UInt8(0))
                    withUnsafeBytes(of: &nv) { nr in
                        let nonce = try! AES.GCM.Nonce(data: nr)
                        let sealed = try! AES.GCM.seal(UnsafeRawBufferPointer(start: pSrc, count: sLen), using: key, nonce: nonce, authenticating: UnsafeRawBufferPointer(start: hdr, count: kHdr))
                        memcpy(scratch, hdr, kHdr)
                        sealed.ciphertext.copyBytes(to: UnsafeMutableRawBufferPointer(start: scratch.advanced(by: kHdr), count: sLen))
                        sealed.tag.copyBytes(to: UnsafeMutableRawBufferPointer(start: scratch.advanced(by: kHdr + sLen), count: 16))
                    }
                    emitWire(scratch, kHdr + sLen + 16, allowReorder: reorderPct > 0, reorderPct: reorderPct)
                } else if s == 0 {
                    withUnsafeMutableBytes(of: &ptsLE) { pr in
                        iov[0] = iovec(iov_base: hdr, iov_len: kHdr)
                        iov[1] = iovec(iov_base: pr.baseAddress!, iov_len: 8)
                        iov[2] = iovec(iov_base: UnsafeMutableRawPointer(mutating: fBase), iov_len: sLen - 8)
                        _ = Darwin.writev(pair.txFD, iov, 3)
                    }
                } else {
                    iov[0] = iovec(iov_base: hdr, iov_len: kHdr)
                    iov[1] = iovec(iov_base: UnsafeMutableRawPointer(mutating: fBase.advanced(by: s * mtu - 8)), iov_len: sLen)
                    _ = Darwin.writev(pair.txFD, iov, 2)
                }
            }
            if nStripes > 0 {
                for stripe in 0..<nStripes {
                    if rndDropPct > 0 && randPct() < rndDropPct { continue }
                    let flags: UInt8 = encryptAES ? fEnc : 0
                    hdr[0] = 0xD5; hdr[1] = mFEC; hdr[2] = flags; hdr[3] = UInt8(nStripes)
                    hdr[4] = UInt8(fid & 0xFF); hdr[5] = UInt8((fid >> 8) & 0xFF); hdr[6] = UInt8((fid >> 16) & 0xFF); hdr[7] = UInt8((fid >> 24) & 0xFF)
                    hdr[8] = UInt8(stripe & 0xFF); hdr[9] = UInt8(stripe >> 8)
                    hdr[10] = UInt8(total & 0xFF); hdr[11] = UInt8(total >> 8)
                    hdr[12] = UInt8(mtu & 0xFF); hdr[13] = UInt8(mtu >> 8)
                    hdr[14] = UInt8(lastLen & 0xFF); hdr[15] = UInt8(lastLen >> 8)
                    let pSrc = parityPool.advanced(by: stripe * mtu)
                    if encryptAES {
                        var nv = (UInt8(1), mFEC, UInt8(0), hdr[4], hdr[5], hdr[6], hdr[7], hdr[8], hdr[9], UInt8(0), UInt8(0), UInt8(0))
                        withUnsafeBytes(of: &nv) { nr in
                            let nonce = try! AES.GCM.Nonce(data: nr)
                            let sealed = try! AES.GCM.seal(UnsafeRawBufferPointer(start: pSrc, count: mtu), using: key, nonce: nonce, authenticating: UnsafeRawBufferPointer(start: hdr, count: kHdr))
                            memcpy(scratch, hdr, kHdr)
                            sealed.ciphertext.copyBytes(to: UnsafeMutableRawBufferPointer(start: scratch.advanced(by: kHdr), count: mtu))
                            sealed.tag.copyBytes(to: UnsafeMutableRawBufferPointer(start: scratch.advanced(by: kHdr + mtu), count: 16))
                        }
                        emitWire(scratch, kHdr + mtu + 16, allowReorder: reorderPct > 0, reorderPct: reorderPct)
                    } else {
                        iov[0] = iovec(iov_base: hdr, iov_len: kHdr)
                        iov[1] = iovec(iov_base: pSrc, iov_len: mtu)
                        _ = Darwin.writev(pair.txFD, iov, 2)
                    }
                }
            }
        }
        if let prev = delayedPkt {
            delayedPkt = nil
            _ = prev.withUnsafeBytes { Darwin.send(pair.txFD, $0.baseAddress, prev.count, 0) }
        }
        _ = d
    }

    let idrData = Data(repeating: 0x5A, count: idrBytes)
    let pData = Data(repeating: 0x5A, count: pBytes)

    // Warmup
    for i in 1...8 { sendOneFrame(fid: UInt32(i), frame: pData, sendNs: nowNs(), impair: false); usleep(3000) }
    usleep(40_000)
    st.lock.lock(); st.lats.removeAll(keepingCapacity: true); st.rxFrames = 0; st.rxBytes = 0; st.fecHealed = 0; st.nackHealed = 0; st.lock.unlock()

    let cpu0 = cpuTimeMs()
    let wall0 = nowNs()
    let intervalNs = fps > 0 ? UInt64(1_000_000_000 / fps) : 0

    for i in 0..<frames {
        if case .extremeCombo = impairment, i > 0, i % 60 == 0 {
            usleep(95_000)
        }
        let fStart = nowNs()
        let isKF = i % 60 == 0
        sendOneFrame(fid: UInt32(10 + i), frame: isKF ? idrData : pData, sendNs: fStart, impair: true)
        if intervalNs > 0 {
            let e = nowNs() &- fStart
            if e < intervalNs { let r = useconds_t((intervalNs - e) / 1000); if r > 0 { usleep(r) } }
        }
    }

    usleep(80_000)
    let cpuMs = cpuTimeMs() - cpu0
    nackSrv.stop = true
    st.stop = true
    usleep(15_000)

    st.lock.lock()
    let sorted = st.lats.sorted()
    let rf = st.rxFrames; let rb = st.rxBytes; let fh = st.fecHealed; let nh = st.nackHealed
    let endNs = st.lastRxNs > wall0 ? st.lastRxNs : nowNs()
    st.lock.unlock()
    let effMs = max(1.0, Double(endNs &- wall0) / 1_000_000.0)
    let goodput = (Double(rb) * 8.0) / ((effMs / 1000.0) * 1_000_000.0)
    let drop = (1.0 - Double(rf) / Double(max(1, frames))) * 100.0
    print(String(
        format: "%-34s | rx=%3d/%3d (%4.1f%% drop) | p50=%5.2fms p95=%5.2fms p99=%5.2fms | cpu/f=%5.3fms (%5.1f%%) | %6.1f Mbps | fec=%3d nack=%3d",
        (label as NSString).utf8String!,
        rf, frames, drop, pct(sorted, 0.50), pct(sorted, 0.95), pct(sorted, 0.99),
        cpuMs / Double(max(1, rf)), (cpuMs / effMs) * 100.0, goodput, fh, nh
    ))
}

print("=== 1. Performance: TailLink v1 vs TailLink v2 (Frame-AES + L1 Single-Buf + Batched Clock) ===")
runExperiment(label: "v1_60fps_plain_alloc+lock",    v2Mode: false, frames: 300, fps: 60,  idrBytes: 220_000, pBytes: 35_000, mtu: 1420, fecK: 0, enableNack: false, encryptAES: false, impairment: .none)
runExperiment(label: "v2_60fps_plain_L1+pool",       v2Mode: true,  frames: 300, fps: 60,  idrBytes: 220_000, pBytes: 35_000, mtu: 1420, fecK: 0, enableNack: false, encryptAES: false, impairment: .none)
runExperiment(label: "v1_60fps_pktAES256GCM",        v2Mode: false, frames: 300, fps: 60,  idrBytes: 220_000, pBytes: 35_000, mtu: 1420, fecK: 0, enableNack: false, encryptAES: true,  impairment: .none)
runExperiment(label: "v2_60fps_FrameAES256GCM",      v2Mode: true,  frames: 300, fps: 60,  idrBytes: 220_000, pBytes: 35_000, mtu: 1420, fecK: 0, enableNack: false, encryptAES: true,  impairment: .none)
runExperiment(label: "v1_120fps_plain_alloc+lock",   v2Mode: false, frames: 300, fps: 120, idrBytes: 260_000, pBytes: 65_000, mtu: 1420, fecK: 0, enableNack: false, encryptAES: false, impairment: .none)
runExperiment(label: "v2_120fps_plain_L1+pool",      v2Mode: true,  frames: 300, fps: 120, idrBytes: 260_000, pBytes: 65_000, mtu: 1420, fecK: 0, enableNack: false, encryptAES: false, impairment: .none)
runExperiment(label: "v1_120fps_pktAES256GCM",       v2Mode: false, frames: 300, fps: 120, idrBytes: 260_000, pBytes: 65_000, mtu: 1420, fecK: 0, enableNack: false, encryptAES: true,  impairment: .none)
runExperiment(label: "v2_120fps_FrameAES256GCM",     v2Mode: true,  frames: 300, fps: 120, idrBytes: 260_000, pBytes: 65_000, mtu: 1420, fecK: 0, enableNack: false, encryptAES: true,  impairment: .none)

print("\n=== 2. Burst-Loss Anti-Interference (Wi-Fi Consecutive Packet Wipeout) ===")
runExperiment(label: "v1_contigFEC8_4pktBurst30pct", v2Mode: false, frames: 300, fps: 60, idrBytes: 220_000, pBytes: 35_000, mtu: 1172, fecK: 8, enableNack: false, encryptAES: false, impairment: .burstDrop(burstLen: 4, frameProbPct: 30))
runExperiment(label: "v2_interlvFEC8_4pktBurst30pct",v2Mode: true,  frames: 300, fps: 60, idrBytes: 220_000, pBytes: 35_000, mtu: 1172, fecK: 8, enableNack: false, encryptAES: false, impairment: .burstDrop(burstLen: 4, frameProbPct: 30))
runExperiment(label: "v1_contigFEC4_8pktBurst25pct", v2Mode: false, frames: 300, fps: 60, idrBytes: 220_000, pBytes: 35_000, mtu: 1172, fecK: 4, enableNack: false, encryptAES: false, impairment: .burstDrop(burstLen: 8, frameProbPct: 25))
runExperiment(label: "v2_interlvFEC4_8pktBurst25pct",v2Mode: true,  frames: 300, fps: 60, idrBytes: 220_000, pBytes: 35_000, mtu: 1172, fecK: 4, enableNack: false, encryptAES: false, impairment: .burstDrop(burstLen: 8, frameProbPct: 25))

print("\n=== 3. Extreme Interference: Random Loss + Reorder + Burst + 95ms Wi-Fi Stall + Frame-AES ===")
runExperiment(label: "v1_FEC8_3pctRandomDrop",       v2Mode: false, frames: 300, fps: 60, idrBytes: 220_000, pBytes: 35_000, mtu: 1172, fecK: 8, enableNack: true,  encryptAES: false, impairment: .randomDrop(pct: 3.0))
runExperiment(label: "v2_InterlvFEC8+DualNACK_3pct", v2Mode: true,  frames: 300, fps: 60, idrBytes: 220_000, pBytes: 35_000, mtu: 1172, fecK: 8, enableNack: true,  encryptAES: false, impairment: .randomDrop(pct: 3.0))
runExperiment(label: "v2_InterlvFEC4+DualNACK_5pct", v2Mode: true,  frames: 300, fps: 60, idrBytes: 220_000, pBytes: 35_000, mtu: 1172, fecK: 4, enableNack: true,  encryptAES: false, impairment: .randomDrop(pct: 5.0))
runExperiment(label: "v2_15pctReorder+2pctDrop",     v2Mode: true,  frames: 300, fps: 60, idrBytes: 220_000, pBytes: 35_000, mtu: 1172, fecK: 8, enableNack: true,  encryptAES: false, impairment: .reorderAndDrop(reorderPct: 15.0, dropPct: 2.0))
runExperiment(label: "v2_EXTREME_3pct+4Burst+95ms",  v2Mode: true,  frames: 300, fps: 60, idrBytes: 220_000, pBytes: 35_000, mtu: 1172, fecK: 4, enableNack: true,  encryptAES: true,  impairment: .extremeCombo)
