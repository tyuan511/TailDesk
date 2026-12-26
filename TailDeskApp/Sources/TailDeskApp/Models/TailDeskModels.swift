import Foundation

enum HostAccessPolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    case autoAllow = "auto_allow"
    case viewOnly = "view_only"
    case askEveryTime = "ask_every_time"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .autoAllow: L10n.t("Allow Full Control", "自动允许完全控制")
        case .viewOnly: L10n.t("View-Only (Read Only)", "仅限观看（禁止操控）")
        case .askEveryTime: L10n.t("Ask Before Allowing", "每次连接弹窗确认")
        }
    }
}

struct RemoteFileEntry: Codable, Identifiable, Hashable, Sendable {
    var id: String { path }
    var name: String
    var path: String
    var isDirectory: Bool
    var size: UInt64
    var modifiedAt: UInt64
}

struct LatencyBreakdownSample: Sendable {
    var captureToEncodeMs: Double = 0
    var encodeToTxMs: Double = 0
    var networkMs: Double = 0
    var decodeMs: Double = 0
    var renderMs: Double = 0
    var totalE2EMs: Double = 0
    var timestamp: TimeInterval = 0
}

struct MachineRecord: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var host: String
    var port: UInt16
    var pin: String
    var notes: String
    var lastConnectedAt: UInt64?
    var alternateHosts: [String] = []
    var macAddress: String = ""
    var group: String = ""
    var isFavorite: Bool = false
    var preferredQuality: QualityConfig? = nil
    var preferredAudio: Bool? = nil
    var preferredCaptureShortcuts: Bool? = nil
    var preferredDisplayID: UInt32? = nil
    var matchClientResolution: Bool = false
    var preferredVirtualPreset: VirtualDisplayPreset? = nil
    var autoUnlockOnConnect: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, name, host, port, pin, notes
        case lastConnectedAt = "last_connected_at"
        case alternateHosts = "alternate_hosts"
        case macAddress = "mac_address"
        case group
        case isFavorite = "is_favorite"
        case preferredQuality = "preferred_quality"
        case preferredAudio = "preferred_audio"
        case preferredCaptureShortcuts = "preferred_capture_shortcuts"
        case preferredDisplayID = "preferred_display_id"
        case matchClientResolution = "match_client_resolution"
        case preferredVirtualPreset = "preferred_virtual_preset"
        case autoUnlockOnConnect = "auto_unlock_on_connect"
    }

    init(
        id: String,
        name: String,
        host: String,
        port: UInt16,
        pin: String,
        notes: String,
        lastConnectedAt: UInt64?,
        alternateHosts: [String] = [],
        macAddress: String = "",
        group: String = "",
        isFavorite: Bool = false,
        preferredQuality: QualityConfig? = nil,
        preferredAudio: Bool? = nil,
        preferredCaptureShortcuts: Bool? = nil,
        preferredDisplayID: UInt32? = nil,
        matchClientResolution: Bool = false,
        preferredVirtualPreset: VirtualDisplayPreset? = nil,
        autoUnlockOnConnect: Bool = false
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.pin = pin
        self.notes = notes
        self.lastConnectedAt = lastConnectedAt
        self.alternateHosts = alternateHosts
        self.macAddress = macAddress
        self.group = group
        self.isFavorite = isFavorite
        self.preferredQuality = preferredQuality
        self.preferredAudio = preferredAudio
        self.preferredCaptureShortcuts = preferredCaptureShortcuts
        self.preferredDisplayID = preferredDisplayID
        self.matchClientResolution = matchClientResolution
        self.preferredVirtualPreset = preferredVirtualPreset
        self.autoUnlockOnConnect = autoUnlockOnConnect
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(UInt16.self, forKey: .port)
        pin = try c.decodeIfPresent(String.self, forKey: .pin) ?? ""
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        lastConnectedAt = try c.decodeIfPresent(UInt64.self, forKey: .lastConnectedAt)
        alternateHosts = try c.decodeIfPresent([String].self, forKey: .alternateHosts) ?? []
        macAddress = try c.decodeIfPresent(String.self, forKey: .macAddress) ?? ""
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        preferredQuality = try c.decodeIfPresent(QualityConfig.self, forKey: .preferredQuality)
        preferredAudio = try c.decodeIfPresent(Bool.self, forKey: .preferredAudio)
        preferredCaptureShortcuts = try c.decodeIfPresent(Bool.self, forKey: .preferredCaptureShortcuts)
        preferredDisplayID = try c.decodeIfPresent(UInt32.self, forKey: .preferredDisplayID)
        matchClientResolution = try c.decodeIfPresent(Bool.self, forKey: .matchClientResolution) ?? false
        preferredVirtualPreset = try c.decodeIfPresent(VirtualDisplayPreset.self, forKey: .preferredVirtualPreset)
        autoUnlockOnConnect = try c.decodeIfPresent(Bool.self, forKey: .autoUnlockOnConnect) ?? false
    }
}

struct TailscalePeer: Codable, Identifiable, Hashable, Sendable {
    var id: String { ip }
    var hostName: String
    var dnsName: String
    var ip: String
    var os: String
    var online: Bool
    var isSelf: Bool

    enum CodingKeys: String, CodingKey {
        case hostName = "host_name"
        case dnsName = "dns_name"
        case ip, os, online
        case isSelf = "is_self"
    }
}

struct DisplayInfo: Codable, Identifiable, Hashable, Sendable {
    var id: UInt32
    var name: String
    var width: UInt32
    var height: UInt32
    var backingScale: Double
    var refreshRate: Double
    var isPrimary: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, width, height
        case backingScale = "backing_scale"
        case refreshRate = "refresh_rate"
        case isPrimary = "is_primary"
    }

    var resolutionLabel: String {
        "\(width)×\(height)"
    }
}

enum QualityPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case sharp = "sharp"
    case balanced = "balanced"
    case lowLatency = "low_latency"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: L10n.t("Auto Adaptive", "自动自适应")
        case .sharp: L10n.t("Ultra Sharp", "极致锐利")
        case .balanced: L10n.t("Balanced", "均衡流畅")
        case .lowLatency: L10n.t("Low Latency", "超低延迟")
        }
    }

    var subtitle: String {
        switch self {
        case .auto: L10n.t("TailLink real-time bitrate & scaling", "TailLink 实时自适应码率与分辨率")
        case .sharp: L10n.t("High bitrate priority with 10-bit HEVC", "高码率优先，启用 10-bit HEVC")
        case .balanced: L10n.t("Balanced quality and latency for daily work", "画质与延迟均衡，适合日常办公")
        case .lowLatency: L10n.t("Minimal queue depth for instant response", "极限压低队列与延迟，优先跟手")
        }
    }

    var icon: HugeIcon {
        switch self {
        case .auto: .magicWand
        case .sharp: .sparkles
        case .balanced: .sliders
        case .lowLatency: .flash
        }
    }

    func defaultConfig() -> QualityConfig {
        switch self {
        case .auto:
            QualityConfig(preset: .auto, maxBitrateMbps: 60, minBitrateMbps: 4, targetFps: 60, scale: 1.0, prefer444: false, prefer10bit: false, staticSharp: true, hidpi: true, wifiPacing: true)
        case .sharp:
            QualityConfig(preset: .sharp, maxBitrateMbps: 70, minBitrateMbps: 10, targetFps: 60, scale: 1.0, prefer444: false, prefer10bit: true, staticSharp: true, hidpi: true, wifiPacing: true)
        case .balanced:
            QualityConfig(preset: .balanced, maxBitrateMbps: 28, minBitrateMbps: 5, targetFps: 60, scale: 1.0, prefer444: false, prefer10bit: false, staticSharp: true, hidpi: true, wifiPacing: true)
        case .lowLatency:
            QualityConfig(preset: .lowLatency, maxBitrateMbps: 16, minBitrateMbps: 3, targetFps: 60, scale: 0.75, prefer444: false, prefer10bit: false, staticSharp: false, hidpi: false, wifiPacing: false)
        }
    }
}

struct QualityConfig: Codable, Equatable, Hashable, Sendable {
    var preset: QualityPreset
    var maxBitrateMbps: Double
    var minBitrateMbps: Double
    var targetFps: UInt32
    var scale: Double
    var prefer444: Bool
    var prefer10bit: Bool
    var staticSharp: Bool
    var hidpi: Bool
    var wifiPacing: Bool

    enum CodingKeys: String, CodingKey {
        case preset
        case maxBitrateMbps = "max_bitrate_mbps"
        case minBitrateMbps = "min_bitrate_mbps"
        case targetFps = "target_fps"
        case scale
        case prefer444 = "prefer_444"
        case prefer10bit = "prefer_10bit"
        case staticSharp = "static_sharp"
        case hidpi
        case wifiPacing = "wifi_pacing"
    }

    init(
        preset: QualityPreset,
        maxBitrateMbps: Double,
        minBitrateMbps: Double,
        targetFps: UInt32,
        scale: Double,
        prefer444: Bool,
        prefer10bit: Bool,
        staticSharp: Bool,
        hidpi: Bool = false,
        wifiPacing: Bool = true
    ) {
        self.preset = preset
        self.maxBitrateMbps = maxBitrateMbps
        self.minBitrateMbps = minBitrateMbps
        self.targetFps = targetFps
        self.scale = scale
        self.prefer444 = prefer444
        self.prefer10bit = prefer10bit
        self.staticSharp = staticSharp
        self.hidpi = hidpi
        self.wifiPacing = wifiPacing
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        preset = try c.decode(QualityPreset.self, forKey: .preset)
        maxBitrateMbps = try c.decode(Double.self, forKey: .maxBitrateMbps)
        minBitrateMbps = try c.decode(Double.self, forKey: .minBitrateMbps)
        targetFps = try c.decode(UInt32.self, forKey: .targetFps)
        scale = try c.decode(Double.self, forKey: .scale)
        prefer444 = try c.decode(Bool.self, forKey: .prefer444)
        prefer10bit = try c.decode(Bool.self, forKey: .prefer10bit)
        staticSharp = try c.decode(Bool.self, forKey: .staticSharp)
        hidpi = try c.decodeIfPresent(Bool.self, forKey: .hidpi) ?? false
        wifiPacing = try c.decodeIfPresent(Bool.self, forKey: .wifiPacing) ?? true
    }
}

enum ModifierRemapMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case none = "none"
    case swapCmdCtrl = "swap_cmd_ctrl"
    case swapCmdOpt = "swap_cmd_opt"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: L10n.t("Default (No Remap)", "默认键位（不映射）")
        case .swapCmdCtrl: L10n.t("Swap ⌘ Command ↔ ⌃ Control", "互换 ⌘ Command ↔ ⌃ Control")
        case .swapCmdOpt: L10n.t("Swap ⌘ Command ↔ ⌥ Option", "互换 ⌘ Command ↔ ⌥ Option")
        }
    }
}

enum SharpnessLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case off = "off"
    case auto = "auto"
    case crisp = "crisp"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: L10n.t("Off", "关闭")
        case .auto: L10n.t("Auto (Subtle)", "自动（柔和锐化）")
        case .crisp: L10n.t("Crisp Text (CAS+)", "文字增强（高清锐利）")
        }
    }
}

struct CustomShortcutMacro: Codable, Identifiable, Hashable, Sendable {
    var id: String = UUID().uuidString
    var title: String
    var keyCode: UInt16
    var modifiersRaw: UInt
    var displayCombo: String

    static let defaults: [CustomShortcutMacro] = [
        CustomShortcutMacro(title: "Screenshot Area", keyCode: 21 /* 4 */, modifiersRaw: (1 << 17) | (1 << 20), displayCombo: "⇧⌘4"),
        CustomShortcutMacro(title: "Hide Window", keyCode: 4 /* H */, modifiersRaw: (1 << 20), displayCombo: "⌘H"),
        CustomShortcutMacro(title: "Toggle Dock", keyCode: 2 /* D */, modifiersRaw: (1 << 19) | (1 << 20), displayCombo: "⌥⌘D"),
    ]
}

struct ChatMessageItem: Identifiable, Sendable {
    let id = UUID()
    let sender: String
    let text: String
    let isLocal: Bool
    let timestamp: Date
}

struct ClipboardHistoryItem: Identifiable, Sendable {
    let id = UUID()
    let kind: String // "text" | "rtf" | "image"
    let preview: String
    let fullText: String?
    let direction: String // "local" | "remote"
    let timestamp: Date
}

struct ConnectionAuditRecord: Codable, Identifiable, Sendable {
    var id: String = UUID().uuidString
    var peerName: String
    var direction: String // "incoming" | "outgoing"
    var pathType: String  // "LAN" | "Tailscale" | "Direct"
    var startedAt: UInt64
    var durationSeconds: UInt64
}

enum VirtualDisplayPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case matchLocal = "match_local"
    case fhd1080 = "1920x1080"
    case qhd1440 = "2560x1440"
    case retina1600 = "2560x1600"
    case uhd4k = "3840x2160"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .matchLocal: L10n.t("Match Local Screen (Auto)", "自动匹配本机屏幕比例")
        case .fhd1080: "1920×1080 (16:9 1x)"
        case .qhd1440: "2560×1440 (16:9 1x)"
        case .retina1600: "1920×1200 HiDPI (16:10 Retina)"
        case .uhd4k: "3840×2160 (4K HiDPI)"
        }
    }

    var dimensions: (width: UInt32, height: UInt32, hiDPI: Bool)? {
        switch self {
        case .matchLocal: nil
        case .fhd1080: (1920, 1080, false)
        case .qhd1440: (2560, 1440, false)
        case .retina1600: (1920, 1200, true) // 1920x1200 logical @2x = 3840x2400 Retina
        case .uhd4k: (1920, 1080, true)      // 1920x1080 logical @2x = 3840x2160 4K HiDPI
        }
    }
}

enum VideoScaleMode: String, CaseIterable, Identifiable, Sendable {
    case fit
    case fill
    case actual

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fit: L10n.t("Fit Window", "自适应窗口")
        case .fill: L10n.t("Stretch to Fill", "拉伸铺满窗口")
        case .actual: L10n.t("1:1 Native Pixels", "1:1 原生像素")
        }
    }

    var icon: HugeIcon {
        switch self {
        case .fit: .aspectRatio
        case .fill: .expand
        case .actual: .oneSquare
        }
    }
}

enum RemoteCursorShape: String, Codable, Sendable {
    case arrow
    case iBeam
    case pointingHand
    case crosshair
    case openHand
    case closedHand
    case resizeLR
    case resizeUD
    case notAllowed
    case contextualMenu
    case dragCopy
    case dragLink
    case disappearingItem
    case iBeamVertical
}

struct BitrateUpdate: Codable, Sendable {
    var targetBitrateMbps: Double
    var targetFps: UInt32
    var scale: Double
    var bweMbps: Double
    var lossPct: Double
    var rttMs: Double
    var reason: String

    enum CodingKeys: String, CodingKey {
        case targetBitrateMbps = "target_bitrate_mbps"
        case targetFps = "target_fps"
        case scale
        case bweMbps = "bwe_mbps"
        case lossPct = "loss_pct"
        case rttMs = "rtt_ms"
        case reason
    }
}

struct SessionStats: Codable, Sendable {
    var role: String = "idle"
    var state: String = "idle"
    var rttMs: Double = 0
    var bweMbps: Double = 0
    var txMbps: Double = 0
    var rxMbps: Double = 0
    var lossPct: Double = 0
    var targetBitrateMbps: Double = 0
    var keyframeRequests: UInt64 = 0
    var framesSent: UInt64 = 0
    var framesReceived: UInt64 = 0
    var controlOpen: Bool = false
    var inputOpen: Bool = false
    var filesOpen: Bool = false

    enum CodingKeys: String, CodingKey {
        case role, state
        case rttMs = "rtt_ms"
        case bweMbps = "bwe_mbps"
        case txMbps = "tx_mbps"
        case rxMbps = "rx_mbps"
        case lossPct = "loss_pct"
        case targetBitrateMbps = "target_bitrate_mbps"
        case keyframeRequests = "keyframe_requests"
        case framesSent = "frames_sent"
        case framesReceived = "frames_received"
        case controlOpen = "control_open"
        case inputOpen = "input_open"
        case filesOpen = "files_open"
    }
}

struct FileTransferItem: Identifiable, Sendable {
    let id: String
    let transferID: UInt64
    var sessionID: String? = nil
    var peerName: String? = nil
    var direction: String
    var fileName: String
    var transferredBytes: UInt64
    var totalBytes: UInt64
    var speedMbps: Double
    var completed: Bool
    var verified: Bool
    var savedPath: String?
    var error: String?
    var sourcePath: String? = nil
    var filePeer: String? = nil
    var confirmedResumeOffset: UInt64 = 0
    var createdAt: Date = Date()

    var progress: Double {
        guard totalBytes > 0 else { return completed ? 1.0 : 0.0 }
        return min(1.0, Double(transferredBytes) / Double(totalBytes))
    }

    var isSucceeded: Bool {
        completed && error == nil
    }

    var isFailed: Bool {
        completed && error != nil
    }

    var isActive: Bool {
        !completed
    }

    /// Local filesystem path for either a received file (`savedPath`) or a sent file (`sourcePath`).
    var localFilePath: String? {
        if direction == "receive", let saved = savedPath, !saved.isEmpty {
            return saved
        }
        if let src = sourcePath, !src.isEmpty {
            return src
        }
        return savedPath
    }

    var localFileExists: Bool {
        guard let path = localFilePath else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    var estimatedRemainingSeconds: Double? {
        guard !completed, totalBytes > transferredBytes, speedMbps > 0.05 else { return nil }
        let remainingBytes = Double(totalBytes - transferredBytes)
        let bytesPerSec = (speedMbps * 1_000_000.0) / 8.0
        guard bytesPerSec > 1 else { return nil }
        return remainingBytes / bytesPerSec
    }
}

struct CodecStatus: Sendable {
    var codec: String = "HEVC (H.265)"
    var chroma: String = "4:2:0"
    var bitDepth: UInt32 = 8
    var width: UInt32 = 0
    var height: UInt32 = 0
    var supports444: Bool = false
    var supports10Bit: Bool = false
    var hardwareAccelerated: Bool = true
}

struct LocalHostInfo: Codable, Sendable {
    var hostname: String
    var ips: [String]
    var version: String
    var arch: String
}

struct ProbeResult: Codable, Sendable {
    var ok: Bool
    var rttMs: Double?
    var error: String?
    var health: ProbeHealth?

    enum CodingKeys: String, CodingKey {
        case ok
        case rttMs = "rtt_ms"
        case error, health
    }
}

struct ProbeHealth: Codable, Sendable {
    var ok: Bool
    var name: String
    var version: String
    var arch: String
    var displays: [DisplayInfo]
    var pinRequired: Bool
    var deviceID: String

    enum CodingKeys: String, CodingKey {
        case ok, name, version, arch, displays
        case pinRequired = "pin_required"
        case deviceID = "device_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decode(Bool.self, forKey: .ok)
        name = try c.decode(String.self, forKey: .name)
        version = try c.decode(String.self, forKey: .version)
        arch = try c.decode(String.self, forKey: .arch)
        displays = try c.decode([DisplayInfo].self, forKey: .displays)
        pinRequired = try c.decode(Bool.self, forKey: .pinRequired)
        deviceID = try c.decodeIfPresent(String.self, forKey: .deviceID) ?? ""
    }
}

struct TrustedDevice: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var addedAt: UInt64
}

struct DiscoveredHostEntry: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var host: String
    var port: UInt16
    var deviceID: String
    var source: String
    var rttMs: Double?
    var pinRequired: Bool
    var isOnline: Bool
    var isSaved: Bool
    var isTrusted: Bool
    var machine: MachineRecord
}

enum SidebarSection: String, CaseIterable, Identifiable {
    case devices = "devices"
    case files = "files"
    case settings = "settings"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .devices: L10n.t("Devices", "设备")
        case .files: L10n.t("Transfers", "传输")
        case .settings: L10n.t("Settings", "设置")
        }
    }

    var icon: HugeIcon {
        switch self {
        case .devices: .computer
        case .files: .transfers
        case .settings: .settings
        }
    }
}

enum RemoteInputEvent: Codable, Sendable {
    case mouseMove(x: Double, y: Double)
    case mouseMoveDelta(dx: Double, dy: Double)
    case mouseDrag(button: Int, x: Double, y: Double)
    case mouseDown(button: Int, x: Double, y: Double, clickCount: Int, relative: Bool = false)
    case mouseUp(button: Int, x: Double, y: Double, clickCount: Int, relative: Bool = false)
    case scroll(dx: Double, dy: Double, continuous: Bool, phase: UInt32 = 0, momentumPhase: UInt32 = 0)
    case keyDown(keyCode: UInt16, flags: UInt64)
    case keyUp(keyCode: UInt16, flags: UInt64)
    case flagsChanged(keyCode: UInt16, flags: UInt64)
    case releaseAll

    enum CodingKeys: String, CodingKey {
        case type, x, y, button, clickCount, relative, dx, dy, continuous, phase, momentumPhase, keyCode, flags
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let t = try c.decode(String.self, forKey: .type)
        switch t {
        case "mouse_move":
            self = .mouseMove(x: try c.decode(Double.self, forKey: .x), y: try c.decode(Double.self, forKey: .y))
        case "mouse_move_delta":
            self = .mouseMoveDelta(dx: try c.decode(Double.self, forKey: .dx), dy: try c.decode(Double.self, forKey: .dy))
        case "mouse_drag":
            self = .mouseDrag(button: try c.decode(Int.self, forKey: .button), x: try c.decode(Double.self, forKey: .x), y: try c.decode(Double.self, forKey: .y))
        case "mouse_down":
            self = .mouseDown(
                button: try c.decode(Int.self, forKey: .button),
                x: try c.decode(Double.self, forKey: .x),
                y: try c.decode(Double.self, forKey: .y),
                clickCount: try c.decodeIfPresent(Int.self, forKey: .clickCount) ?? 1,
                relative: try c.decodeIfPresent(Bool.self, forKey: .relative) ?? false
            )
        case "mouse_up":
            self = .mouseUp(
                button: try c.decode(Int.self, forKey: .button),
                x: try c.decode(Double.self, forKey: .x),
                y: try c.decode(Double.self, forKey: .y),
                clickCount: try c.decodeIfPresent(Int.self, forKey: .clickCount) ?? 1,
                relative: try c.decodeIfPresent(Bool.self, forKey: .relative) ?? false
            )
        case "scroll":
            self = .scroll(
                dx: try c.decode(Double.self, forKey: .dx),
                dy: try c.decode(Double.self, forKey: .dy),
                continuous: try c.decodeIfPresent(Bool.self, forKey: .continuous) ?? true,
                phase: try c.decodeIfPresent(UInt32.self, forKey: .phase) ?? 0,
                momentumPhase: try c.decodeIfPresent(UInt32.self, forKey: .momentumPhase) ?? 0
            )
        case "key_down":
            self = .keyDown(keyCode: try c.decode(UInt16.self, forKey: .keyCode), flags: try c.decodeIfPresent(UInt64.self, forKey: .flags) ?? 0)
        case "key_up":
            self = .keyUp(keyCode: try c.decode(UInt16.self, forKey: .keyCode), flags: try c.decodeIfPresent(UInt64.self, forKey: .flags) ?? 0)
        case "flags_changed":
            self = .flagsChanged(keyCode: try c.decodeIfPresent(UInt16.self, forKey: .keyCode) ?? 0, flags: try c.decode(UInt64.self, forKey: .flags))
        case "release_all":
            self = .releaseAll
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown input event \(t)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .mouseMove(x, y):
            try c.encode("mouse_move", forKey: .type)
            try c.encode(x, forKey: .x)
            try c.encode(y, forKey: .y)
        case let .mouseMoveDelta(dx, dy):
            try c.encode("mouse_move_delta", forKey: .type)
            try c.encode(dx, forKey: .dx)
            try c.encode(dy, forKey: .dy)
        case let .mouseDrag(button, x, y):
            try c.encode("mouse_drag", forKey: .type)
            try c.encode(button, forKey: .button)
            try c.encode(x, forKey: .x)
            try c.encode(y, forKey: .y)
        case let .mouseDown(button, x, y, clickCount, relative):
            try c.encode("mouse_down", forKey: .type)
            try c.encode(button, forKey: .button)
            try c.encode(x, forKey: .x)
            try c.encode(y, forKey: .y)
            try c.encode(clickCount, forKey: .clickCount)
            if relative { try c.encode(true, forKey: .relative) }
        case let .mouseUp(button, x, y, clickCount, relative):
            try c.encode("mouse_up", forKey: .type)
            try c.encode(button, forKey: .button)
            try c.encode(x, forKey: .x)
            try c.encode(y, forKey: .y)
            try c.encode(clickCount, forKey: .clickCount)
            if relative { try c.encode(true, forKey: .relative) }
        case let .scroll(dx, dy, continuous, phase, momentumPhase):
            try c.encode("scroll", forKey: .type)
            try c.encode(dx, forKey: .dx)
            try c.encode(dy, forKey: .dy)
            try c.encode(continuous, forKey: .continuous)
            if phase != 0 { try c.encode(phase, forKey: .phase) }
            if momentumPhase != 0 { try c.encode(momentumPhase, forKey: .momentumPhase) }
        case let .keyDown(keyCode, flags):
            try c.encode("key_down", forKey: .type)
            try c.encode(keyCode, forKey: .keyCode)
            try c.encode(flags, forKey: .flags)
        case let .keyUp(keyCode, flags):
            try c.encode("key_up", forKey: .type)
            try c.encode(keyCode, forKey: .keyCode)
            try c.encode(flags, forKey: .flags)
        case let .flagsChanged(keyCode, flags):
            try c.encode("flags_changed", forKey: .type)
            try c.encode(keyCode, forKey: .keyCode)
            try c.encode(flags, forKey: .flags)
        case .releaseAll:
            try c.encode("release_all", forKey: .type)
        }
    }
}
