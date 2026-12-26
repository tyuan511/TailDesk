import SwiftUI

/// Collapsible Liquid Glass real-time performance & latency breakdown HUD overlay
/// visualizing FPS, bitrate, RTT, loss, decode time, and end-to-end stage waterfall.
struct LatencyHUDView: View {
    @Bindable var session: RemoteSession

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HugeIconView(.activity, size: 14)
                    .foregroundStyle(.cyan)
                Text(L10n.t("TailLink Live Telemetry", "TailLink 实时性能监控"))
                    .font(.caption.weight(.semibold))
                Spacer()
                Text("\(session.codecStatus.codec) · \(session.codecStatus.bitDepth)-bit")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                hudStat(L10n.t("FPS", "帧率"), "\(Int(session.renderFps.rounded()))")
                hudStat(L10n.t("RX", "码率"), String(format: "%.1fM", session.stats.rxMbps))
                hudStat(L10n.t("BWE", "带宽"), String(format: "%.1fM", session.stats.bweMbps))
                hudStat(L10n.t("RTT", "往返"), session.stats.rttMs < 1 ? "<1ms" : String(format: "%.1fms", session.stats.rttMs))
                hudStat(L10n.t("Loss", "丢包"), String(format: "%.2f%%", session.stats.lossPct))
                hudStat(L10n.t("Dec", "解码"), String(format: "%.1fms", session.decodeMs))
            }

            // Stage latency breakdown waterfall
            let s = session.latestLatency
            let netMs = max(0.2, session.stats.rttMs * 0.5)
            let decMs = max(0.2, session.decodeMs)
            let renMs = max(0.5, s.renderMs > 0 ? s.renderMs : (1000.0 / max(30.0, session.renderFps > 0 ? session.renderFps : 60.0)) * 0.35)
            let encMs = max(0.5, s.captureToEncodeMs > 0 ? s.captureToEncodeMs : 2.5)
            let estTotal = encMs + netMs + decMs + renMs

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(L10n.t("Pipeline Latency Estimate", "端到端链路拆解"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "~%.1f ms", estTotal))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(estTotal < 25 ? .green : (estTotal < 50 ? .orange : .red))
                }

                GeometryReader { geo in
                    let w = max(1, geo.size.width)
                    let total = max(1.0, estTotal)
                    HStack(spacing: 1) {
                        Rectangle().fill(Color.blue.opacity(0.85))
                            .frame(width: w * CGFloat(encMs / total))
                        Rectangle().fill(Color.cyan.opacity(0.85))
                            .frame(width: w * CGFloat(netMs / total))
                        Rectangle().fill(Color.purple.opacity(0.85))
                            .frame(width: w * CGFloat(decMs / total))
                        Rectangle().fill(Color.green.opacity(0.85))
                            .frame(width: w * CGFloat(renMs / total))
                    }
                    .clipShape(Capsule())
                }
                .frame(height: 6)

                HStack(spacing: 10) {
                    legendDot(.blue, L10n.t("Enc", "编码"), encMs)
                    legendDot(.cyan, L10n.t("Net", "传输"), netMs)
                    legendDot(.purple, L10n.t("Dec", "解码"), decMs)
                    legendDot(.green, L10n.t("GPU", "呈现"), renMs)
                }
            }

            if !session.rttHistory.isEmpty {
                SparklineBar(values: session.rttHistory, color: .cyan, label: L10n.t("RTT Trend", "延迟曲线"))
            }
        }
        .padding(14)
        .frame(width: 344)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.24), radius: 16, y: 6)
    }

    private func hudStat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
        }
    }

    private func legendDot(_ color: Color, _ label: String, _ ms: Double) -> some View {
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(label) \(String(format: "%.1f", ms))")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }
}

private struct SparklineBar: View {
    let values: [Double]
    let color: Color
    let label: String

    var body: some View {
        let maxVal = max(5.0, values.max() ?? 10.0)
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(Array(values.suffix(36).enumerated()), id: \.offset) { _, v in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(color.opacity(0.75))
                        .frame(maxWidth: .infinity)
                        .frame(height: max(2, CGFloat(min(1.0, v / maxVal)) * 22))
                }
            }
            .frame(height: 22)
        }
    }
}
