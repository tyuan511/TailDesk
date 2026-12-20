import AppKit
import SwiftUI
@preconcurrency import UserNotifications

/// Compact floating HUD bar shown on the host Mac while being remotely controlled,
/// letting the local user see who is connected, toggle read-only mode, toggle privacy screen,
/// or immediately disconnect with one click.
@MainActor
final class HostControlBarController {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<HostControlBarView>?

    var onToggleViewOnly: (() -> Void)?
    var onTogglePrivacy: (() -> Void)?
    var onToggleInputLock: (() -> Void)?
    var onDisconnect: (() -> Void)?

    func show(peerName: String, viewOnly: Bool, privacyActive: Bool, inputLocked: Bool = false) {
        let view = HostControlBarView(
            peerName: peerName,
            viewOnly: viewOnly,
            privacyActive: privacyActive,
            inputLocked: inputLocked,
            onToggleViewOnly: { [weak self] in self?.onToggleViewOnly?() },
            onTogglePrivacy: { [weak self] in self?.onTogglePrivacy?() },
            onToggleInputLock: { [weak self] in self?.onToggleInputLock?() },
            onDisconnect: { [weak self] in self?.onDisconnect?() }
        )

        if let panel, let hv = hostingView {
            hv.rootView = view
            panel.orderFrontRegardless()
            return
        }

        let hv = NSHostingView(rootView: view)
        let size = NSSize(width: 540, height: 42)
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.minY + 26
        )

        let p = NSPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.sharingType = .none // Keep local control bar invisible to remote ScreenCaptureKit stream!
        p.contentView = hv
        p.orderFrontRegardless()

        self.panel = p
        self.hostingView = hv
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
        hostingView = nil
    }

    static func postConnectionNotification(peerName: String, viewOnly: Bool) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = L10n.t("TailDesk Remote Session", "TailDesk 远程会话已连接")
            content.body = viewOnly
                ? L10n.t("\(peerName) is viewing this Mac (Read-Only).", "「\(peerName)」正在观看此 Mac（仅限只读）。")
                : L10n.t("\(peerName) is now controlling this Mac.", "「\(peerName)」已连入并正在控制此 Mac。")
            content.sound = .default
            let req = UNNotificationRequest(identifier: "taildesk.connect.\(UUID().uuidString)", content: content, trigger: nil)
            center.add(req, withCompletionHandler: nil)
        }
    }
}

private struct HostControlBarView: View {
    let peerName: String
    let viewOnly: Bool
    let privacyActive: Bool
    let inputLocked: Bool
    let onToggleViewOnly: () -> Void
    let onTogglePrivacy: () -> Void
    let onToggleInputLock: () -> Void
    let onDisconnect: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(viewOnly ? Color.orange : Color.green)
                .frame(width: 8, height: 8)

            Text(viewOnly
                ? L10n.t("Viewed by \(peerName) (Read-Only)", "正在被 \(peerName) 观看（只读）")
                : L10n.t("Controlled by \(peerName)", "正在被 \(peerName) 远程控制"))
                .font(.caption.weight(.semibold))
                .lineLimit(1)

            Spacer(minLength: 4)

            Button(action: onToggleInputLock) {
                Text(inputLocked ? L10n.t("Unlock: Esc twice", "解锁：双击 Esc") : L10n.t("Lock Keys", "锁本地键鼠"))
                    .font(.caption2.weight(.medium))
            }
            .buttonStyle(.glass)
            .controlSize(.small)

            Button(action: onToggleViewOnly) {
                Text(viewOnly ? L10n.t("Allow Input", "允许操控") : L10n.t("View Only", "切只读"))
                    .font(.caption2.weight(.medium))
            }
            .buttonStyle(.glass)
            .controlSize(.small)

            Button(action: onTogglePrivacy) {
                Text(privacyActive ? L10n.t("Unblank", "取消黑屏") : L10n.t("Privacy", "黑屏"))
                    .font(.caption2.weight(.medium))
            }
            .buttonStyle(.glass)
            .controlSize(.small)

            Button(action: onDisconnect) {
                Text(L10n.t("Disconnect", "断开"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.red.opacity(0.9), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(width: 540, height: 42)
        .glassEffect(.regular, in: Capsule())
    }
}

/// Pending incoming session approval request when Host Access Policy is `.askEveryTime`.
struct PendingSessionApproval: Identifiable, Sendable {
    let id: String
    let clientName: String
    let clientDeviceID: String
    let viaTailscale: Bool
}

enum SessionApprovalDecision: Sendable {
    case allowFull
    case allowViewOnly
    case deny
}
