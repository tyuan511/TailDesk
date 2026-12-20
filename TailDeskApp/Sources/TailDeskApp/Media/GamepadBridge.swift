import Foundation
import GameController

enum GamepadMappingProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case gamingWASD = "wasd_mouse"
    case desktopControl = "desktop"
    case platformerArrows = "arrows"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gamingWASD: L10n.t("Gaming (WASD + Mouse Look)", "游戏模式（WASD + 右摇杆视角）")
        case .desktopControl: L10n.t("Desktop (Cursor + Scroll)", "桌面模式（左摇杆指针 + 右摇杆滚动）")
        case .platformerArrows: L10n.t("2D / Arcade (Arrows + Action)", "动作 / 横版（方向键 + 功能键）")
        }
    }
}

/// Captures local Xbox / DualSense / Switch Pro / MFi `GCController` inputs on the client Mac
/// and translates them into ultra-low-latency `RemoteInputEvent`s (zero kernel drivers required).
@MainActor
final class GamepadBridge {
    var enabled: Bool = false {
        didSet {
            if enabled { startPolling() } else { stopPolling() }
        }
    }
    var profile: GamepadMappingProfile = .gamingWASD {
        didSet { releaseAllMapped() }
    }
    var sensitivity: Double = 1.0
    var onInputEvent: ((RemoteInputEvent) -> Void)?
    var onControllersChanged: (([String]) -> Void)?

    private var timer: Timer?
    private var pressedKeys: Set<UInt16> = []
    private var pressedMouse: Set<Int> = []
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    var connectedControllerNames: [String] {
        GCController.controllers().map { $0.vendorName ?? L10n.t("Game Controller", "游戏手柄") }
    }

    init() {
        let nc = NotificationCenter.default
        observers.append(
            nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.onControllersChanged?(self.connectedControllerNames)
                }
            }
        )
        observers.append(
            nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.releaseAllMapped()
                    self.onControllersChanged?(self.connectedControllerNames)
                }
            }
        )
    }

    func stop() {
        enabled = false
        stopPolling()
    }

    private func startPolling() {
        stopPolling()
        GCController.startWirelessControllerDiscovery(completionHandler: nil)
        // 120 Hz low-latency polling for crisp analog stick look & button edges
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollTick()
            }
        }
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
        GCController.stopWirelessControllerDiscovery()
        releaseAllMapped()
    }

    private func pollTick() {
        guard enabled, let ctrl = GCController.controllers().first, let pad = ctrl.extendedGamepad else { return }
        let deadzone: Float = 0.18
        let lx = abs(pad.leftThumbstick.xAxis.value) > deadzone ? pad.leftThumbstick.xAxis.value : 0
        let ly = abs(pad.leftThumbstick.yAxis.value) > deadzone ? pad.leftThumbstick.yAxis.value : 0
        let rx = abs(pad.rightThumbstick.xAxis.value) > deadzone ? pad.rightThumbstick.xAxis.value : 0
        let ry = abs(pad.rightThumbstick.yAxis.value) > deadzone ? pad.rightThumbstick.yAxis.value : 0

        switch profile {
        case .gamingWASD:
            // Left stick -> WASD (W=13, A=0, S=1, D=2)
            syncKey(13, pressed: ly > 0.35)
            syncKey(1, pressed: ly < -0.35)
            syncKey(0, pressed: lx < -0.35)
            syncKey(2, pressed: lx > 0.35)
            // Right stick -> smooth relative mouse look
            if rx != 0 || ry != 0 {
                let speed = 14.0 * sensitivity
                let dx = Double(rx) * Double(abs(rx)) * speed
                let dy = Double(-ry) * Double(abs(ry)) * speed
                onInputEvent?(.mouseMoveDelta(dx: dx, dy: dy))
            }
            // Triggers -> Left/Right mouse clicks
            syncMouse(0, pressed: pad.rightTrigger.value > 0.4)
            syncMouse(1, pressed: pad.leftTrigger.value > 0.4)
            // Face & shoulder buttons
            syncKey(49 /* Space */, pressed: pad.buttonA.isPressed)
            syncKey(8 /* C */, pressed: pad.buttonB.isPressed)
            syncKey(15 /* R */, pressed: pad.buttonX.isPressed)
            syncKey(14 /* E */, pressed: pad.buttonY.isPressed)
            syncKey(12 /* Q */, pressed: pad.leftShoulder.isPressed)
            syncKey(48 /* Tab */, pressed: pad.rightShoulder.isPressed)
            syncKey(56 /* Shift */, pressed: pad.leftThumbstickButton?.isPressed == true)
            syncKey(53 /* Esc */, pressed: pad.buttonMenu.isPressed)
            // D-Pad -> 1/2/3/4
            syncKey(18, pressed: pad.dpad.up.isPressed)
            syncKey(19, pressed: pad.dpad.right.isPressed)
            syncKey(20, pressed: pad.dpad.down.isPressed)
            syncKey(21, pressed: pad.dpad.left.isPressed)

        case .desktopControl:
            if lx != 0 || ly != 0 {
                let speed = 12.0 * sensitivity
                onInputEvent?(.mouseMoveDelta(dx: Double(lx) * speed, dy: Double(-ly) * speed))
            }
            if rx != 0 || ry != 0 {
                onInputEvent?(.scroll(dx: Double(-rx) * 10.0, dy: Double(ry) * 14.0, continuous: true))
            }
            syncMouse(0, pressed: pad.buttonA.isPressed || pad.rightTrigger.value > 0.4)
            syncMouse(1, pressed: pad.buttonB.isPressed || pad.leftTrigger.value > 0.4)
            syncMouse(3, pressed: pad.leftShoulder.isPressed)
            syncMouse(4, pressed: pad.rightShoulder.isPressed)
            syncKey(49 /* Space */, pressed: pad.buttonX.isPressed)
            syncKey(36 /* Return */, pressed: pad.buttonY.isPressed)
            syncKey(53 /* Esc */, pressed: pad.buttonMenu.isPressed)

        case .platformerArrows:
            // Left stick / D-pad -> Arrows (Up=126, Down=125, Left=123, Right=124)
            syncKey(126, pressed: ly > 0.35 || pad.dpad.up.isPressed)
            syncKey(125, pressed: ly < -0.35 || pad.dpad.down.isPressed)
            syncKey(123, pressed: lx < -0.35 || pad.dpad.left.isPressed)
            syncKey(124, pressed: lx > 0.35 || pad.dpad.right.isPressed)
            syncKey(49 /* Space */, pressed: pad.buttonA.isPressed)
            syncKey(6 /* Z */, pressed: pad.buttonB.isPressed)
            syncKey(7 /* X */, pressed: pad.buttonX.isPressed)
            syncKey(8 /* C */, pressed: pad.buttonY.isPressed)
            syncKey(56 /* Shift */, pressed: pad.leftShoulder.isPressed || pad.leftTrigger.value > 0.4)
            syncKey(36 /* Return */, pressed: pad.rightShoulder.isPressed || pad.rightTrigger.value > 0.4)
            syncKey(53 /* Esc */, pressed: pad.buttonMenu.isPressed)
        }
    }

    private func syncKey(_ keyCode: UInt16, pressed: Bool) {
        if pressed && !pressedKeys.contains(keyCode) {
            pressedKeys.insert(keyCode)
            onInputEvent?(.keyDown(keyCode: keyCode, flags: 0))
        } else if !pressed && pressedKeys.contains(keyCode) {
            pressedKeys.remove(keyCode)
            onInputEvent?(.keyUp(keyCode: keyCode, flags: 0))
        }
    }

    private func syncMouse(_ button: Int, pressed: Bool) {
        if pressed && !pressedMouse.contains(button) {
            pressedMouse.insert(button)
            onInputEvent?(.mouseDown(button: button, x: 0, y: 0, clickCount: 1, relative: true))
        } else if !pressed && pressedMouse.contains(button) {
            pressedMouse.remove(button)
            onInputEvent?(.mouseUp(button: button, x: 0, y: 0, clickCount: 1, relative: true))
        }
    }

    private func releaseAllMapped() {
        for kc in pressedKeys {
            onInputEvent?(.keyUp(keyCode: kc, flags: 0))
        }
        pressedKeys.removeAll()
        for btn in pressedMouse {
            onInputEvent?(.mouseUp(button: btn, x: 0, y: 0, clickCount: 1, relative: true))
        }
        pressedMouse.removeAll()
    }
}
