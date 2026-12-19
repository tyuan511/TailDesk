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

        MenuBarExtra {
            TailDeskMenuBarContent(state: appState)
        } label: {
            Image(systemName: menuBarIconName)
        }
    }

    private var menuBarIconName: String {
        if appState.isHosting && appState.sessionState == "connected" {
            return "desktopcomputer.and.arrow.down"
        }
        if appState.isHosting {
            return "antenna.radiowaves.left.and.right"
        }
        if appState.isViewingRemote {
            return "display"
        }
        return "macmini"
    }
}

private struct TailDeskMenuBarContent: View {
    @Bindable var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Section {
            Text(statusLine)
                .font(.caption)
            if let ip = state.localInfo.ips.first, state.isHosting {
                Text("\(ip):\(String(state.hostPort))")
                    .font(.caption.monospaced())
            }
        }

        Divider()

        Button(state.isHosting ? "停止被控服务" : "开启被控服务") {
            state.toggleHosting()
        }

        Toggle("被控期间防休眠", isOn: $state.preventSleepWhileHosting)
        Toggle(
            "开机自启动",
            isOn: Binding(
                get: { state.launchAtLogin },
                set: { state.setLaunchAtLogin($0) }
            )
        )

        Divider()

        Button("打开主窗口") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "main")
        }

        Divider()

        Button("退出 TailDesk") {
            state.stopHosting()
            state.disconnectSession()
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private var statusLine: String {
        if state.isHosting {
            return state.sessionState == "connected" ? "TailDesk · 正在被控中" : "TailDesk · 等待远端连接"
        }
        if state.isViewingRemote {
            return state.isReconnecting ? "TailDesk · 正在重连 \(state.activeRemoteName)" : "TailDesk · 已连接 \(state.activeRemoteName)"
        }
        return "TailDesk · 就绪"
    }
}
