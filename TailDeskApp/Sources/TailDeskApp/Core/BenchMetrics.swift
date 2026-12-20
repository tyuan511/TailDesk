import Darwin
import Foundation

/// Shared by the Metal presentation benchmark and the transport replay.
/// Frame time is the interval between frames, not a pipeline latency.
struct BenchFrameTimes {
    let gapsMs: [Double]

    init(timestampsNs: [UInt64]) {
        // Presentation callbacks can be delivered out of order or for the same refresh.
        let times = timestampsNs.filter { $0 > 0 }.sorted()
        gapsMs = zip(times, times.dropFirst()).compactMap { a, b in
            b > a ? Double(b - a) / 1e6 : nil
        }.sorted()
    }

    var p99Ms: Double? {
        guard !gapsMs.isEmpty else { return nil }
        return gapsMs[gapsMs.count - 1 - gapsMs.count / 100] // nearest rank
    }

    var onePercentLowFPS: Double? {
        guard !gapsMs.isEmpty else { return nil }
        let slowest = gapsMs.suffix((gapsMs.count + 99) / 100)
        return 1_000 * Double(slowest.count) / slowest.reduce(0, +)
    }
}

typealias BenchTraffic = (session: UInt32, rx: UInt64, tx: UInt64)

struct BenchBandwidth {
    let rxMbps: Double
    let txMbps: Double
    var totalMbps: Double { rxMbps + txMbps }

    init?(start: BenchTraffic?, end: BenchTraffic?, seconds: Double) {
        guard let start, let end, start.session == end.session, seconds > 0,
              end.rx >= start.rx, end.tx >= start.tx else { return nil }
        rxMbps = Double(end.rx - start.rx) * 8 / seconds / 1e6
        txMbps = Double(end.tx - start.tx) * 8 / seconds / 1e6
    }
}

/// Sample only benchmark processes. proc_taskinfo CPU time and mach_absolute_time
/// are both Mach ticks (not necessarily nanoseconds on Apple silicon).
struct BenchProcessLoad {
    struct Sample {
        let wall: UInt64
        let cpu: UInt64
        let rss: UInt64

        static func read(_ pid: pid_t) -> Self? {
            var info = proc_taskinfo()
            let size = Int32(MemoryLayout<proc_taskinfo>.size)
            guard pid > 0, proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
            return Self(wall: mach_absolute_time(), cpu: info.pti_total_user + info.pti_total_system,
                        rss: info.pti_resident_size)
        }
    }

    private let pid: pid_t
    private let first: Sample
    private var last: Sample
    private var weightedRSS = 0.0
    private var peakRSS: UInt64

    init?(pid: pid_t) {
        guard let sample = Sample.read(pid) else { return nil }
        self.init(first: sample, pid: pid)
    }

    init(first: Sample, pid: pid_t) {
        self.pid = pid
        self.first = first
        last = first
        peakRSS = first.rss
    }

    mutating func sample() {
        if let next = Sample.read(pid) { record(next) }
    }

    mutating func record(_ next: Sample) {
        guard next.wall > last.wall, next.cpu >= last.cpu else { return }
        weightedRSS += (Double(last.rss) + Double(next.rss)) * 0.5 * Double(next.wall - last.wall)
        peakRSS = max(peakRSS, next.rss)
        last = next
    }

    var cpuPercent: Double? {
        guard last.wall > first.wall else { return nil }
        return 100 * Double(last.cpu - first.cpu) / Double(last.wall - first.wall)
    }
    var rssMiB: Double? {
        guard last.wall > first.wall else { return nil }
        return weightedRSS / Double(last.wall - first.wall) / 1_048_576
    }
    var peakRSSMiB: Double { Double(peakRSS) / 1_048_576 }
}

/// Missing data must not look like a perfect, zero-cost run.
func benchJSON(_ value: Double?) -> Any {
    guard let value, value.isFinite else { return NSNull() }
    return (value * 100).rounded() / 100
}
