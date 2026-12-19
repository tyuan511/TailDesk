import AppKit
import CoreVideo
import Foundation
import Observation

@Observable
@MainActor
final class AppState {
    var selectedSection: SidebarSection = .machines
    var localInfo: LocalHostInfo = TailDeskBridge.localInfo()
    var machines: [MachineRecord] = []
    var tailscalePeers: [TailscalePeer] = []
    var probeResults: [String: ProbeResult] = [:]

    // Host mode
    var isHosting: Bool = false
    var hostPort: UInt16 = 7788
    var hostPin: String = ""
    var hostDisplays: [DisplayInfo] = []
    var hostActiveDisplayID: UInt32 = CGMainDisplayID()
    var hasScreenPermission: Bool = ScreenCaptureEngine.hasScreenCapturePermission()
    var hasAccessibilityPermission: Bool = InputInjector.hasAccessibilityPermission(prompt: false)

    // Client / Active session
    var sessionState: String = "idle"
    var sessionMessage: String = "就绪"
    var isViewingRemote: Bool = false
    var activeRemoteName: String = ""
    var activeRemoteHost: String = ""
    var remoteDisplays: [DisplayInfo] = []
    var activeRemoteDisplayID: UInt32 = 0
    var inputControlEnabled: Bool = true
    var showHUD: Bool = true

    // Quality & encoding
    var qualityConfig: QualityConfig = QualityPreset.auto.defaultConfig()
    var codecStatus: CodecStatus = CodecStatus()
    var lastBitrateUpdate: BitrateUpdate?
    var stats: SessionStats = SessionStats()
    var renderFps: Double = 0
    var encodeMs: Double = 0
    var decodeMs: Double = 0

    // Files
    var transfers: [FileTransferItem] = []
    var downloadDir: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Downloads/TailDesk"
    }()

    // Logs / toast
    var logs: [String] = []
    var errorBanner: String?

    let frameRelay = FrameRelay()

    private let bridge = TailDeskBridge()
    private let capture = ScreenCaptureEngine()
    private let encoder = HEVCEncoder()
    private let decoder = HEVCDecoder()
    private let injector = InputInjector()
    private let inputDecoder = JSONDecoder()
    private var captureTask: Task<Void, Never>?
    private var decodeFrameCount = 0
    private var fpsWindowStart = CFAbsoluteTimeGetCurrent()
    private var encodeMsWindow: Double = 0
    private var decodeMsWindow: Double = 0
    private var isHostRoleActive = false

    init() {
        let caps = encoder.probedCapabilities
        codecStatus.supports444 = caps.supports444
        codecStatus.supports10Bit = caps.supports10Bit
        codecStatus.hardwareAccelerated = caps.supportsHEVC

        machines = TailDeskBridge.loadMachines()
        bridge.setDownloadDir(path: downloadDir)
        bridge.setQuality(qualityConfig)
        wireCallbacks()
        Task {
            await refreshLocalDisplays()
            await refreshTailscaleAndProbes()
        }
    }

    private func wireCallbacks() {
        bridge.onState = { [weak self] state, msg in
            Task { @MainActor in
                guard let self else { return }
                self.sessionState = state
                self.sessionMessage = msg
                self.appendLog("[\(state)] \(msg)")
                if state == "connected" && self.isHostRoleActive {
                    self.startHostCaptureIfNeeded()
                } else if state == "disconnected" {
                    if self.isHostRoleActive {
                        self.captureTask?.cancel()
                        await self.capture.stop()
                    } else if self.isViewingRemote {
                        self.decoder.invalidate()
                    }
                }
            }
        }

        bridge.onKeyframeReq = { [weak self] in
            self?.encoder.requestKeyframe()
        }

        bridge.onBitrateUpdate = { [weak self] update in
            self?.encoder.updateBitrate(mbps: update.targetBitrateMbps, fps: update.targetFps)
            Task { @MainActor in
                self?.lastBitrateUpdate = update
            }
        }

        bridge.onVideoFrame = { [weak self] data, _, ptsUs in
            self?.decoder.decode(annexB: data, ptsUs: ptsUs)
        }

        bridge.onControlJSON = { [weak self] json in
            Task { @MainActor in
                self?.handleControlJSON(json)
            }
        }

        bridge.onInputJSON = { [weak self] json in
            guard let self, self.isHostRoleActive else { return }
            guard let data = json.data(using: .utf8),
                  let ev = try? self.inputDecoder.decode(RemoteInputEvent.self, from: data) else { return }
            self.injector.inject(ev)
        }

        bridge.onFileEventJSON = { [weak self] json in
            Task { @MainActor in
                self?.handleFileEventJSON(json)
            }
        }

        bridge.onStats = { [weak self] s in
            Task { @MainActor in
                self?.stats = s
            }
        }

        capture.onPixelBuffer = { [weak self] pb, pts in
            self?.encoder.encode(pixelBuffer: pb, pts: pts)
        }

        capture.onError = { [weak self] err in
            Task { @MainActor in
                self?.appendLog("采集错误: \(err)")
                self?.errorBanner = "屏幕采集异常: \(err)"
            }
        }

        encoder.onEncodedFrame = { [weak self] data, isKF, ptsUs, encMs in
            self?.bridge.sendHEVCFrame(data, ptsUs: ptsUs, isKeyframe: isKF)
            Task { @MainActor in
                guard let self else { return }
                self.encodeMsWindow = self.encodeMsWindow == 0 ? encMs : (self.encodeMsWindow * 0.8 + encMs * 0.2)
                self.encodeMs = (self.encodeMsWindow * 10).rounded() / 10
            }
        }

        encoder.onCodecInfo = { [weak self] info in
            Task { @MainActor in
                guard let self else { return }
                self.codecStatus = info
                if let json = self.encodeControlJSON([
                    "type": "codec_info",
                    "codec": info.codec,
                    "chroma": info.chroma,
                    "bit_depth": info.bitDepth,
                    "width": info.width,
                    "height": info.height,
                ]) {
                    self.bridge.sendControlJSON(json)
                }
            }
        }

        decoder.onDecodedFrame = { [weak self] pb, _, decMs in
            self?.frameRelay.render(pb)
            Task { @MainActor in
                guard let self else { return }
                self.decodeMsWindow = self.decodeMsWindow == 0 ? decMs : (self.decodeMsWindow * 0.8 + decMs * 0.2)
                self.decodeMs = (self.decodeMsWindow * 10).rounded() / 10
                self.decodeFrameCount += 1
                let now = CFAbsoluteTimeGetCurrent()
                let dt = now - self.fpsWindowStart
                if dt >= 0.5 {
                    self.renderFps = ((Double(self.decodeFrameCount) / dt) * 10).rounded() / 10
                    self.decodeFrameCount = 0
                    self.fpsWindowStart = now
                }
            }
        }

        decoder.onResolution = { [weak self] w, h in
            Task { @MainActor in
                self?.codecStatus.width = UInt32(w)
                self?.codecStatus.height = UInt32(h)
            }
        }
    }

    // MARK: - Permissions & Displays

    func refreshPermissions() {
        hasScreenPermission = ScreenCaptureEngine.hasScreenCapturePermission()
        hasAccessibilityPermission = InputInjector.hasAccessibilityPermission(prompt: false)
    }

    func requestScreenPermission() {
        hasScreenPermission = ScreenCaptureEngine.requestScreenCapturePermission()
    }

    func requestAccessibilityPermission() {
        hasAccessibilityPermission = InputInjector.hasAccessibilityPermission(prompt: true)
    }

    func refreshLocalDisplays() async {
        let list = await ScreenCaptureEngine.enumerateDisplays()
        hostDisplays = list
        if !list.contains(where: { $0.id == hostActiveDisplayID }), let first = list.first {
            hostActiveDisplayID = first.id
        }
        injector.activeDisplayID = hostActiveDisplayID
        bridge.setDisplays(list)
    }

    // MARK: - Machines & Tailscale

    func refreshTailscaleAndProbes() async {
        let peers = await Task.detached { TailDeskBridge.listTailscalePeers() }.value
        tailscalePeers = peers
        localInfo = TailDeskBridge.localInfo()

        // Seed saved machines from Tailscale peers only if list is empty.
        if machines.isEmpty {
            let remote = peers.filter { !$0.isSelf }
            if !remote.isEmpty {
                machines = remote.map {
                    MachineRecord(id: UUID().uuidString, name: $0.hostName, host: $0.ip, port: 7788, pin: "", notes: $0.os, lastConnectedAt: nil)
                }
                TailDeskBridge.saveMachines(machines)
            }
        }

        await probeAllMachines()
    }

    func probeAllMachines() async {
        let targets = machines
        await withTaskGroup(of: (String, ProbeResult).self) { group in
            for m in targets {
                group.addTask {
                    let res = TailDeskBridge.probeHost(host: m.host, port: m.port)
                    return (m.id, res)
                }
            }
            for await (id, res) in group {
                probeResults[id] = res
            }
        }
    }

    func addMachine(name: String, host: String, port: UInt16, pin: String, notes: String) {
        let rec = MachineRecord(
            id: UUID().uuidString,
            name: name.isEmpty ? host : name,
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: port,
            pin: pin,
            notes: notes,
            lastConnectedAt: nil
        )
        machines.append(rec)
        TailDeskBridge.saveMachines(machines)
        Task { await probeAllMachines() }
    }

    func addFromTailscale(_ peer: TailscalePeer) {
        if machines.contains(where: { $0.host == peer.ip }) { return }
        addMachine(name: peer.hostName, host: peer.ip, port: 7788, pin: "", notes: peer.os)
    }

    func removeMachine(_ rec: MachineRecord) {
        machines.removeAll { $0.id == rec.id }
        probeResults.removeValue(forKey: rec.id)
        TailDeskBridge.saveMachines(machines)
    }

    // MARK: - Host Mode

    func toggleHosting() {
        if isHosting {
            stopHosting()
        } else {
            startHosting()
        }
    }

    func startHosting() {
        refreshPermissions()
        isHostRoleActive = true
        bridge.setDisplays(hostDisplays)
        switch bridge.startHost(bindAddr: "0.0.0.0", port: hostPort, pin: hostPin) {
        case .success(let actualPort):
            hostPort = actualPort
            isHosting = true
            errorBanner = nil
            appendLog("被控服务已启动，监听 :\(actualPort)")
        case .failure(let err):
            isHosting = false
            isHostRoleActive = false
            errorBanner = "启动被控服务失败: \(err)"
        }
    }

    func stopHosting() {
        captureTask?.cancel()
        Task { await capture.stop() }
        encoder.invalidate()
        bridge.stopHost()
        isHosting = false
        isHostRoleActive = false
    }

    private func startHostCaptureIfNeeded() {
        captureTask?.cancel()
        let displayID = hostActiveDisplayID
        let cfg = qualityConfig
        captureTask = Task {
            do {
                await refreshLocalDisplays()
                let use10 = cfg.prefer10bit && codecStatus.supports10Bit
                let dims = try await capture.start(displayID: displayID, config: cfg, use10Bit: use10)
                injector.activeDisplayID = displayID
                encoder.configure(width: dims.width, height: dims.height, config: cfg)
                encoder.requestKeyframe()
                appendLog("开始采集显示器 \(displayID) (\(dims.width)×\(dims.height), \(use10 ? "10-bit P010" : "8-bit NV12"))")
                sendDisplaysToClient()
            } catch {
                errorBanner = "屏幕采集启动失败，请确认已授予屏幕录制权限: \(error.localizedDescription)"
            }
        }
    }

    func switchHostDisplay(to displayID: UInt32) {
        hostActiveDisplayID = displayID
        injector.activeDisplayID = displayID
        if isHosting && sessionState == "connected" {
            startHostCaptureIfNeeded()
        }
    }

    private func sendDisplaysToClient() {
        struct Payload: Encodable {
            let type = "displays"
            let displays: [DisplayInfo]
            let active_id: UInt32
        }
        if let data = try? JSONEncoder().encode(Payload(displays: hostDisplays, active_id: hostActiveDisplayID)),
           let str = String(data: data, encoding: .utf8) {
            bridge.sendControlJSON(str)
        }
    }

    // MARK: - Client Mode

    func connect(to machine: MachineRecord) {
        errorBanner = nil
        isHostRoleActive = false
        activeRemoteName = machine.name
        activeRemoteHost = machine.host
        remoteDisplays = []
        renderFps = 0
        decodeFrameCount = 0
        fpsWindowStart = CFAbsoluteTimeGetCurrent()

        if let idx = machines.firstIndex(where: { $0.id == machine.id }) {
            machines[idx].lastConnectedAt = UInt64(Date().timeIntervalSince1970)
            TailDeskBridge.saveMachines(machines)
        }

        let host = machine.host
        let port = machine.port
        let pin = machine.pin
        Task {
            let res = await Task.detached { [bridge] in
                bridge.connectClient(host: host, port: port, pin: pin)
            }.value
            switch res {
            case .success:
                isViewingRemote = true
                bridge.setQuality(qualityConfig)
                appendLog("已向 \(machine.name) (\(host):\(port)) 发起 WebRTC 会话")
            case .failure(let err):
                isViewingRemote = false
                errorBanner = "连接 \(machine.name) 失败: \(err)"
            }
        }
    }

    func disconnectSession() {
        isViewingRemote = false
        decoder.invalidate()
        bridge.disconnect()
        remoteDisplays = []
        sessionState = "idle"
        sessionMessage = "已断开"
    }

    func selectRemoteDisplay(_ displayID: UInt32) {
        activeRemoteDisplayID = displayID
        if let json = encodeControlJSON(["type": "select_display", "display_id": displayID]) {
            bridge.sendControlJSON(json)
        }
    }

    func applyQualityPreset(_ preset: QualityPreset) {
        let cfg = preset.defaultConfig()
        applyQualityConfig(cfg)
    }

    func applyQualityConfig(_ cfg: QualityConfig) {
        qualityConfig = cfg
        bridge.setQuality(cfg)
        if isHostRoleActive && sessionState == "connected" {
            Task {
                let use10 = cfg.prefer10bit && codecStatus.supports10Bit
                await capture.updateConfig(config: cfg, use10Bit: use10)
                let scale = max(0.5, min(1.0, cfg.scale))
                if let d = hostDisplays.first(where: { $0.id == hostActiveDisplayID }) {
                    encoder.configure(width: Int32(Double(d.width) * scale), height: Int32(Double(d.height) * scale), config: cfg)
                }
            }
        } else if isViewingRemote {
            struct Payload: Encodable {
                let type = "quality_config"
                let config: QualityConfig
            }
            if let data = try? JSONEncoder().encode(Payload(config: cfg)),
               let str = String(data: data, encoding: .utf8) {
                bridge.sendControlJSON(str)
            }
        }
    }

    func sendInput(_ event: RemoteInputEvent) {
        guard isViewingRemote, inputControlEnabled else { return }
        bridge.sendInput(event)
    }

    func sendFiles(_ urls: [URL]) {
        for url in urls {
            let path = url.path
            bridge.sendFile(path: path)
            appendLog("开始发送文件: \(url.lastPathComponent)")
        }
    }

    func pickAndSendFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "通过 WebRTC 发送"
        if panel.runModal() == .OK {
            sendFiles(panel.urls)
        }
    }

    func requestKeyframe() {
        bridge.requestKeyframe()
    }

    // MARK: - Control & File Events

    private func handleControlJSON(_ json: String) {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        switch type {
        case "displays":
            if let listData = try? JSONSerialization.data(withJSONObject: obj["displays"] ?? []),
               let list = try? JSONDecoder().decode([DisplayInfo].self, from: listData) {
                remoteDisplays = list
                if let active = obj["active_id"] as? NSNumber {
                    activeRemoteDisplayID = active.uint32Value
                } else if let first = list.first {
                    activeRemoteDisplayID = first.id
                }
            }
        case "select_display":
            if isHostRoleActive, let idNum = obj["display_id"] as? NSNumber {
                switchHostDisplay(to: idNum.uint32Value)
                sendDisplaysToClient()
            }
        case "quality_config":
            if isHostRoleActive,
               let cfgObj = obj["config"],
               let cfgData = try? JSONSerialization.data(withJSONObject: cfgObj),
               let cfg = try? JSONDecoder().decode(QualityConfig.self, from: cfgData) {
                applyQualityConfig(cfg)
            }
        case "codec_info":
            if let c = obj["codec"] as? String { codecStatus.codec = c }
            if let ch = obj["chroma"] as? String { codecStatus.chroma = ch }
            if let bd = obj["bit_depth"] as? NSNumber { codecStatus.bitDepth = bd.uint32Value }
            if let w = obj["width"] as? NSNumber { codecStatus.width = w.uint32Value }
            if let h = obj["height"] as? NSNumber { codecStatus.height = h.uint32Value }
        default:
            break
        }
    }

    private func handleFileEventJSON(_ json: String) {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String,
              let tidNum = obj["transfer_id"] as? NSNumber else { return }
        let tid = tidNum.uint64Value
        let dir = (obj["direction"] as? String) ?? "receive"
        let name = (obj["file_name"] as? String) ?? "file"

        if type == "progress" {
            let sent = (obj["transferred_bytes"] as? NSNumber)?.uint64Value ?? 0
            let total = (obj["total_bytes"] as? NSNumber)?.uint64Value ?? 0
            let speed = (obj["speed_mbps"] as? NSNumber)?.doubleValue ?? 0
            let item = FileTransferItem(
                id: tid, direction: dir, fileName: name,
                transferredBytes: sent, totalBytes: total, speedMbps: speed,
                completed: false, verified: false, savedPath: nil, error: nil
            )
            if let idx = transfers.firstIndex(where: { $0.id == tid }) {
                transfers[idx] = item
            } else {
                transfers.insert(item, at: 0)
            }
        } else if type == "completed" {
            let total = (obj["total_bytes"] as? NSNumber)?.uint64Value ?? 0
            let verified = (obj["verified"] as? Bool) ?? false
            let saved = obj["saved_path"] as? String
            let err = obj["error"] as? String
            let item = FileTransferItem(
                id: tid, direction: dir, fileName: name,
                transferredBytes: total, totalBytes: total, speedMbps: 0,
                completed: true, verified: verified, savedPath: saved, error: err
            )
            if let idx = transfers.firstIndex(where: { $0.id == tid }) {
                transfers[idx] = item
            } else {
                transfers.insert(item, at: 0)
            }
            if let err {
                appendLog("文件传输失败 \(name): \(err)")
            } else {
                appendLog("文件传输完成 \(name) (SHA-256: \(verified ? "已校验" : "未校验"))")
            }
        }
    }

    private func encodeControlJSON(_ dict: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func appendLog(_ line: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        logs.insert("[\(df.string(from: Date()))] \(line)", at: 0)
        if logs.count > 120 {
            logs.removeLast(logs.count - 120)
        }
    }
}
