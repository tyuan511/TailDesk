import AppKit
import SwiftUI

struct RemoteViewerView: View {
    @Bindable var session: RemoteSession
    var onDisconnect: () -> Void
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var isFullScreen = false
    @State private var fullScreenBarVisible = false
    @State private var fullScreenBarPinned = false
    @State private var hideBarTask: Task<Void, Never>?
    @State private var trafficLightMidY: CGFloat = 16
    @State private var trafficLightClearance: CGFloat = 82
    @State private var hostedWindow: NSWindow?
    @State private var appliedInitialSize = false
    @State private var showFileBrowser = false
    @State private var confirmRestart = false
    @Namespace private var toolbarGlassNS

    private let titlePillHeight: CGFloat = 28

    private var titleBarTopPadding: CGFloat {
        max(4, trafficLightMidY - titlePillHeight / 2)
    }

    private var titleBarBottomPadding: CGFloat {
        max(5, titleBarTopPadding)
    }

    private var titleBarTotalHeight: CGFloat {
        titleBarTopPadding + titlePillHeight + titleBarBottomPadding
    }

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        VStack(spacing: 0) {
            if !isFullScreen {
                viewerTitleBar
            }

            ZStack(alignment: .top) {
                Color(red: 0.04, green: 0.04, blue: 0.06)

                ViewerCanvasHost(
                    session: session,
                    isFullScreen: isFullScreen,
                    onTopEdgeHover: handleFullScreenTopHover
                )

                if isFullScreen && (fullScreenBarVisible || fullScreenBarPinned) {
                    viewerFullScreenBar
                        .padding(.horizontal, 18)
                        .padding(.top, 10)
                        .onHover { inside in
                            handleFullScreenTopHover(inside)
                        }
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                ViewerZoomPill(session: session)

                if session.isConnected && session.remoteScreenLocked && !session.remoteLockPromptDismissed && session.remoteCaptureErrorCode == nil {
                    ViewerRemoteUnlockOverlay(session: session)
                }

                if session.isReconnecting || session.remoteCaptureErrorCode != nil || (!session.hasDecodedFirstFrame && !session.remoteScreenLocked) {
                    ViewerConnectingOverlay(session: session, onClose: closeViewer)
                }

                if session.showStatsOverlay {
                    VStack {
                        HStack {
                            Spacer()
                            LatencyHUDView(session: session)
                                .padding(.top, isFullScreen && (fullScreenBarVisible || fullScreenBarPinned) ? 58 : 14)
                                .padding(.trailing, 14)
                        }
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)))
                }

                if session.showCollabDrawer {
                    VStack {
                        HStack {
                            Spacer()
                            CollaborationDrawerView(session: session) {
                                session.showCollabDrawer = false
                            }
                            .padding(.top, isFullScreen && (fullScreenBarVisible || fullScreenBarPinned) ? 58 : 14)
                            .padding(.trailing, 14)
                        }
                        Spacer()
                    }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }

                if let toast = session.transientToast {
                    VStack {
                        Text(toast)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .glassEffect(.regular, in: Capsule())
                            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                            .padding(.top, isFullScreen && (fullScreenBarVisible || fullScreenBarPinned) ? 58 : 14)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(.easeInOut(duration: 0.18), value: session.transientToast)
            .animation(.snappy(duration: 0.2), value: fullScreenBarVisible)
            .animation(.snappy(duration: 0.2), value: fullScreenBarPinned)
        }
        .ignoresSafeArea(.container, edges: isFullScreen ? .all : .top)
        .background(WindowAccessor { win in
            if hostedWindow !== win {
                hostedWindow = win
                win.tabbingIdentifier = "TailDeskViewer"
                win.tabbingMode = session.preferTabbedWindows ? .preferred : .disallowed
                win.titlebarAppearsTransparent = true
                syncTrafficLightMetrics(for: win)
                applyInitialWindowSizeIfReady(for: win)
            }
        })
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
            if let win = note.object as? NSWindow, win === hostedWindow {
                let visible = win.occlusionState.contains(.visible)
                session.setViewerIdle(!visible)
            }
        }
        .onChange(of: session.preferTabbedWindows) { _, preferTabs in
            hostedWindow?.tabbingMode = preferTabs ? .preferred : .disallowed
        }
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
                fullScreenBarVisible = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            if let win = note.object as? NSWindow, win === hostedWindow {
                isFullScreen = false
                fullScreenBarVisible = false
                hideBarTask?.cancel()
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
        .onChange(of: session.isConnected && !session.hostEnforcedViewOnly) { _, canControl in
            if !canControl { confirmRestart = false }
        }
        .alert(L10n.t("Restart \(session.machine.name)?", "重启「\(session.machine.name)」？"), isPresented: $confirmRestart) {
            Button(L10n.t("Cancel", "取消"), role: .cancel) {}
            Button(L10n.t("Restart", "重启"), role: .destructive) {
                guard session.isConnected && !session.hostEnforcedViewOnly else { return }
                session.sendRemotePowerAction("restart", label: L10n.t("Restart", "重启"))
            }
        } message: {
            Text(L10n.t("This will disconnect you. Someone may need to unlock FileVault or sign in locally before you can reconnect.",
                        "当前连接将断开。重启后，可能需要有人在远端解锁 FileVault 或登录，才能重新连接。"))
        }
        .sheet(isPresented: $showFileBrowser) {
            RemoteFileBrowserSheet(session: session)
        }
    }

    private func closeViewer() {
        hideBarTask?.cancel()
        onDisconnect()
        dismissWindow(id: "viewer", value: session.id)
    }

    private func handleFullScreenTopHover(_ hovering: Bool) {
        hideBarTask?.cancel()
        if hovering {
            fullScreenBarVisible = true
        } else if !fullScreenBarPinned {
            hideBarTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(700))
                if !Task.isCancelled && !fullScreenBarPinned {
                    fullScreenBarVisible = false
                }
            }
        }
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
            let totalH = max(520.0, (contentH + Double(titleBarTotalHeight)).rounded())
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
        let distFromTop = contentView.isFlipped ? closeFrame.midY : (contentView.bounds.height - closeFrame.midY)
        if distFromTop > 8 && distFromTop < 44 {
            trafficLightMidY = distFromTop
        }
        trafficLightClearance = max(78, zoomFrame.maxX + 12)
    }

    private var viewerTitleBar: some View {
        ZStack(alignment: .top) {
            TitleBarInteractionView()
                .background(.bar)

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    viewerIdentityCapsules
                        .padding(.leading, trafficLightClearance)
                        .allowsHitTesting(false)

                    Spacer(minLength: 10)

                    ViewerDisplayTabs(session: session)

                    viewerActionCapsules
                        .padding(.trailing, 10)
                }
                .padding(.top, titleBarTopPadding)
                .padding(.bottom, titleBarBottomPadding)
            }
        }
        .frame(height: titleBarTotalHeight)
        .overlay(alignment: .bottom) {
            Divider().opacity(0.18)
        }
    }

    private var viewerFullScreenBar: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                viewerIdentityCapsules
                Spacer(minLength: 10)
                ViewerDisplayTabs(session: session)
                viewerActionCapsules
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .shadow(color: .black.opacity(0.28), radius: 16, y: 6)
        }
    }

    @ViewBuilder
    private var viewerIdentityCapsules: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                StatusDot(
                    active: session.sessionState == "connected",
                    color: session.hostEnforcedViewOnly ? .orange : .green
                )
                Text(session.machine.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                if session.hostEnforcedViewOnly {
                    Text(L10n.t("View-Only", "仅限观看"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.orange.opacity(0.18), in: Capsule())
                }
                if session.isRecording {
                    HStack(spacing: 4) {
                        Circle().fill(.red).frame(width: 6, height: 6)
                        Text("REC")
                            .font(.caption2.monospaced().weight(.bold))
                            .foregroundStyle(.red)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.red.opacity(0.16), in: Capsule())
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 28)
            .glassEffect(.regular, in: Capsule())
            .glassEffectID("identity", in: toolbarGlassNS)

            ViewerTitleMetricsStrip(session: session, namespace: toolbarGlassNS)
        }
    }

    @ViewBuilder
    private var viewerActionCapsules: some View {
        HStack(spacing: 8) {
            if session.isConnected && session.remoteScreenLocked && session.remoteLockPromptDismissed {
                Button {
                    session.remoteLockPromptDismissed = false
                } label: {
                    HStack(spacing: 4) {
                        HugeIconView(.lock, size: 13)
                        Text(L10n.t("Unlock", "解锁"))
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.tint(.orange.opacity(0.28)).interactive(), in: Capsule())
                .glassEffectID("unlock", in: toolbarGlassNS)
                .help(L10n.t("Show Remote Unlock Card", "显示远程锁屏解锁卡片"))
            }

            HStack(spacing: 2) {
                Button {
                    session.toggleAudio()
                } label: {
                    ViewerTitleBarIcon(
                        icon: session.audioEnabled ? .volumeHigh : .volumeOff,
                        active: session.audioEnabled
                    )
                }
                .buttonStyle(.plain)
                .help(session.audioEnabled ? L10n.t("Audio enabled", "声音已开启") : L10n.t("Audio muted", "声音已静音"))

                ViewerVideoDisplayMenu(session: session, hostedWindow: hostedWindow)

                ViewerMoreOptionsMenu(
                    session: session,
                    hostedWindow: hostedWindow,
                    isFullScreen: isFullScreen,
                    fullScreenBarPinned: $fullScreenBarPinned,
                    showFileBrowser: $showFileBrowser,
                    confirmRestart: $confirmRestart
                )
            }
            .padding(.horizontal, 3)
            .frame(height: 28)
            .glassEffect(.regular.interactive(), in: Capsule())
            .glassEffectID("controls", in: toolbarGlassNS)

            Button {
                closeViewer()
            } label: {
                Text(L10n.t("Disconnect", "断开"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(.red.opacity(0.82)).interactive(), in: Capsule())
            .glassEffectID("disconnect", in: toolbarGlassNS)
            .help(L10n.t("Disconnect", "断开连接"))
        }
    }
}

/// Floating Liquid Glass connection / reconnection card matching the remote unlock card language.
private struct ViewerConnectingOverlay: View {
    @Bindable var session: RemoteSession
    var onClose: () -> Void

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        let isPermissionError = (session.remoteCaptureErrorCode == "screen_permission_denied")
        let hasCaptureError = (session.remoteCaptureErrorCode != nil)
        VStack {
            Spacer()
            VStack(spacing: 16) {
                VStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: isPermissionError
                                        ? [Color.orange.opacity(0.22), Color.orange.opacity(0.08)]
                                        : [Color.primary.opacity(0.11), Color.primary.opacity(0.05)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        Circle()
                            .strokeBorder(
                                isPermissionError ? Color.orange.opacity(0.32) : Color.primary.opacity(0.12),
                                lineWidth: 0.75
                            )

                        if isPermissionError {
                            HugeIconView(.shieldKey, size: 20)
                                .foregroundStyle(.orange)
                        } else if hasCaptureError {
                            HugeIconView(.alert, size: 20)
                                .foregroundStyle(.orange)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    .frame(width: 44, height: 44)

                    VStack(spacing: 5) {
                        Text(isPermissionError
                            ? L10n.t("Remote Mac Needs Screen Recording", "远端 Mac 缺少屏幕录制权限")
                            : (hasCaptureError
                                ? L10n.t("Remote Screen Capture Failed", "远端屏幕采集启动失败")
                                : (session.remoteHostUpdating
                                    ? L10n.t("Updating \(session.machine.name)…", "等待 \(session.machine.name) 更新重启…")
                                    : (session.isReconnecting
                                        ? L10n.t("Reconnecting to \(session.machine.name)…", "正在重新连接 \(session.machine.name)…")
                                        : L10n.t("Connecting to \(session.machine.name)…", "正在连接 \(session.machine.name)…")))))
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(1)

                        if isPermissionError {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(L10n.t("On \(session.machine.name), fix macOS Screen Recording TCC:", "请在「\(session.machine.name)」上按以下步骤授权："))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.primary.opacity(0.88))
                                Text(L10n.t("1. Open System Settings → Privacy & Security → Screen & System Audio Recording.", "1. 打开「系统设置 → 隐私与安全性 → 录屏与系统录音」。"))
                                Text(L10n.t("2. If TailDesk is listed, remove it with \"−\" and re-add /Applications/TailDesk.app (or run the reset command).", "2. 若已有 TailDesk，选中点「−」删除后重新添加（或运行重置命令）。"))
                                Text(L10n.t("3. Fully quit and reopen TailDesk on that Mac, then click Retry.", "3. 完全退出并重新打开远端 TailDesk，再点下方「重试」。"))
                            }
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        } else {
                            Text(session.remoteCaptureErrorMessage ?? session.sessionMessage)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .multilineTextAlignment(.center)
                        }
                    }
                }

                if isPermissionError {
                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            Button {
                                session.requestHostRetryCapture()
                            } label: {
                                Text(L10n.t("Retry Capture", "重试画面"))
                                    .font(.system(size: 13, weight: .medium))
                                    .frame(maxWidth: .infinity, minHeight: 20)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.capsule)
                            .controlSize(.large)

                            Button {
                                onClose()
                            } label: {
                                Text(L10n.t("Close", "关闭"))
                                    .font(.system(size: 13, weight: .medium))
                                    .frame(maxWidth: .infinity, minHeight: 20)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                            .controlSize(.large)
                        }

                        Button {
                            session.copyScreenPermissionResetCommand()
                        } label: {
                            HStack(spacing: 5) {
                                HugeIconView(.copy, size: 12)
                                Text(L10n.t("Copy TCC Reset Command", "复制录屏 TCC 重置命令"))
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .frame(maxWidth: .infinity, minHeight: 18)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                        .help(AppState.screenPermissionResetCommand)
                    }
                } else {
                    HStack(spacing: 10) {
                        if hasCaptureError {
                            Button {
                                session.requestHostRetryCapture()
                            } label: {
                                Text(L10n.t("Retry", "重试"))
                                    .font(.system(size: 13, weight: .medium))
                                    .frame(maxWidth: .infinity, minHeight: 20)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.capsule)
                            .controlSize(.large)
                        } else if session.isReconnecting {
                            Button {
                                session.reconnectNow()
                            } label: {
                                Text(L10n.t("Reconnect Now", "立即重试"))
                                    .font(.system(size: 13, weight: .medium))
                                    .frame(maxWidth: .infinity, minHeight: 20)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.capsule)
                            .controlSize(.large)
                        }
                        Button {
                            onClose()
                        } label: {
                            Text(session.isReconnecting ? L10n.t("Cancel Reconnect", "取消重连") : L10n.t("Cancel", "取消连接"))
                                .font(.system(size: 13, weight: .medium))
                                .frame(maxWidth: .infinity, minHeight: 20)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 20)
            .frame(width: isPermissionError ? 378 : 332)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.24), radius: 22, y: 10)
            Spacer()
        }
    }
}

/// Floating Liquid Glass lock-screen unlock card shown when the connected host Mac is locked
/// or sitting at the macOS Login Window. Supports one-click Keychain unlock, auto-unlock,
/// and inline password entry with optional Keychain persistence.
private struct ViewerRemoteUnlockOverlay: View {
    @Bindable var session: RemoteSession
    @State private var manualPassword: String = ""
    @State private var manualUsername: String = ""
    @State private var saveToKeychain: Bool = true
    @State private var enableAutoUnlock: Bool = true
    @State private var showManualEntry: Bool = false
    @State private var hoverClose: Bool = false

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        VStack {
            Spacer()
            VStack(spacing: 16) {
                VStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.primary.opacity(0.11),
                                        Color.primary.opacity(0.05),
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)

                        if session.isUnlockingRemote {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            HugeIconView(.lock, size: 20)
                                .foregroundStyle(.primary.opacity(0.88))
                        }
                    }
                    .frame(width: 44, height: 44)

                    VStack(spacing: 4) {
                        Text(session.remoteIsLoginWindow
                            ? L10n.t("Remote Mac is at Login Window", "远端 Mac 处于登录界面")
                            : L10n.t("Remote Screen is Locked", "远端屏幕已锁定"))
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(1)

                        HStack(spacing: 5) {
                            if session.remoteSystemServiceInstalled {
                                StatusDot(active: true, color: .green)
                            }
                            Text(session.remoteSystemServiceInstalled
                                ? L10n.t("Encrypted remote unlock ready", "加密远程解锁已就绪")
                                : L10n.t("Stream resumes automatically after unlock", "解锁后将自动恢复桌面画面"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 2)

                if session.hostEnforcedViewOnly {
                    unlockNoticeBanner(
                        icon: .eye,
                        tint: .orange,
                        text: L10n.t("View-Only session cannot unlock the remote Mac.", "当前为只读模式，无法执行远程解锁。")
                    )
                } else if !session.remoteUnlockAllowed {
                    unlockNoticeBanner(
                        icon: .settings,
                        tint: .secondary,
                        text: L10n.t("Enable \"Allow Remote Screen Unlock\" in Settings → Host on the remote Mac.", "请在被控端「设置 → 被控端」中开启「允许受信任设备远程解锁锁屏」。")
                    )
                } else if session.isUnlockingRemote {
                    Text(L10n.t("Unlocking remote Mac…", "正在解锁远端 Mac…"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                } else if session.hasSavedUnlockPassword && !showManualEntry {
                    HStack(spacing: 10) {
                        Button {
                            showManualEntry = true
                        } label: {
                            Text(L10n.t("Enter Password", "手动输入"))
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, minHeight: 20)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)

                        Button {
                            session.unlockWithSavedCredential()
                        } label: {
                            HStack(spacing: 5) {
                                HugeIconView(.unlock, size: 13)
                                Text(L10n.t("Unlock with Keychain", "钥匙串解锁"))
                                    .lineLimit(1)
                            }
                            .font(.system(size: 13, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 20)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        if session.remoteIsLoginWindow {
                            unlockInputField {
                                TextField(
                                    L10n.t("Username (optional)", "用户名（可选，单用户可留空）"),
                                    text: $manualUsername
                                )
                                .textFieldStyle(.plain)
                                .font(.system(size: 13))
                            }
                        }

                        unlockInputField {
                            SecureField(
                                L10n.t("Mac login password", "输入被控端 Mac 登录密码"),
                                text: $manualPassword
                            )
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .onSubmit {
                                submitManual()
                            }
                        }

                        HStack(spacing: 14) {
                            Toggle(L10n.t("Save in Keychain", "记住到钥匙串"), isOn: $saveToKeychain)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            if saveToKeychain {
                                Toggle(L10n.t("Auto-Unlock", "下次自动解锁"), isOn: $enableAutoUnlock)
                                    .toggleStyle(.checkbox)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 2)

                        HStack(spacing: 10) {
                            if session.hasSavedUnlockPassword {
                                Button {
                                    showManualEntry = false
                                    manualPassword = ""
                                } label: {
                                    Text(L10n.t("Use Keychain", "返回钥匙串"))
                                        .font(.system(size: 13, weight: .medium))
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, minHeight: 20)
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.glass)
                                .buttonBorderShape(.capsule)
                                .controlSize(.large)
                            }

                            Button {
                                submitManual()
                            } label: {
                                HStack(spacing: 5) {
                                    HugeIconView(.unlock, size: 13)
                                    Text(L10n.t("Unlock", "立即解锁"))
                                        .lineLimit(1)
                                }
                                .font(.system(size: 13, weight: .medium))
                                .frame(maxWidth: .infinity, minHeight: 20)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.capsule)
                            .controlSize(.large)
                            .disabled(manualPassword.isEmpty)
                        }
                    }
                }

                if let err = session.remoteUnlockError {
                    unlockNoticeBanner(icon: .alert, tint: .red, text: err)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 20)
            .frame(width: 348)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                Button {
                    session.dismissRemoteLockPrompt()
                } label: {
                    HugeIconView(.cancel, size: 11)
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(Color.primary.opacity(hoverClose ? 0.10 : 0.0))
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .onHover { hoverClose = $0 }
                .help(L10n.t("Hide Unlock Card", "收起解锁卡片"))
                .padding(12)
            }
            .shadow(color: .black.opacity(0.28), radius: 24, y: 10)
            .animation(.snappy(duration: 0.2), value: showManualEntry)
            .animation(.snappy(duration: 0.2), value: session.isUnlockingRemote)
            Spacer()
        }
    }

    @ViewBuilder
    private func unlockInputField<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
    }

    @ViewBuilder
    private func unlockNoticeBanner(icon: HugeIcon, tint: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            HugeIconView(icon, size: 13)
                .foregroundStyle(tint)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(tint == .secondary ? Color.secondary : tint)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill((tint == .secondary ? Color.primary : tint).opacity(0.08))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder((tint == .secondary ? Color.primary : tint).opacity(0.16), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }

    private func submitManual() {
        let pwd = manualPassword
        let usr = manualUsername
        manualPassword = ""
        session.unlockWithManualPassword(
            username: usr,
            password: pwd,
            saveToKeychain: saveToKeychain,
            enableAutoUnlock: enableAutoUnlock
        )
    }
}

private struct ViewerTitleBarIcon: View {
    let icon: HugeIcon
    var active: Bool = true
    @State private var hovered = false

    var body: some View {
        HugeIconView(icon, size: 15)
            .foregroundStyle(active ? Color.primary : Color.secondary)
            .frame(width: 28, height: 24)
            .background(
                Capsule()
                    .fill(Color.primary.opacity(hovered ? 0.11 : 0.0))
            )
            .contentShape(Capsule())
            .onHover { hovered = $0 }
    }
}

/// Quick multi-display switcher tabs shown in the viewer titlebar whenever the host has 2+ displays.
private struct ViewerDisplayTabs: View {
    let session: RemoteSession
    @Namespace private var activeTabNS

    var body: some View {
        let displays = session.remoteDisplays
        if displays.count > 1 {
            HStack(spacing: 2) {
                ForEach(Array(displays.enumerated()), id: \.element.id) { idx, d in
                    let isSelected = (d.id == session.activeRemoteDisplayID)
                    let hotkey = idx < 9 ? "  ⌃⌥\(idx + 1)" : ""
                    Button {
                        guard !isSelected else { return }
                        session.selectRemoteDisplay(atIndex: idx)
                    } label: {
                        HStack(spacing: 4) {
                            HugeIconView(.computer, size: 12)
                            Text("\(idx + 1)")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                            if displays.count <= 3 || isSelected {
                                Text(d.name)
                                    .font(.caption2.weight(isSelected ? .semibold : .regular))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: 96, alignment: .leading)
                            }
                        }
                        .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.68))
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(Color.primary.opacity(0.14))
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                                    )
                                    .matchedGeometryEffect(id: "activeDisplayTab", in: activeTabNS)
                            }
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t(
                        "Display \(idx + 1): \(d.name) (\(d.width)×\(d.height) @ \(Int(d.refreshRate.rounded()))Hz)\(hotkey)",
                        "显示器 \(idx + 1)：\(d.name) (\(d.width)×\(d.height) @ \(Int(d.refreshRate.rounded()))Hz)\(hotkey)"
                    ))
                }
            }
            .padding(2)
            .frame(height: 28)
            .glassEffect(.regular.interactive(), in: Capsule())
            .animation(.snappy(duration: 0.22), value: session.activeRemoteDisplayID)
            .fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// Isolated from `RemoteViewerView` so 500ms stats / FPS ticks never invalidate toolbar `Menu` submenus.
private struct ViewerTitleMetricsStrip: View {
    let session: RemoteSession
    let namespace: Namespace.ID

    var body: some View {
        if session.showHUD && session.codecStatus.width > 0 {
            HStack(spacing: 11) {
                metricItem(L10n.t("FPS", "帧率"), "\(Int(session.renderFps.rounded()))")
                metricItem(L10n.t("RES", "分辨率"), "\(session.codecStatus.width)×\(session.codecStatus.height)")
                metricItem(L10n.t("RATE", "码率"), String(format: "%.1fM", session.stats.rxMbps > 0 ? session.stats.rxMbps : session.stats.targetBitrateMbps))
                metricItem(L10n.t("RTT", "延迟"), session.stats.rttMs > 0 && session.stats.rttMs < 1.0 ? "<1ms" : String(format: "%.0fms", session.stats.rttMs))
                if session.stats.lossPct > 0.05 {
                    metricItem(L10n.t("LOSS", "丢包"), String(format: "%.1f%%", session.stats.lossPct))
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 28)
            .glassEffect(.regular, in: Capsule())
            .glassEffectID("metrics", in: namespace)
        }
    }

    private func metricItem(_ label: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
        }
        .fixedSize()
    }
}

/// Isolated so remote cursor shape / zoom updates never re-evaluate the viewer titlebar and menus.
private struct ViewerCanvasHost: View {
    let session: RemoteSession
    let isFullScreen: Bool
    let onTopEdgeHover: (Bool) -> Void

    var body: some View {
        MetalVideoView(
            frameRelay: session.frameRelay,
            inputEnabled: session.inputControlEnabled && !session.hostEnforcedViewOnly,
            localCursorEnabled: session.localCursorEnabled,
            remoteCursorShape: session.remoteCursorShape,
            captureShortcuts: session.captureShortcuts,
            relativeMouseMode: session.relativeMouseMode,
            laserAnnotateMode: session.laserAnnotateMode,
            modifierRemap: session.modifierRemap,
            mouseSensitivity: session.mouseSensitivity,
            sharpnessLevel: session.sharpnessLevel,
            scaleMode: session.videoScaleMode,
            zoomScale: session.zoomScale,
            onInputEvent: { session.sendInput($0) },
            onFileDrop: { session.sendFiles($0) },
            onTopEdgeHover: { hovering in
                guard isFullScreen else { return }
                onTopEdgeHover(hovering)
            },
            onSelectDisplayIndex: { idx in
                session.selectRemoteDisplay(atIndex: idx)
            },
            onZoomChanged: { z in
                session.zoomScale = z
            },
            onEscapeShortcuts: {
                if session.captureShortcuts {
                    session.captureShortcuts = false
                    session.showToast(L10n.t("Shortcut capture exited (⌃⌥Esc)", "已退出系统快捷键透传（⌃⌥Esc）"))
                }
            },
            onShortcutTapPermissionNeeded: {
                session.showToast(L10n.t("Grant Accessibility to capture ⌘Tab / ⌘Space", "授予辅助功能权限可拦截 ⌘Tab / ⌘Space"))
            },
            onExitRelativeMouse: {
                if session.relativeMouseMode {
                    session.relativeMouseMode = false
                    session.showToast(L10n.t("Relative mouse released (⌃⌥Esc)", "已释放相对鼠标锁定（⌃⌥Esc）"))
                }
            },
            onLaserAnnotate: { action, x, y in
                session.sendLaserAnnotate(action: action, x: x, y: y)
            }
        )
    }
}

private struct ViewerZoomPill: View {
    let session: RemoteSession

    var body: some View {
        if session.zoomScale > 1.02 {
            VStack {
                Spacer()
                HStack(spacing: 8) {
                    Text(String(format: "%.0f%%", session.zoomScale * 100))
                        .font(.caption.monospacedDigit().weight(.semibold))
                    Button(L10n.t("Reset Zoom", "重置缩放")) {
                        session.zoomScale = 1.0
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassEffect(.regular, in: Capsule())
                .shadow(color: .black.opacity(0.22), radius: 12, y: 5)
                .padding(.bottom, 14)
            }
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

/// Isolated Video & Display toolbar menu so submenus stay open without flickering during live streaming.
private struct ViewerVideoDisplayMenu: View {
    @Bindable var session: RemoteSession
    let hostedWindow: NSWindow?

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        Menu {
            if session.remoteDisplays.count > 1 {
                Picker(L10n.t("Display (⌃⌥1–9)", "显示器 (⌃⌥1~9)"), selection: Binding(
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
            Menu(L10n.t("Quality Preset", "画质模式")) {
                ForEach(QualityPreset.allCases) { preset in
                    Button("\(preset.title) — \(preset.subtitle)") {
                        session.applyQualityPreset(preset)
                    }
                }
            }
            Menu(L10n.t("Resolution", "分辨率")) {
                Section(L10n.t("Current Display", "当前屏幕")) {
                    Picker(L10n.t("Current Display", "当前屏幕"), selection: Binding(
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
                Section(L10n.t("Virtual Display", "虚拟屏")) {
                    ForEach(VirtualDisplayPreset.allCases) { preset in
                        Toggle(preset.title, isOn: Binding(
                            get: { session.matchClientResolution && session.activeVirtualPreset == preset },
                            set: { enabled in
                                if enabled || session.activeVirtualPreset != preset {
                                    session.applyVirtualDisplayPreset(preset, window: hostedWindow)
                                }
                            }
                        ))
                    }
                    if session.matchClientResolution {
                        Divider()
                        Button(L10n.t("Restore Physical Display", "还原物理显示器")) {
                            session.toggleMatchClientResolution(for: hostedWindow)
                        }
                    }
                }
            }
            Picker(L10n.t("Frame Rate", "帧率"), selection: Binding(
                get: { session.qualityConfig.targetFps },
                set: { session.setTargetFps($0) }
            )) {
                Text("30 FPS").tag(UInt32(30))
                Text("60 FPS").tag(UInt32(60))
                Text("90 FPS").tag(UInt32(90))
                Text("120 FPS").tag(UInt32(120))
            }
            Picker(L10n.t("Scaling", "画面比例"), selection: $session.videoScaleMode) {
                ForEach(VideoScaleMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            Divider()
            Toggle(L10n.t("10-bit Color", "10-bit 色彩"), isOn: Binding(
                get: { session.qualityConfig.prefer10bit },
                set: { _ in session.toggle10BitColor() }
            ))
            Toggle(L10n.t("YUV 4:4:4 Chroma", "YUV 4:4:4 全色度"), isOn: Binding(
                get: { session.qualityConfig.prefer444 },
                set: { _ in session.toggle444Color() }
            ))
        } label: {
            ViewerTitleBarIcon(icon: .sliders)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help(L10n.t("Video & Display", "画质与显示器"))
    }
}

/// Isolated More Options toolbar menu — streamlined to essential actions with optimal defaults out of the box.
private struct ViewerMoreOptionsMenu: View {
    @Bindable var session: RemoteSession
    let hostedWindow: NSWindow?
    let isFullScreen: Bool
    @Binding var fullScreenBarPinned: Bool
    @Binding var showFileBrowser: Bool
    @Binding var confirmRestart: Bool

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        Menu {
            Button {
                showFileBrowser = true
            } label: {
                HugeLabel(L10n.t("Remote File Browser", "远端文件浏览器"), icon: .transfers, size: 14)
            }
            .disabled(!session.isConnected || session.hostEnforcedViewOnly)
            Button {
                session.pickAndSendFiles()
            } label: {
                HugeLabel(L10n.t("Send Files / Folders", "发送文件 / 文件夹"), icon: .fileUpload, size: 14)
            }
            .disabled(!session.isConnected || session.hostEnforcedViewOnly)
            Divider()
            Button {
                session.takeLocalScreenshot()
            } label: {
                HugeLabel(L10n.t("Save Screenshot", "截屏保存到桌面"), icon: .camera, size: 14)
            }
            Button {
                session.toggleRecording()
            } label: {
                HugeLabel(
                    session.isRecording ? L10n.t("Stop Recording", "停止录制") : L10n.t("Record Session (MP4)", "录制会话视频 (MP4)"),
                    icon: session.isRecording ? .stopCircle : .record,
                    size: 14
                )
            }
            Divider()
            Menu(L10n.t("Send Shortcut", "发送快捷键")) {
                Button(L10n.t("⌘ Tab  Switch App", "⌘ Tab  切换应用")) { session.sendShortcut(keyCode: 48, flags: [.command], label: "⌘ Tab") }
                Button("⌘ Space  Spotlight") { session.sendShortcut(keyCode: 49, flags: [.command], label: "⌘ Space") }
                Button(L10n.t("⌃ ↑  Mission Control", "⌃ ↑  调度中心")) { session.sendShortcut(keyCode: 126, flags: [.control], label: "⌃ ↑") }
                Divider()
                Button(L10n.t("⌘ ⌥ Esc  Force Quit", "⌘ ⌥ Esc  强制退出")) { session.sendShortcut(keyCode: 53, flags: [.command, .option], label: "⌘ ⌥ Esc") }
                Button(L10n.t("⌃ ⌘ Q  Lock Screen", "⌃ ⌘ Q  锁屏")) { session.sendShortcut(keyCode: 12, flags: [.control, .command], label: "⌃ ⌘ Q") }
                if !session.customMacros.isEmpty {
                    Divider()
                    ForEach(session.customMacros) { macro in
                        Button("\(macro.displayCombo)  \(macro.title)") {
                            session.sendCustomMacro(macro)
                        }
                    }
                }
            }
            .disabled(session.hostEnforcedViewOnly)
            Menu(L10n.t("Remote Power & Volume", "远端音量与电源")) {
                Button(L10n.t("Volume Up (+10%)", "调高远端音量 (+10%)")) { session.adjustRemoteVolume(delta: 0.1) }
                Button(L10n.t("Volume Down (-10%)", "调低远端音量 (-10%)")) { session.adjustRemoteVolume(delta: -0.1) }
                Divider()
                Button(L10n.t("Wake Remote Display", "唤醒远端显示器")) { session.sendRemotePowerAction("wake_display", label: L10n.t("Wake Display", "唤醒屏幕")) }
                Button(L10n.t("Lock Remote Screen", "锁定远端屏幕")) { session.sendRemotePowerAction("lock", label: L10n.t("Lock Screen", "锁屏")) }
                Button(L10n.t("Sleep Remote Mac", "让远端 Mac 休眠")) { session.sendRemotePowerAction("sleep", label: L10n.t("Sleep", "休眠")) }
                Button(L10n.t("Restart Remote Mac…", "重启远端 Mac…")) { confirmRestart = true }
                    .disabled(!session.isConnected || session.hostEnforcedViewOnly)
            }
            Menu(L10n.t("Privacy & Control", "隐私与控制")) {
                Toggle(L10n.t("Remote Privacy Screen", "远端防窥黑屏"), isOn: Binding(
                    get: { session.remotePrivacyActive },
                    set: { _ in session.toggleRemotePrivacyScreen() }
                ))
                Toggle(L10n.t("Lock Host Physical Input", "锁定被控端物理键鼠"), isOn: Binding(
                    get: { session.remoteInputLocked },
                    set: { _ in session.toggleRemoteInputLock() }
                ))
                Divider()
                Toggle(L10n.t("Input Control", "键鼠控制"), isOn: Binding(
                    get: { session.inputControlEnabled && !session.hostEnforcedViewOnly },
                    set: { _ in session.toggleInputControl() }
                ))
                .disabled(session.hostEnforcedViewOnly)
                Toggle(L10n.t("Relative Mouse Lock (⌃⌥Esc)", "相对鼠标锁定（⌃⌥Esc 退出）"), isOn: Binding(
                    get: { session.relativeMouseMode },
                    set: { _ in session.toggleRelativeMouseMode() }
                ))
                .disabled(session.hostEnforcedViewOnly)
            }
            Menu(L10n.t("Tools & Diagnostics", "工具与诊断")) {
                Toggle(L10n.t("Laser Pointer & Annotation", "激光笔 / 屏幕批注"), isOn: Binding(
                    get: { session.laserAnnotateMode },
                    set: { _ in session.toggleLaserAnnotate() }
                ))
                .disabled(session.hostEnforcedViewOnly)
                Toggle(L10n.t("Microphone Passthrough", "双向麦克风透传"), isOn: Binding(
                    get: { session.micPassthroughEnabled },
                    set: { _ in session.toggleMicPassthrough() }
                ))
                .disabled(!session.isConnected || session.hostEnforcedViewOnly)
                Button {
                    session.showCollabDrawer.toggle()
                    if session.showCollabDrawer { session.unreadChatCount = 0 }
                } label: {
                    HugeLabel(L10n.t("Chat & Clipboard History", "远程对话与剪贴板历史"), icon: .chat, size: 14)
                }
                Divider()
                Button {
                    session.requestKeyframe()
                } label: {
                    HugeLabel(L10n.t("Refresh Stream", "刷新画面"), icon: .reload, size: 14)
                }
                Toggle(L10n.t("Live Latency HUD", "延迟拆解监控浮层"), isOn: $session.showStatsOverlay)
            }
            Divider()
            if isFullScreen {
                Toggle(L10n.t("Pin Fullscreen Toolbar", "固定全屏顶部工具栏"), isOn: $fullScreenBarPinned)
            }
            Button {
                hostedWindow?.toggleFullScreen(nil)
            } label: {
                HugeLabel(L10n.t("Full Screen (⌃⌘F)", "全屏 (⌃⌘F)"), icon: .expand, size: 14)
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                ViewerTitleBarIcon(icon: .moreCircle)
                if session.unreadChatCount > 0 {
                    Circle()
                        .fill(.red)
                        .frame(width: 7, height: 7)
                        .offset(x: -3, y: 3)
                }
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help(L10n.t("More Options", "更多选项"))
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
