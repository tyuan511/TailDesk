import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let state: AppState
    private var termSource: DispatchSourceSignal?

    override init() {
        UpdateInstaller.waitForPreviousInstance()
        state = AppState()
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if state.isLoginWindowHost {
            NSApp.setActivationPolicy(.prohibited)
            for win in NSApp.windows {
                win.close()
            }
            signal(SIGTERM, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
            src.setEventHandler { [weak self] in
                self?.state.stopHosting()
                NSApp.terminate(nil)
            }
            src.resume()
            termSource = src
            return
        }
        state.applyDockIconPolicy()
        if state.isBackgroundLaunch {
            for win in NSApp.windows where win.title == "TailDesk" {
                win.close()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep app & host service alive in the MenuBarExtra when the main window is closed.
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Always restore physical speaker mute, input blocker, and finalize recordings on ⌘Q / Dock Quit / logout.
        let canInstall = state.canInstallUpdate
        state.stopHosting()
        state.disconnectAllSessions()
        state.updater.finishOnQuit(canInstall: canInstall)
    }
}

@main
struct TailDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private var appState: AppState { appDelegate.state }

    var body: some Scene {
        Window("TailDesk", id: "main") {
            MainContentView(state: appState)
                .frame(minWidth: 920, minHeight: 620)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 720)
        .commands {
            CommandGroup(after: .appInfo) {
                CheckUpdateCommand(state: appState)
            }
            CommandGroup(replacing: .newItem) {
                QuickConnectMenuCommand(state: appState)
            }
        }

        WindowGroup(L10n.t("Remote Desktop", "远程桌面"), id: "viewer", for: String.self) { $sessionID in
            if let sid = sessionID, let session = appState.sessions[sid] {
                RemoteViewerView(
                    session: session,
                    onDisconnect: {
                        appState.closeSession(id: sid)
                    }
                )
                .frame(minWidth: 800, minHeight: 520)
                .navigationTitle(session.machine.name)
            } else {
                EndedSessionDismissView(sessionID: sessionID)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .restorationBehavior(.disabled)

        MenuBarExtra {
            TailDeskMenuBarContent(state: appState)
        } label: {
            TailDeskMenuBarLabel()
        }
    }
}

/// Menu bar glyph: monochrome 1:1 template circle with hollow cutout cursor matching the app icon.
private struct TailDeskMenuBarLabel: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(nsImage: HugeIcon.menuBarBrandImage(size: 17))
            .renderingMode(.template)
            .onReceive(NotificationCenter.default.publisher(for: .tailDeskOpenMainWindow)) { _ in
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
            }
    }
}

private struct CheckUpdateCommand: View {
    let state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if state.supportsUpdates {
            Button(state.updater.release == nil
                   ? L10n.t("Check for Updates…", "检查更新…")
                   : L10n.t("View Update…", "查看更新…")) {
                state.selectedSection = .settings
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
                if state.updater.release == nil { state.updater.check() }
            }
        }
    }
}

private struct QuickConnectMenuCommand: View {
    @Bindable var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(L10n.t("Quick Connect…", "快速连接设备…")) {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "main")
            state.showQuickConnect = true
        }
        // Use ⇧⌘K instead of ⌘K so remote desktop apps (VS Code, Cursor, Slack, Notion) never lose ⌘K.
        .keyboardShortcut("k", modifiers: [.command, .shift])
    }
}

private struct EndedSessionDismissView: View {
    let sessionID: String?
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Text(L10n.t("Session ended", "会话已结束"))
            .foregroundStyle(.secondary)
            .frame(minWidth: 420, minHeight: 280)
            .onAppear {
                if let sid = sessionID {
                    dismissWindow(id: "viewer", value: sid)
                } else {
                    dismissWindow()
                }
            }
    }
}

private struct TailDeskMenuBarContent: View {
    @Bindable var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        Section {
            // Plain `Text` → standard menu font, rendered as a disabled (grey) info row,
            // matching the 13pt items below instead of a shrunken caption/monospaced mix.
            Text(statusLine)
            if let ip = state.localInfo.ips.first, state.isHosting {
                Text("\(ip):\(String(state.hostPort))")
            }
        }

        Divider()

        let quickDevices = state.discoveredDevices.filter { $0.isOnline || !$0.machine.macAddress.isEmpty }.prefix(6)
        if !quickDevices.isEmpty {
            Section(L10n.t("Quick Connect", "快速连接")) {
                ForEach(Array(quickDevices)) { entry in
                    Button {
                        if entry.isOnline {
                            state.requestConnect(to: entry)
                            NSApp.activate(ignoringOtherApps: true)
                            openWindow(id: "main")
                        } else {
                            state.wakeDevice(entry.machine)
                        }
                    } label: {
                        let status = entry.isOnline
                            ? (entry.rttMs.map { String(format: "%.0fms", $0) } ?? L10n.t("Online", "在线"))
                            : L10n.t("Wake", "唤醒")
                        Text("\(entry.machine.isFavorite ? "★ " : "")\(entry.name) · \(status)")
                    }
                }
            }
            Divider()
        }

        Button(state.isHosting ? L10n.t("Stop Host Service", "停止被控服务") : L10n.t("Start Host Service", "开启被控服务")) {
            state.toggleHosting()
        }

        if state.isHosting && state.sessionState == "connected" {
            Button(state.hostSessionViewOnly ? L10n.t("Allow Remote Input", "恢复远端键鼠控制") : L10n.t("Switch to View-Only", "切换为仅限观看（只读）")) {
                state.toggleHostViewOnly()
            }
            Button(L10n.t("Disconnect Remote Controller", "断开当前远端控制")) {
                state.disconnectHostPeer()
            }
        }

        Toggle(L10n.t("Prevent Sleep While Hosting", "被控期间防休眠"), isOn: $state.preventSleepWhileHosting)
        Toggle(L10n.t("Mute Host Speakers", "被控期间静音本机"), isOn: $state.muteHostSpeaker)
        Toggle(L10n.t("Lock Screen on Disconnect", "断开后自动锁屏"), isOn: $state.autoLockOnDisconnect)
        Button(state.hostPrivacyActive ? L10n.t("Disable Privacy Screen", "关闭本机防窥黑屏") : L10n.t("Enable Privacy Screen", "开启本机防窥黑屏")) {
            state.toggleHostPrivacyShield()
        }
        Toggle(
            L10n.t("Launch at Login", "开机自启动"),
            isOn: Binding(
                get: { state.launchAtLogin },
                set: { state.setLaunchAtLogin($0) }
            )
        )
        Toggle(L10n.t("Show in Dock", "在 Dock 中显示图标"), isOn: $state.showDockIcon)

        Divider()

        CheckUpdateCommand(state: state)
        Button(L10n.t("Open Main Window", "打开主窗口")) {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "main")
        }

        Divider()

        Button(L10n.t("Quit TailDesk", "退出 TailDesk")) {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private var statusLine: String {
        if !state.sessions.isEmpty {
            return L10n.t("TailDesk · \(state.sessions.count) connected", "TailDesk · 已连接 \(state.sessions.count) 台设备")
        }
        if state.isHosting {
            return state.sessionState == "connected"
                ? L10n.t("TailDesk · Being Controlled", "TailDesk · 正在被控中")
                : L10n.t("TailDesk · Waiting for Connections", "TailDesk · 等待远端连接")
        }
        return L10n.t("TailDesk · Ready", "TailDesk · 就绪")
    }
}
