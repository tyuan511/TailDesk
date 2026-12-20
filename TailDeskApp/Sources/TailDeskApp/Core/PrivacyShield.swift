import AppKit
import CoreGraphics
import Foundation

/// Covers every local display with a pure-black privacy shield window whose `sharingType`
/// is `.none`, so ScreenCaptureKit continues capturing the real desktop while onlookers
/// physically in front of the host see only black.
/// Press `Esc` twice locally at any time to dismiss.
@MainActor
final class PrivacyShield {
    private var windows: [NSWindow] = []
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var lastEscAt: TimeInterval = 0
    private(set) var isActive = false
    var onDismissedLocally: (() -> Void)?

    func setActive(_ active: Bool) {
        if active {
            show()
        } else {
            hide()
        }
    }

    func show() {
        hide()
        isActive = true

        for screen in NSScreen.screens {
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
                screen: screen
            )
            win.backgroundColor = .black
            win.isOpaque = true
            win.level = .screenSaver
            win.ignoresMouseEvents = true
            win.sharingType = .none
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

            let label = NSTextField(labelWithString: L10n.t("TailDesk Privacy Screen · Press Esc twice to exit", "TailDesk 防窥黑屏 · 双击 Esc 退出"))
            label.textColor = NSColor.white.withAlphaComponent(0.14)
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false

            let content = NSView(frame: screen.frame)
            content.wantsLayer = true
            content.layer?.backgroundColor = NSColor.black.cgColor
            content.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                label.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -28),
            ])
            win.contentView = content
            win.orderFrontRegardless()
            windows.append(win)
        }

        let handler: (NSEvent) -> Void = { [weak self] ev in
            let flags = ev.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Double-tap Esc (keyCode 53) within 0.45s to dismiss
            if ev.keyCode == 53 && flags.isEmpty {
                let now = ProcessInfo.processInfo.systemUptime
                Task { @MainActor in
                    guard let self else { return }
                    if now - self.lastEscAt <= 0.45 {
                        self.lastEscAt = 0
                        self.hide()
                        self.onDismissedLocally?()
                    } else {
                        self.lastEscAt = now
                    }
                }
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { ev in
            handler(ev)
            return ev
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handler)
    }

    func hide() {
        isActive = false
        for win in windows {
            win.orderOut(nil)
        }
        windows.removeAll()
        if let m = localMonitor {
            NSEvent.removeMonitor(m)
            localMonitor = nil
        }
        if let m = globalMonitor {
            NSEvent.removeMonitor(m)
            globalMonitor = nil
        }
    }

    /// Triggers standard macOS lock screen via Accessibility CGEvent (`Ctrl+Cmd+Q`).
    static func lockHostScreen() {
        let flags: CGEventFlags = [.maskControl, .maskCommand]
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: 12 /* Q */, keyDown: true) {
            down.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: kTailDeskInjectedEventTag)
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(keyboardEventSource: nil, virtualKey: 12 /* Q */, keyDown: false) {
            up.flags = flags
            up.setIntegerValueField(.eventSourceUserData, value: kTailDeskInjectedEventTag)
            up.post(tap: .cghidEventTap)
        }
    }
}
