import Foundation

@main
struct BenchmarkTests {
    static func main() throws {
        let empty = BenchFrameTimes(timestampsNs: [0, 1, 1])
        precondition(empty.p99Ms == nil && empty.onePercentLowFPS == nil)
        let short = BenchFrameTimes(timestampsNs: [30_000_001, 1, 10_000_001, 10_000_001])
        precondition(short.gapsMs == [10, 20] && short.p99Ms == 20 && short.onePercentLowFPS == 50)
        // 198 x 10 ms + 30 ms + 70 ms: P99 and 1% low measure different things.
        var timestamps = (0...198).map { UInt64($0 + 1) * 10_000_000 }
        timestamps += [2_020_000_000, 2_090_000_000]
        let long = BenchFrameTimes(timestampsNs: timestamps)
        precondition(long.p99Ms == 10 && long.onePercentLowFPS == 20)
        let first: BenchTraffic = (7, 40, 500)
        let rate = BenchBandwidth(start: first, end: (7, 2_000_040, 500_500), seconds: 2)
        precondition(rate?.rxMbps == 8 && rate?.txMbps == 2 && rate?.totalMbps == 10)
        precondition(BenchBandwidth(start: first, end: (8, 50, 600), seconds: 2) == nil)
        precondition(BenchBandwidth(start: first, end: (7, 10, 600), seconds: 2) == nil)
        precondition(BenchBandwidth(start: first, end: first, seconds: 0) == nil)
        let mib: UInt64 = 1_048_576
        var load = BenchProcessLoad(first: .init(wall: 10, cpu: 20, rss: 10 * mib), pid: 0)
        precondition(load.cpuPercent == nil && load.rssMiB == nil)
        load.record(.init(wall: 20, cpu: 30, rss: 20 * mib))
        load.record(.init(wall: 50, cpu: 80, rss: 40 * mib))
        precondition(load.cpuPercent == 150 && load.rssMiB == 26.25 && load.peakRSSMiB == 40)
        precondition(benchJSON(nil) is NSNull && benchJSON(.infinity) is NSNull)
        precondition(benchJSON(12.3456) as? Double == 12.35)
        precondition(BenchProcessLoad(pid: getpid()) != nil)
        let collector = BenchMetricsCollector()
        let noFrames = collector.summaryDict(startTraffic: nil, endTraffic: nil, client: nil, host: nil)
        precondition(noFrames["fps_1pct_low"] is NSNull && noFrames["interframe_p99_ms"] is NSNull)
        precondition(noFrames["bandwidth_mbps"] is NSNull && noFrames["host_cpu_pct"] is NSNull)
        for t in timestamps {
            collector.recordPresented(FrameStageTimestamps(displayNs: t - 5_000_000, presentedNs: t))
        }
        let trace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: trace) }
        let traceCollector = BenchMetricsCollector()
        traceCollector.recordPresented(.init(displayNs: 1, presentedNs: 0))
        traceCollector.recordPresented(.init(displayNs: 10, presentedNs: 16))
        traceCollector.recordPresented(.init(displayNs: 1, encodeDoneNs: 2, txEnterNs: 3, rxFirstNs: 4,
                                             rxLastNs: 5, decodeDoneNs: 6, presentedNs: 7))
        _ = traceCollector.summaryDict(startTraffic: nil, endTraffic: nil, client: nil, host: nil, stagesPath: trace.path)
        let rows = try String(contentsOf: trace, encoding: .utf8).split(separator: "\n")
        precondition(rows == ["display,encode,tx,rxFirst,rxLast,decode,present", "1,2,3,4,5,6,7", "10,0,0,0,0,0,16"])
        let summary = collector.summaryDict(startTraffic: first, endTraffic: (7, 50, 504), client: load, host: nil)
        let data = try JSONSerialization.data(withJSONObject: summary)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(json["fps_1pct_low"] as? Double == 20)
        precondition(json["interframe_p99_ms"] as? Double == 10 && json["g2g_p99_ms"] as? Double == 5)
        precondition(json["client_cpu_pct"] as? Double == 150 && json["client_rss_mib"] as? Double == 26.25)
        precondition(json["client_peak_rss_mib"] as? Double == 40 && json["host_rss_mib"] is NSNull)
        precondition((json["bandwidth_mbps"] as? Double ?? 0) > 0)
        print("PASS: frame percentiles, 1% low, duplex bit rates, CPU ticks, time-weighted RSS and benchmark JSON")
    }
}
