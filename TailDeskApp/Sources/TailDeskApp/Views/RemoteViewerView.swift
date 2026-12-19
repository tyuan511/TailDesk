import AppKit
import SwiftUI

struct RemoteViewerView: View {
    @Bindable var session: RemoteSession
    var onDisconnect: () -> Void
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var isFullScreen = false
    @State private var barHeight: CGFloat = 34
    @State private var trafficLightClearance: CGFloat = 88
    @State private var hostedWindow: NSWindow?
    @State private var appliedInitialSize = false

    var body: some View {
        VStack(spacing: 0) {
            viewerTitleBar

            ZStack {
                Color(red: 0.04, green: 0.04, blue: 0.06)

                MetalVideoView(
                    frameRelay: session.frameRelay,
                    inputEnabled: session.inputControlEnabled,
                    localCursorEnabled: session.localCursorEnabled,
                    remoteCursorShape: session.remoteCursorShape,
                    captureShortcuts: session.captureShortcuts,
                    scaleMode: session.videoScaleMode,
                    onInputEvent: { session.sendInput($0) },
                    onFileDrop: { session.sendFiles($0) },
                    onTopEdgeHover: { _ in },
                    onSelectDisplayIndex: { idx in
                        session.selectRemoteDisplay(atIndex: idx)
                    }
                )

                if session.isReconnecting || session.codecStatus.width == 0 {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                        Text(session.isReconnecting ? "正在重新连接 \(session.machine.name)…" : "正在连接 \(session.machine.name)…")
                            .font(.headline)
                        Text(session.sessionMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button(session.isReconnecting ? "取消重连" : "取消连接") {
                            closeViewer()
                        }
                        .buttonStyle(.glass)
                    }
                    .padding(24)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                }

                if let toast = session.transientToast {
                    VStack {
                        Text(toast)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: Capsule())
                            .padding(.top, 12)
                        Spacer()
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(.easeInOut(duration: 0.16), value: session.transientToast)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(WindowAccessor { win in
            if hostedWindow !== win {
                hostedWindow = win
                syncTrafficLightMetrics(for: win)
                applyInitialWindowSizeIfReady(for: win)
            }
        })
        .onChange(of: session.codecStatus.width) { _, newW in
            if newW > 0 {
                applyInitialWindowSizeIfReady(for: hostedWindow)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { note in
            if let win = note.object as? NSWindow, win === hostedWindow, !isFullScreen {
                ViewerWindowSizeStore.save(size: win.frame.size, for: session.id)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            if let win = note.object as? NSWindow, win === hostedWindow {
                isFullScreen = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            if let win = note.object as? NSWindow, win === hostedWindow {
                isFullScreen = false
                syncTrafficLightMetrics(for: win)
            }
        }
        .onDisappear {
            onDisconnect()
        }
        .onChange(of: session.isClosed) { _, closed in
            if closed {
                dismissWindow(id: "viewer", value: session.id)
            }
        }
    }

    private func closeViewer() {
        onDisconnect()
        dismissWindow(id: "viewer", value: session.id)
    }

    private func applyInitialWindowSizeIfReady(for win: NSWindow?) {
        guard let win, !appliedInitialSize, !isFullScreen else { return }
        let visible = (win.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var targetSize: CGSize?
        if let saved = ViewerWindowSizeStore.load(for: session.id) {
            let w = min(visible.width * 0.96, max(800, saved.width))
            let h = min(visible.height * 0.96, max(520, saved.height))
            targetSize = CGSize(width: w, height: h)
            appliedInitialSize = true
        } else if session.codecStatus.width > 0 && session.codecStatus.height > 0 {
            let aspect = Double(session.codecStatus.width) / Double(session.codecStatus.height)
            var contentH = min(820.0, Double(visible.height) * 0.72)
            var contentW = contentH * aspect
            let maxW = Double(visible.width) * 0.88
            if contentW > maxW {
                contentW = maxW
                contentH = contentW / aspect
            }
            let totalW = max(800.0, contentW.rounded())
            let totalH = max(520.0, (contentH + Double(barHeight)).rounded())
            targetSize = CGSize(width: totalW, height: totalH)
            appliedInitialSize = true
        }

        guard let size = targetSize else { return }
        var frame = win.frame
        let centerX = frame.midX
        let centerY = frame.midY
        frame.size = size
        frame.origin.x = min(max(visible.minX, centerX - size.width / 2), visible.maxX - size.width)
        frame.origin.y = min(max(visible.minY, centerY - size.height / 2), visible.maxY - size.height)
        win.setFrame(frame, display: true)
        syncTrafficLightMetrics(for: win)
    }

    private func syncTrafficLightMetrics(for win: NSWindow?) {
        guard let win,
              let closeBtn = win.standardWindowButton(.closeButton),
              let zoomBtn = win.standardWindowButton(.zoomButton),
              let contentView = win.contentView else { return }
        let zoomFrame = zoomBtn.convert(zoomBtn.bounds, to: contentView)
        let closeFrame = closeBtn.convert(closeBtn.bounds, to: contentView)
        let distFromTop = contentView.bounds.height - closeFrame.midY
        if distFromTop > 8 && distFromTop < 40 {
            barHeight = max(32, distFromTop * 2)
        }
        trafficLightClearance = max(84, zoomFrame.maxX + 18)
    }

    private var viewerTitleBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 14) {
                HStack(spacing: 8) {
                    StatusDot(active: session.sessionState == "connected", color: .green)
                    Text(session.machine.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                }
                .padding(.leading, isFullScreen ? 16 : trafficLightClearance)

                if session.showHUD && session.codecStatus.width > 0 {
                    Divider()
                        .frame(height: 12)
                        .opacity(0.35)

                    HStack(spacing: 14) {
                        metricItem("帧率", "\(Int(session.renderFps.rounded())) FPS")
                        metricItem("分辨率", "\(session.codecStatus.width)×\(session.codecStatus.height)")
                        metricItem("码率", String(format: "%.1fM", session.stats.rxMbps > 0 ? session.stats.rxMbps : session.stats.targetBitrateMbps))
                        metricItem("延迟", session.stats.rttMs > 0 && session.stats.rttMs < 1.0 ? "<1ms" : String(format: "%.0fms", session.stats.rttMs))
                        if session.stats.lossPct > 0.05 {
                            metricItem("丢包", String(format: "%.1f%%", session.stats.lossPct))
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
            .allowsHitTesting(false)

            Spacer(minLength: 12)

            HStack(spacing: 6) {
                Menu {
                    if session.remoteDisplays.count > 1 {
                        Picker("显示器 (⌃⌥1~9)", selection: Binding(
                            get: { session.activeRemoteDisplayID },
                            set: { session.selectRemoteDisplay($0) }
                        )) {
                            ForEach(Array(session.remoteDisplays.enumerated()), id: \.element.id) { idx, d in
                                let hk = idx < 9 ? "  ⌃⌥\(idx + 1)" : ""
                                Text("\(d.name)\(hk)").tag(d.id)
                            }
                        }
                        Divider()
                    }
                    Section("码率") {
                        Picker("码率", selection: Binding(
                            get: { session.currentBitrateChoice },
                            set: { session.setBitrateChoice($0) }
                        )) {
                            Text("自动自适应").tag(0)
                            Text("10 Mbps").tag(10)
                            Text("20 Mbps").tag(20)
                            Text("35 Mbps").tag(35)
                            Text("50 Mbps").tag(50)
                            Text("80 Mbps").tag(80)
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                    Divider()
                    Section("分辨率") {
                        Picker("分辨率", selection: Binding(
                            get: { session.currentResolutionChoice },
                            set: { session.setResolutionChoice($0) }
                        )) {
                            Text(session.resolutionTitle(for: "hidpi_100")).tag("hidpi_100")
                            Text(session.resolutionTitle(for: "hidpi_75")).tag("hidpi_75")
                            Text(session.resolutionTitle(for: "1x_100")).tag("1x_100")
                            Text(session.resolutionTitle(for: "1x_75")).tag("1x_75")
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                    Divider()
                    Section("目标帧率") {
                        Picker("目标帧率", selection: Binding(
                            get: { session.qualityConfig.targetFps },
                            set: { session.setTargetFps($0) }
                        )) {
                            Text("30 FPS").tag(UInt32(30))
                            Text("60 FPS").tag(UInt32(60))
                            Text("90 FPS").tag(UInt32(90))
                            Text("120 FPS").tag(UInt32(120))
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                    Divider()
                    Toggle("10-bit 色彩", isOn: Binding(
                        get: { session.qualityConfig.prefer10bit },
                        set: { _ in session.toggle10BitColor() }
                    ))
                    Picker("缩放", selection: $session.videoScaleMode) {
                        ForEach(VideoScaleMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    Toggle("Wi-Fi 平滑 (Pacing)", isOn: Binding(
                        get: { session.qualityConfig.wifiPacing },
                        set: { v in
                            var cfg = session.qualityConfig
                            cfg.wifiPacing = v
                            session.applyQualityConfig(cfg)
                            session.showToast(v ? "已开启 Wi-Fi 突发平滑" : "已关闭 Wi-Fi 突发平滑")
                        }
                    ))
                } label: {
                    titleBarIcon("slider.horizontal.3")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help("画质与显示器")

                Button {
                    session.toggleInputControl()
                } label: {
                    titleBarIcon(
                        session.inputControlEnabled ? "cursorarrow.click.2" : "hand.raised.slash",
                        active: session.inputControlEnabled
                    )
                }
                .buttonStyle(.plain)
                .help(session.inputControlEnabled ? "键鼠控制已开启" : "键鼠控制已暂停")

                Button {
                    session.toggleAudio()
                } label: {
                    titleBarIcon(
                        session.audioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                        active: session.audioEnabled
                    )
                }
                .buttonStyle(.plain)
                .help(session.audioEnabled ? "声音已开启" : "声音已静音")

                Menu {
                    Menu("发送快捷键") {
                        Button("⌘ Tab  切换应用") { session.sendShortcut(keyCode: 48, flags: [.command], label: "⌘ Tab") }
                        Button("⌘ Space  Spotlight") { session.sendShortcut(keyCode: 49, flags: [.command], label: "⌘ Space") }
                        Button("⌃ ↑  调度中心") { session.sendShortcut(keyCode: 126, flags: [.control], label: "⌃ ↑") }
                        Divider()
                        Button("⌘ W  关闭窗口") { session.sendShortcut(keyCode: 13, flags: [.command], label: "⌘ W") }
                        Button("⌘ Q  退出应用") { session.sendShortcut(keyCode: 12, flags: [.command], label: "⌘ Q") }
                        Button("⌘ ⌥ Esc  强制退出") { session.sendShortcut(keyCode: 53, flags: [.command, .option], label: "⌘ ⌥ Esc") }
                        Button("⌃ ⌘ Q  锁屏") { session.sendShortcut(keyCode: 12, flags: [.control, .command], label: "⌃ ⌘ Q") }
                    }
                    Toggle("快捷键透传", isOn: Binding(
                        get: { session.captureShortcuts },
                        set: { _ in session.toggleCaptureShortcuts() }
                    ))
                    Divider()
                    Toggle("本地零延迟光标", isOn: Binding(
                        get: { session.localCursorEnabled },
                        set: { _ in session.toggleLocalCursor() }
                    ))
                    Toggle("双向剪贴板", isOn: Binding(
                        get: { session.clipboardSyncEnabled },
                        set: { _ in session.toggleClipboardSync() }
                    ))
                    Toggle("远端防窥黑屏", isOn: Binding(
                        get: { session.remotePrivacyActive },
                        set: { _ in session.toggleRemotePrivacyScreen() }
                    ))
                    Divider()
                    Button {
                        session.pickAndSendFiles()
                    } label: {
                        Label("发送文件 / 文件夹", systemImage: "arrow.up.doc")
                    }
                    Button {
                        session.requestKeyframe()
                    } label: {
                        Label("刷新画面", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Toggle("顶部状态指标", isOn: $session.showHUD)
                    Divider()
                    Button {
                        hostedWindow?.toggleFullScreen(nil)
                    } label: {
                        Label("全屏 (⌃⌘F)", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                } label: {
                    titleBarIcon("ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help("更多选项")

                Divider()
                    .frame(height: 14)
                    .opacity(0.35)
                    .padding(.horizontal, 2)

                Button {
                    closeViewer()
                } label: {
                    Text("断开")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.red.opacity(0.88), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("断开连接")
            }
            .padding(.trailing, 12)
        }
        .frame(height: barHeight)
        .background {
            TitleBarInteractionView()
                .background(.bar)
        }
        .overlay(alignment: .bottom) {
            Divider().opacity(0.25)
        }
    }

    private func titleBarIcon(_ name: String, active: Bool = true) -> some View {
        Image(systemName: name)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(active ? Color.primary : Color.secondary)
            .frame(width: 28, height: 24)
            .contentShape(Rectangle())
    }

    private func metricItem(_ label: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.secondary)
        }
        .fixedSize()
    }
}

/// Persists each remote device's last user-resized viewer window size.
private enum ViewerWindowSizeStore {
    private static let key = "com.taildesk.viewerWindowSizes.v1"

    static func load(for deviceKey: String) -> CGSize? {
        guard let dict = UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]],
              let entry = dict[deviceKey],
              let w = entry["w"], let h = entry["h"],
              w >= 400, h >= 300 else {
            return nil
        }
        return CGSize(width: w, height: h)
    }

    static func save(size: CGSize, for deviceKey: String) {
        guard size.width >= 400, size.height >= 300 else { return }
        var dict = (UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]]) ?? [:]
        dict[deviceKey] = ["w": Double(size.width.rounded()), "h": Double(size.height.rounded())]
        UserDefaults.standard.set(dict, forKey: key)
    }
}

/// Exposes the exact owning `NSWindow` for multi-window viewer scenes.
private struct WindowAccessor: NSViewRepresentable {
    var onResolve: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async {
            if let win = v.window {
                onResolve(win)
            }
        }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let win = nsView.window {
                onResolve(win)
            }
        }
    }
}

/// Restores native macOS titlebar drag and double-click zoom/minimize behavior on hiddenTitleBar windows.
private struct TitleBarInteractionView: NSViewRepresentable {
    func makeNSView(context: Context) -> DragZoomView {
        DragZoomView()
    }

    func updateNSView(_ nsView: DragZoomView, context: Context) {}

    final class DragZoomView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else {
                super.mouseDown(with: event)
                return
            }
            if event.clickCount == 2 {
                let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
                switch action {
                case "Minimize":
                    window.performMiniaturize(nil)
                case "None":
                    break
                default:
                    window.performZoom(nil)
                }
            } else {
                window.performDrag(with: event)
            }
        }
    }
}
