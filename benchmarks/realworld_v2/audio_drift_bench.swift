import Foundation

// Simulates 10ms AAC-ELD frames arriving with clock drift (+0.4% faster sender)
// and periodic Wi-Fi bursts (7 compressed packets every 3s) to compare hard-cap
// dropping against silence-first adaptive trimming.
func simulate(name: String, adaptiveTrim: Bool, packets: Int = 1000) {
    let playIntervalMs = 10.0
    var tArrive = 0.0
    var nextConsume = 10.0
    var queue: [Double] = []
    var isBuffering = true
    var highWaterStreak = 0
    var hardDrops = 0
    var softTrims = 0
    var depths: [Int] = []
    let targetPrefill = 2

    for i in 0..<packets {
        if i > 0 && i % 300 == 0 {
            tArrive += 1.0
        } else if i >= 300 && i % 300 < 6 {
            tArrive += 0.5
        } else {
            tArrive += 9.96
        }

        while nextConsume <= tArrive {
            if !isBuffering {
                if !queue.isEmpty {
                    queue.removeFirst()
                } else {
                    isBuffering = true
                }
            }
            nextConsume += playIntervalMs
        }

        let rms = (i % 40 >= 30) ? 0.0005 : 0.15
        if queue.count > 12 {
            hardDrops += 1
            continue
        }

        if isBuffering {
            highWaterStreak = 0
            queue.append(rms)
            if queue.count >= targetPrefill {
                isBuffering = false
            }
        } else {
            if adaptiveTrim && queue.count >= targetPrefill + 3 {
                highWaterStreak += 1
                if (rms < 0.002 && highWaterStreak >= 8) || highWaterStreak >= 80 {
                    softTrims += 1
                    highWaterStreak = 0
                    depths.append(queue.count)
                    continue
                }
            } else {
                highWaterStreak = 0
            }
            queue.append(rms)
        }
        depths.append(queue.count)
    }

    depths.sort()
    let p50 = depths[depths.count / 2]
    let p95 = depths[Int(Double(depths.count - 1) * 0.95)]
    let avg = Double(depths.reduce(0, +)) / Double(depths.count)
    print(String(
        format: "%-22@ | avg=%4.1fms p50=%2dms p95=%2dms max=%2dms | hardDrop=%2d softTrim=%2d",
        name as NSString, avg * 10, p50 * 10, p95 * 10, (depths.last ?? 0) * 10, hardDrops, softTrims
    ))
}

simulate(name: "Base (cap>12 only)", adaptiveTrim: false)
simulate(name: "Adaptive silence trim", adaptiveTrim: true)
