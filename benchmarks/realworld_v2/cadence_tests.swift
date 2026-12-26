// From repo root:
// xcrun swiftc TailDeskApp/Sources/TailDeskApp/Media/VideoCadence.swift benchmarks/realworld_v2/cadence_tests.swift -o /tmp/td_cadence && /tmp/td_cadence
import Foundation

@main
enum CadenceTests {
    static func main() {
        for fps in [30, 60, 90, 120] {
            var burst = DecodeBurstPacing()
            let clockNs: UInt64 = 100_000_000
            let pts: UInt64 = 1_000_000
            let tickUs = UInt64(1_000_000 / fps)
            let spacing = min(tickUs * 500, 8_000_000)
            precondition(burst.deadline(ptsUs: pts, now: clockNs) == nil)
            burst.submitted(ptsUs: pts, at: clockNs)
            let nextPTS = pts + tickUs
            precondition(burst.deadline(ptsUs: nextPTS, now: clockNs + 1_000_000) == clockNs + spacing)
            precondition(burst.deadline(ptsUs: nextPTS, now: clockNs + spacing) == nil)
            precondition(burst.deadline(ptsUs: nextPTS, now: clockNs + tickUs * 1000) == nil)
            // A replacement in the pending slot cannot perpetually defer a render.
            precondition(burst.deadline(ptsUs: nextPTS + tickUs, now: clockNs + 8_000_000) == nil)
            for invalid: UInt64? in [nil, pts, pts - 1, pts + 50_001, UInt64.max] {
                precondition(burst.deadline(ptsUs: invalid, now: clockNs) == nil)
            }
            burst.submitted(ptsUs: nil, at: clockNs)
            precondition(burst.deadline(ptsUs: nextPTS, now: clockNs) == nil)
            print("PASS: \(fps) FPS bounded burst spacing, normal cadence and discontinuities")

            var pacing = KeyframePacing()
            // No startup penalty. The frame-count guard must also work when
            // frames are arriving slightly ahead of the timestamp deadline.
            precondition(pacing.submit(ptsUs: 0, fps: fps, requested: true, paced: true))
            precondition(pacing.targetMbps(40) == 40)
            let last = fps * 10 - 1
            for frame in 1..<last {
                precondition(!pacing.submit(ptsUs: UInt64(frame) * 1000, fps: fps, requested: false, paced: true))
                precondition((pacing.budget == .refresh) == (frame >= last - fps / 30))
            }
            let sync = UInt64(last) * 1000
            precondition(pacing.submit(ptsUs: sync, fps: fps, requested: false, paced: true))
            precondition(pacing.targetMbps(40) == 2 && pacing.targetMbps(1) == 1)
            for (elapsed, expected): (UInt64, Double) in [(49_999, 2), (50_000, 4), (94_999, 4),
                                                          (95_000, 6), (145_000, 9.6), (195_000, 20)] {
                precondition(!pacing.submit(ptsUs: sync + elapsed, fps: fps, requested: false, paced: true))
                precondition(abs(pacing.targetMbps(20) - expected) < 0.001)
                precondition(pacing.targetMbps(1) == 1)
            }
            precondition(!pacing.submit(ptsUs: sync + 9_916_666, fps: fps, requested: false, paced: true))
            precondition(pacing.budget == .normal)
            precondition(!pacing.submit(ptsUs: sync + 9_916_667, fps: fps, requested: false, paced: true))
            precondition(pacing.budget == .refresh)
            precondition(pacing.submit(ptsUs: sync + 9_950_000, fps: fps, requested: false, paced: true))
            precondition(pacing.submit(ptsUs: sync + 9_951_000, fps: fps, requested: true, paced: true))
            precondition(!pacing.submit(ptsUs: sync + 10_131_000, fps: fps, requested: false, paced: true, settle: true))
            precondition(pacing.budget == .normal)
            precondition(pacing.submit(ptsUs: sync + 10_140_000, fps: fps, requested: true, paced: true))
            precondition(!pacing.submit(ptsUs: 1, fps: fps, requested: false, paced: true))
            precondition(pacing.budget == .normal)
            precondition(!pacing.submit(ptsUs: 30_000_000, fps: fps, requested: false, paced: false))
            precondition(pacing.submit(ptsUs: 30_010_000, fps: fps, requested: true, paced: false))
            precondition(pacing.targetMbps(40) == 40)
            print("PASS: \(fps) FPS paced keyframes, explicit recovery, budget restore and unpaced mode")

            let period = UInt64(1_000_000_000 / fps)
            let origin: UInt64 = 10_000_000_000
            var clock = FrameCadence()
            var now = origin
            // Saturated source: no drift even when each timer fires slightly late.
            for i in 0..<(fps * 30) {
                let next = clock.afterEmission(at: now, period: period)
                precondition(next >= now + period / 2)
                if i >= 3 {
                    precondition(next == origin + UInt64(i) * period)
                }
                now = next + 150_000
            }
            // No accumulated burst after a desktop has been idle for a minute.
            let resumed = now + 60_000_000_000
            let first = clock.afterEmission(at: resumed, period: period)
            let second = clock.afterEmission(at: first, period: period)
            let third = clock.afterEmission(at: second, period: period)
            precondition(first == resumed + period / 2)
            precondition(second == resumed + period)
            precondition(third == resumed + 2 * period)

            // No artificial wait for an ordinary refresh stream with bounded jitter.
            clock = FrameCadence()
            var eligible: UInt64 = 0
            for i in 0..<(fps * 30) {
                let arrival = origin + UInt64(i) * period + (i.isMultiple(of: 2) ? period / 4 : 0)
                precondition(arrival >= eligible)
                eligible = clock.afterEmission(at: arrival, period: period)
            }
            print("PASS: \(fps) FPS saturation, timer jitter and idle recovery")
        }

        // Adaptive WAN jitter render pacing (zero buffering on LAN, bounded 2-slot queue on WAN)
        var adaptive = AdaptiveRenderPacing()
        precondition(!adaptive.wanMode && adaptive.maxQueueDepth == 1)
        adaptive.updateNetwork(rttMs: 2.0, jitterMs: 0.4)
        precondition(!adaptive.wanMode && adaptive.maxQueueDepth == 1)
        let t0: UInt64 = 500_000_000
        adaptive.submitted(ptsUs: 1_000_000, at: t0)
        // Clean LAN with wifiPacing off -> zero added delay
        precondition(adaptive.deadline(ptsUs: 1_016_666, now: t0 + 1_000_000, queuedCount: 0, wifiPacing: false) == nil)
        // Enter WAN mode at 25ms RTT
        adaptive.updateNetwork(rttMs: 25.0, jitterMs: 4.0)
        precondition(adaptive.wanMode && adaptive.maxQueueDepth == 2)
        // Back-to-back burst frame at +1ms gets paced to <=5ms (single) or <=7.5ms (queued),
        // while a jittered single frame arriving at +6ms submits immediately without missing VSync.
        let dSingle = adaptive.deadline(ptsUs: 1_016_666, now: t0 + 1_000_000, queuedCount: 0, wifiPacing: true)
        precondition(dSingle == t0 + 4_999_800)
        precondition(adaptive.deadline(ptsUs: 1_016_666, now: t0 + 6_000_000, queuedCount: 0, wifiPacing: true) == nil)
        let dQueued = adaptive.deadline(ptsUs: 1_016_666, now: t0 + 1_000_000, queuedCount: 1, wifiPacing: true)
        precondition(dQueued == t0 + 7_499_700)
        // Hysteresis keeps WAN mode active at 8ms RTT, exits cleanly at 5ms / 0.8ms jitter
        adaptive.updateNetwork(rttMs: 8.0, jitterMs: 1.0)
        precondition(adaptive.wanMode)
        adaptive.updateNetwork(rttMs: 5.0, jitterMs: 0.8)
        precondition(!adaptive.wanMode && adaptive.maxQueueDepth == 1)

        // VSync phase alignment: if a burst deadline falls inside [nextVSync - 3ms, nextVSync + 1.5ms],
        // pull it earlier to nextVSync - 3ms (or submit immediately) so Metal never narrowly misses scanout.
        var vsyncPacing = AdaptiveRenderPacing()
        vsyncPacing.updateNetwork(rttMs: 25.0, jitterMs: 4.0)
        let vsync0: UInt64 = 1_000_000_000
        let period60: UInt64 = 16_666_667
        vsyncPacing.recordVSync(presentedNs: vsync0, refreshHz: 60.0)
        // Next VSync is at vsync0 + 16.667ms; safeSubmit = vsync0 + 13.667ms.
        // Frame 1 submitted at +10ms; Frame 2 arrives at +11ms -> rawDeadline (+16ms) lands inside danger zone -> snaps to +13.667ms.
        vsyncPacing.submitted(ptsUs: 2_000_000, at: vsync0 + 10_000_000)
        let aligned = vsyncPacing.deadline(ptsUs: 2_016_666, now: vsync0 + 11_000_000, queuedCount: 0, wifiPacing: true)
        precondition(aligned == vsync0 + period60 - 3_000_000)
        // If Frame 2 arrives at +14ms (past safeSubmit), submit immediately (nil) to catch upcoming VSync.
        precondition(vsyncPacing.deadline(ptsUs: 2_016_666, now: vsync0 + 14_000_000, queuedCount: 0, wifiPacing: true) == nil)
        print("PASS: Adaptive WAN jitter render pacing, LAN zero-buffer, hysteresis & VSync alignment")
    }
}
