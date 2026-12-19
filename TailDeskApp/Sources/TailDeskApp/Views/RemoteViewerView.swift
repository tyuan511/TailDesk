import AppKit
import SwiftUI

struct RemoteViewerView: View {
    @Bindable var state: AppState
    @State private var toolbarExpanded = true

    var body: some View {
        ZStack {
            MetalVideoView(
                frameRelay: state.frameRelay,
                inputEnabled: state.inputControlEnabled,
                onInputEvent: { state.sendInput($0) },
                onFileDrop: { state.sendFiles($0) }
            )
            .ignoresSafeArea()

            // Waiting overlay before first frame arrives
            if state.codecStatus.width == 0 {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.large)
                    Text("正在建立 WebRTC HEVC 画面…")
                        .font(.headline)
                    Text(state.sessionMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("取消连接") {
                        state.disconnectSession()
                    }
                    .buttonStyle(.glass)
                }
                .padding(24)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }

            // Top floating Liquid Glass toolbar
            VStack {
                HStack(spacing: 10) {
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            HStack(spacing: 6) {
                                StatusDot(active: state.sessionState == "connected", color: .green)
                                Text(state.activeRemoteName)
                                    .font(.callout.weight(.semibold))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .glassEffect(.regular, in: Capsule())

                            if toolbarExpanded {
                                // Multi-display switcher
                                if state.remoteDisplays.count > 1 {
                                    Menu {
                                        ForEach(state.remoteDisplays) { d in
                                            Button {
                                                state.selectRemoteDisplay(d.id)
                                            } label: {
                                                Label(
                                                    "\(d.name) (\(d.resolutionLabel))",
                                                    systemImage: d.id == state.activeRemoteDisplayID ? "checkmark" : "display"
                                                )
                                            }
                                        }
                                    } label: {
                                        Label("显示器", systemImage: "display.2")
                                    }
                                    .buttonStyle(.glass)
                                }

                                // Quality / Adaptive mode menu
                                Menu {
                                    ForEach(QualityPreset.allCases) { p in
                                        Button {
                                            state.applyQualityPreset(p)
                                        } label: {
                                            Label(
                                                p.title,
                                                systemImage: state.qualityConfig.preset == p ? "checkmark" : p.systemImage
                                            )
                                        }
                                    }
                                } label: {
                                    Label(state.qualityConfig.preset.title, systemImage: state.qualityConfig.preset.systemImage)
                                }
                                .buttonStyle(.glass)

                                Button {
                                    state.inputControlEnabled.toggle()
                                } label: {
                                    Image(systemName: state.inputControlEnabled ? "cursorarrow.click.2" : "hand.raised.slash")
                                }
                                .buttonStyle(.glass)
                                .help(state.inputControlEnabled ? "键鼠控制已开启" : "键鼠控制已暂停")

                                Button {
                                    state.pickAndSendFiles()
                                } label: {
                                    Image(systemName: "arrow.up.doc")
                                }
                                .buttonStyle(.glass)
                                .help("发送文件")

                                Button {
                                    state.requestKeyframe()
                                } label: {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                }
                                .buttonStyle(.glass)
                                .help("请求刷新关键帧")

                                Button {
                                    state.showHUD.toggle()
                                } label: {
                                    Image(systemName: state.showHUD ? "gauge.with.dots.needle.67percent" : "gauge.with.dots.needle.0percent")
                                }
                                .buttonStyle(.glass)
                                .help("切换性能 HUD")

                                Button {
                                    NSApp.keyWindow?.toggleFullScreen(nil)
                                } label: {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                }
                                .buttonStyle(.glass)
                                .help("全屏")
                            }

                            Button {
                                withAnimation(.spring(duration: 0.25)) {
                                    toolbarExpanded.toggle()
                                }
                            } label: {
                                Image(systemName: toolbarExpanded ? "chevron.right" : "chevron.left")
                            }
                            .buttonStyle(.glass)

                            Button(role: .destructive) {
                                state.disconnectSession()
                            } label: {
                                Image(systemName: "xmark")
                            }
                            .buttonStyle(.glassProminent)
                            .tint(.red)
                            .help("断开连接")
                        }
                    }
                }
                .padding(.top, 14)

                Spacer()

                // Bottom-left floating Performance HUD pill
                if state.showHUD {
                    HStack {
                        HStack(spacing: 14) {
                            hudChip("FPS", String(format: "%.0f", state.renderFps))
                            hudChip("码率", String(format: "%.1fM", state.stats.rxMbps > 0 ? state.stats.rxMbps : state.stats.targetBitrateMbps))
                            hudChip("BWE", String(format: "%.1fM", state.stats.bweMbps))
                            hudChip("RTT", String(format: "%.0fms", state.stats.rttMs))
                            hudChip("丢包", String(format: "%.1f%%", state.stats.lossPct))
                            hudChip("解码", String(format: "%.1fms", state.decodeMs))
                            if state.codecStatus.width > 0 {
                                hudChip("编码", "\(state.codecStatus.codec.replacingOccurrences(of: " (H.265)", with: "")) \(state.codecStatus.bitDepth)b \(state.codecStatus.chroma) \(state.codecStatus.width)×\(state.codecStatus.height)")
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: Capsule())
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                }
            }
        }
    }

    private func hudChip(_ label: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
        }
    }
}
