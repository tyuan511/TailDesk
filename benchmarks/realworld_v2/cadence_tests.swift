// From repo root:
// xcrun swiftc TailDeskApp/Sources/TailDeskApp/Media/VideoCadence.swift benchmarks/realworld_v2/cadence_tests.swift -o /tmp/td_cadence && /tmp/td_cadence
import Foundation

@main
enum CadenceTests {
    static func main() {
        for fps in [30, 60, 90, 120] {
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
    }
}
