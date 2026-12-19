import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep app & host service alive in the MenuBarExtra when the main window is closed.
        false
    }
}

@main
struct TailDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()

    var body: some Scene {
        Window("TailDesk", id: "main") {
            MainContentView(state: appState)
                .frame(minWidth: 920, minHeight: 620)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {}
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
                Text(L10n.t("Session ended", "会话已结束"))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 420, minHeight: 280)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .restorationBehavior(.disabled)

        MenuBarExtra {
            TailDeskMenuBarContent(state: appState)
        } label: {
            Image(nsImage: menuBarIcon.nsImage(size: 16))
        }
    }

    private var menuBarIcon: HugeIcon {
        if appState.isHosting && appState.sessionState == "connected" {
            return .monitorDot
        }
        if appState.isHosting {
            return .radio
        }
        if !appState.sessions.isEmpty {
            return .display
        }
        return .macMini
    }
}

private struct TailDeskMenuBarContent: View {
    @Bindable var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        Section {
            Text(statusLine)
                .font(.caption)
            if let ip = state.localInfo.ips.first, state.isHosting {
                Text("\(ip):\(String(state.hostPort))")
                    .font(.caption.monospaced())
            }
        }

        Divider()

        Button(state.isHosting ? L10n.t("Stop Host Service", "停止被控服务") : L10n.t("Start Host Service", "开启被控服务")) {
            state.toggleHosting()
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

        Divider()

        Button(L10n.t("Open Main Window", "打开主窗口")) {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "main")
        }

        Divider()

        Button(L10n.t("Quit TailDesk", "退出 TailDesk")) {
            state.stopHosting()
            state.disconnectAllSessions()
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
