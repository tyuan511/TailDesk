import AppKit
import SwiftUI

struct RemoteViewerView: View {
    @Bindable var state: AppState
    @State private var toolbarExpanded = true
    @State private var toolbarPinned = false
    @State private var toolbarVisible = true
    @State private var hideWorkItem: DispatchWorkItem?

    private var shouldShowToolbar: Bool {
        toolbarPinned || toolbarVisible || state.codecStatus.width == 0
    }

    var body: some View {
        ZStack {
            MetalVideoView(
                frameRelay: state.frameRelay,
                inputEnabled: state.inputControlEnabled,
                localCursorEnabled: state.localCursorEnabled,
                remoteCursorShape: state.remoteCursorShape,
                captureShortcuts: state.captureShortcuts,
                scaleMode: state.videoScaleMode,
                onInputEvent: { state.sendInput($0) },
                onFileDrop: { state.sendFiles($0) },
                onTopEdgeHover: { hovering in
                    handleTopEdgeHover(hovering)
                }
            )
            .ignoresSafeArea()

            // Waiting / reconnecting overlay
            if state.isReconnecting || state.codecStatus.width == 0 {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.large)
                    Text(state.isReconnecting ? "正在重新连接 \(state.activeRemoteName)…" : "正在建立 WebRTC HEVC 画面…")
                        .font(.headline)
                    Text(state.sessionMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button(state.isReconnecting ? "取消重连" : "取消连接") {
                        state.disconnectSession()
                    }
                    .buttonStyle(.glass)
                }
                .padding(24)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }

            // Top floating Liquid Glass toolbar (auto-hides so it never blocks remote menu bar)
            VStack {
                if shouldShowToolbar {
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

                                    // Quality / HiDPI / Scaling menu
                                    Menu {
                                        Section("画质预设") {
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
                                        }
                                        Divider()
                                        Section("分辨率与缩放") {
                                            Button {
                                                state.toggleHiDPI()
                                            } label: {
                                                Label(
                                                    "HiDPI 原生像素",
                                                    systemImage: state.qualityConfig.hidpi ? "checkmark" : "sparkles.rectangle.stack"
                                                )
                                            }
                                            ForEach(VideoScaleMode.allCases) { mode in
                                                Button {
                                                    state.videoScaleMode = mode
                                                } label: {
                                                    Label(
                                                        mode.title,
                                                        systemImage: state.videoScaleMode == mode ? "checkmark" : mode.systemImage
                                                    )
                                                }
                                            }
                                            Divider()
                                            Button {
                                                var cfg = state.qualityConfig
                                                cfg.wifiPacing.toggle()
                                                state.applyQualityConfig(cfg)
                                                state.showToast(cfg.wifiPacing ? "已开启 Wi-Fi 突发平滑" : "已关闭 Wi-Fi 突发平滑（极速直发）")
                                            } label: {
                                                Label(
                                                    "Wi-Fi 突发平滑 (Pacing)",
                                                    systemImage: state.qualityConfig.wifiPacing ? "checkmark" : "waveform.path"
                                                )
                                            }
                                        }
                                    } label: {
                                        Label(state.qualityConfig.preset.title, systemImage: state.qualityConfig.preset.systemImage)
                                    }
                                    .buttonStyle(.glass)

                                    // Quick system shortcuts menu
                                    Menu {
                                        Button("⌘ Tab  切换应用") {
                                            state.sendShortcut(keyCode: 48, flags: [.command], label: "⌘ Tab")
                                        }
                                        Button("⌘ Space  Spotlight") {
                                            state.sendShortcut(keyCode: 49, flags: [.command], label: "⌘ Space")
                                        }
                                        Button("⌃ ↑  调度中心") {
                                            state.sendShortcut(keyCode: 126, flags: [.control], label: "⌃ ↑")
                                        }
                                        Divider()
                                        Button("⌘ W  关闭窗口") {
                                            state.sendShortcut(keyCode: 13, flags: [.command], label: "⌘ W")
                                        }
                                        Button("⌘ H  隐藏应用") {
                                            state.sendShortcut(keyCode: 4, flags: [.command], label: "⌘ H")
                                        }
                                        Button("⌘ Q  退出应用") {
                                            state.sendShortcut(keyCode: 12, flags: [.command], label: "⌘ Q")
                                        }
                                        Divider()
                                        Button("⌘ ⌥ Esc  强制退出") {
                                            state.sendShortcut(keyCode: 53, flags: [.command, .option], label: "⌘ ⌥ Esc")
                                        }
                                        Button("⌃ ⌘ Q  锁定远端屏幕") {
                                            state.sendShortcut(keyCode: 12, flags: [.control, .command], label: "⌃ ⌘ Q")
                                        }
                                        Divider()
                                        Button {
                                            state.toggleCaptureShortcuts()
                                        } label: {
                                            Label(
                                                "捕获应用快捷键 (透传)",
                                                systemImage: state.captureShortcuts ? "checkmark" : "keyboard"
                                            )
                                        }
                                    } label: {
                                        Image(systemName: state.captureShortcuts ? "command.square.fill" : "command")
                                    }
                                    .buttonStyle(.glass)
                                    .help("常用快捷键 / 快捷键透传")

                                    Button {
                                        state.toggleInputControl()
                                    } label: {
                                        Image(systemName: state.inputControlEnabled ? "cursorarrow.click.2" : "hand.raised.slash")
                                    }
                                    .buttonStyle(.glass)
                                    .help(state.inputControlEnabled ? "键鼠控制已开启" : "键鼠控制已暂停")

                                    Button {
                                        state.toggleLocalCursor()
                                    } label: {
                                        Image(systemName: state.localCursorEnabled ? "cursorarrow.motionlines" : "cursorarrow")
                                    }
                                    .buttonStyle(.glass)
                                    .help(state.localCursorEnabled ? "本地零延迟光标已开启" : "当前显示远端画面光标")

                                    Button {
                                        state.toggleClipboardSync()
                                    } label: {
                                        Image(systemName: state.clipboardSyncEnabled ? "doc.on.clipboard.fill" : "doc.on.clipboard")
                                    }
                                    .buttonStyle(.glass)
                                    .help(state.clipboardSyncEnabled ? "双向剪贴板已开启" : "双向剪贴板已暂停")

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
                                    .help("全屏 (⌃⌘F)")
                                }

                                Button {
                                    toolbarPinned.toggle()
                                    if toolbarPinned {
                                        cancelAutoHide()
                                        toolbarVisible = true
                                    } else {
                                        scheduleAutoHide()
                                    }
                                } label: {
                                    Image(systemName: toolbarPinned ? "pin.fill" : "pin")
                                }
                                .buttonStyle(.glass)
                                .help(toolbarPinned ? "取消固定工具栏（自动隐藏）" : "固定工具栏")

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
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onHover { inside in
                        if inside {
                            cancelAutoHide()
                        } else if !toolbarPinned {
                            scheduleAutoHide()
                        }
                    }
                } else {
                    // Minimal translucent edge handle when auto-hidden
                    Capsule()
                        .fill(.white.opacity(0.35))
                        .frame(width: 64, height: 4)
                        .padding(.top, 6)
                        .transition(.opacity)
                }

                // Subtle clipboard / shortcut toast below toolbar
                if let toast = state.transientToast {
                    Text(toast)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .glassEffect(.regular, in: Capsule())
                        .padding(.top, 8)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }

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
                                let resTag = state.qualityConfig.hidpi ? "HiDPI" : "1x"
                                hudChip("编码", "\(state.codecStatus.codec.replacingOccurrences(of: " (H.265)", with: "")) \(state.codecStatus.bitDepth)b \(state.codecStatus.chroma) \(state.codecStatus.width)×\(state.codecStatus.height) \(resTag)")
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
            .animation(.spring(duration: 0.28), value: shouldShowToolbar)
            .animation(.easeInOut(duration: 0.18), value: state.transientToast)
        }
        .onChange(of: state.codecStatus.width) { oldValue, newValue in
            if oldValue == 0 && newValue > 0 && !toolbarPinned {
                scheduleAutoHide(delay: 3.0)
            }
        }
        .onDisappear {
            cancelAutoHide()
        }
    }

    private func handleTopEdgeHover(_ hovering: Bool) {
        if hovering {
            cancelAutoHide()
            if !toolbarVisible {
                toolbarVisible = true
            }
        } else if !toolbarPinned && state.codecStatus.width > 0 {
            scheduleAutoHide(delay: 1.5)
        }
    }

    private func scheduleAutoHide(delay: Double = 2.2) {
        cancelAutoHide()
        let item = DispatchWorkItem {
            guard !toolbarPinned, state.codecStatus.width > 0 else { return }
            toolbarVisible = false
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelAutoHide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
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
