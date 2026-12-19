import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MainContentView: View {
    @Bindable var state: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var showAddSheet = false

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 230)
        } detail: {
            ZStack {
                LiquidAmbientBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        switch state.selectedSection {
                        case .devices:
                            devicesSection
                        case .files:
                            filesSection
                        case .settings:
                            SettingsView(state: state)
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: state.selectedSection == .settings ? 680 : 920, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
            }
            .toolbar {
                if state.selectedSection == .devices {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            Task { await state.refreshTailscaleAndProbes() }
                        } label: {
                            Label("刷新", systemImage: "arrow.clockwise")
                        }
                        .help("重新扫描局域网与 Tailscale")

                        Button {
                            showAddSheet = true
                        } label: {
                            Label("添加", systemImage: "plus")
                        }
                        .help("手动添加设备")
                    }
                }
            }
        }
        .onChange(of: state.sessionOpenRequest) { _, req in
            if let req {
                openWindow(id: "viewer", value: req.sessionID)
                state.sessionOpenRequest = nil
            }
        }
        .sheet(isPresented: $showAddSheet) {
            MachineFormSheet(title: "手动添加设备") { name, host, port, pin, notes in
                state.addMachine(name: name, host: host, port: port, pin: pin, notes: notes)
            }
        }
        .sheet(item: $state.editingMachine) { machine in
            MachineFormSheet(
                title: "编辑设备",
                initialName: machine.name,
                initialHost: machine.host,
                initialPort: machine.port,
                initialPin: machine.pin,
                initialNotes: machine.notes
            ) { name, host, port, pin, notes in
                var updated = machine
                updated.name = name.isEmpty ? host : name
                updated.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
                updated.port = port
                updated.pin = pin
                updated.notes = notes
                state.updateMachine(updated)
            }
        }
        .sheet(item: $state.pendingPinMachine) { machine in
            PinPromptSheet(
                machineName: machine.name,
                errorHint: state.pinErrorHint,
                onCancel: {
                    state.pendingPinMachine = nil
                    state.pinErrorHint = nil
                },
                onSubmit: { pin, save in
                    state.submitPin(pin, saveToMachine: save)
                }
            )
        }
        .overlay(alignment: .bottom) {
            if let err = state.errorBanner {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.callout)
                    Button("关闭") { state.errorBanner = nil }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: Capsule())
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let toast = state.transientToast {
                Text(toast)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: Capsule())
                    .padding(.bottom, 18)
                    .transition(.opacity)
            }
        }
    }

    // MARK: - Sidebar (Clean 3-item NavigationSplitView)

    private var sidebar: some View {
        List(SidebarSection.allCases, selection: $state.selectedSection) { section in
            Label(section.rawValue, systemImage: section.systemImage)
                .tag(section)
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    StatusDot(active: state.isHosting, color: state.sessionState == "connected" ? .green : .cyan)
                    Text(state.isHosting ? (state.sessionState == "connected" ? "正在被控中" : "已就绪") : "服务未启动")
                        .font(.caption.weight(.medium))
                    Spacer()
                    if state.isHosting, let ip = state.localInfo.ips.first {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("\(ip):\(state.hostPort)", forType: .string)
                            state.showToast("已复制本机地址")
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.caption2)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("复制本机地址")
                    }
                }
                if state.isHosting, let ip = state.localInfo.ips.first {
                    Text("\(ip):\(String(state.hostPort))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(10)
        }
    }

    // MARK: - 1. 设备 (Auto-discovered TailDesk Macs only)

    private var devicesSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            if state.isHosting && state.sessionState == "connected" {
                GlassCard(cornerRadius: 20, padding: 18) {
                    HStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(.green.opacity(0.16))
                                .frame(width: 44, height: 44)
                            Image(systemName: "desktopcomputer.and.arrow.down")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.green)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                StatusDot(active: true, color: .green)
                                Text("本机正在被远程控制中")
                                    .font(.headline)
                            }
                            Text(hostActiveDetail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            state.toggleHostPrivacyShield()
                        } label: {
                            Label(
                                state.hostPrivacyActive ? "退出黑屏" : "防窥黑屏",
                                systemImage: state.hostPrivacyActive ? "eye.fill" : "eye.slash.fill"
                            )
                        }
                        .buttonStyle(.glass)

                        Button(role: .destructive) {
                            state.disconnectHostPeer()
                        } label: {
                            Text("断开")
                        }
                        .buttonStyle(.glassProminent)
                        .tint(.red)
                    }
                }
            }

            if state.hostPrivacyActive && !(state.isHosting && state.sessionState == "connected") {
                HStack(spacing: 10) {
                    Image(systemName: "eye.slash.fill").foregroundStyle(.cyan)
                    Text("本机防窥黑屏已开启，双击 Esc 可立即退出。")
                        .font(.callout)
                    Spacer()
                    Button("关闭") { state.toggleHostPrivacyShield() }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
                .padding(12)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            if !state.hasScreenPermission || !state.hasAccessibilityPermission {
                HStack(spacing: 12) {
                    Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                    Text("作为被控端需要授予「屏幕录制」与「辅助功能」权限。")
                        .font(.callout)
                    Spacer()
                    if !state.hasScreenPermission {
                        Button("授权录屏") { state.requestScreenPermission() }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    }
                    if !state.hasAccessibilityPermission {
                        Button("授权控制") { state.requestAccessibilityPermission() }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    }
                }
                .padding(12)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            if state.discoveredDevices.isEmpty {
                GlassCard(padding: 36) {
                    VStack(spacing: 14) {
                        Image(systemName: "macbook.and.macmini")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                        Text("正在自动发现局域网与 Tailscale 上的 TailDesk")
                            .font(.headline)
                        Text("另一台 Mac 打开 TailDesk 后会自动出现在这里（已过滤 Linux 等不支持的设备）。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("手动添加 IP") {
                            showAddSheet = true
                        }
                        .buttonStyle(.glass)
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 16)], spacing: 16) {
                    ForEach(state.discoveredDevices) { entry in
                        DeviceCard(
                            entry: entry,
                            isConnecting: state.connectingHostKey == entry.id,
                            isSessionOpen: state.sessions[entry.id] != nil,
                            onConnect: { state.requestConnect(to: entry) },
                            onDisconnect: { state.closeSession(id: entry.id) },
                            onEdit: { state.editingMachine = entry.machine },
                            onDelete: entry.isSaved ? { state.removeMachine(entry.machine) } : nil
                        )
                    }
                }
            }
        }
    }

    // MARK: - 2. 传输

    private var filesSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            GlassCard {
                HStack(spacing: 16) {
                    Image(systemName: "tray.and.arrow.up.fill")
                        .font(.title)
                        .foregroundStyle(.cyan)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("拖拽文件或文件夹到这里发送")
                            .font(.headline)
                        Text("接收目录：\(state.downloadDir)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("打开目录") {
                        try? FileManager.default.createDirectory(atPath: state.downloadDir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(URL(fileURLWithPath: state.downloadDir))
                    }
                    .buttonStyle(.glass)
                    Button("选择文件 / 文件夹") {
                        state.pickAndSendFiles()
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!state.stats.filesOpen)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                for p in providers {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        guard let url else { return }
                        Task { @MainActor in
                            state.sendFiles([url])
                        }
                    }
                }
                return true
            }

            if state.transfers.isEmpty {
                Text(state.stats.filesOpen ? "暂无传输记录，支持远程画面内直接 ⌘C / ⌘V 粘贴文件发送。" : "连接设备后即可双向高速传输。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                ForEach(state.transfers) { item in
                    GlassCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Image(systemName: item.direction == "send" ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                                    .foregroundStyle(item.direction == "send" ? .cyan : .green)
                                Text(item.fileName)
                                    .font(.callout.weight(.semibold))
                                Spacer()
                                if item.completed {
                                    if let err = item.error {
                                        HStack(spacing: 8) {
                                            Text(err).font(.caption).foregroundStyle(.red)
                                            if item.direction == "send", item.sourcePath != nil {
                                                Button("重试") {
                                                    state.retryFileTransfer(item)
                                                }
                                                .buttonStyle(.glass)
                                                .controlSize(.small)
                                            }
                                        }
                                    } else {
                                        Label("已完成", systemImage: "checkmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.green)
                                    }
                                } else {
                                    HStack(spacing: 8) {
                                        Text(String(format: "%.1f Mbps", item.speedMbps))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        Button {
                                            state.cancelFileTransfer(item.id)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            ProgressView(value: item.progress)
                            HStack {
                                Text("\(formatBytes(item.transferredBytes)) / \(formatBytes(item.totalBytes))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if let saved = item.savedPath {
                                    Button("在 Finder 中显示") {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: saved)])
                                    }
                                    .buttonStyle(.plain)
                                    .font(.caption2)
                                    .foregroundStyle(.cyan)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var hostActiveDetail: String {
        var parts: [String] = []
        if state.codecStatus.width > 0 {
            parts.append("\(state.codecStatus.width)×\(state.codecStatus.height)")
        }
        if state.stats.txMbps > 0.05 {
            parts.append(String(format: "上行 %.1fM", state.stats.txMbps))
        }
        if state.stats.rttMs > 0 {
            parts.append(String(format: "延迟 %.0fms", state.stats.rttMs))
        }
        return parts.isEmpty ? "远端会话已建立（DTLS-SRTP 加密）" : parts.joined(separator: " · ")
    }

    private func formatBytes(_ n: UInt64) -> String {
        let b = Double(n)
        if b < 1024 { return "\(n) B" }
        if b < 1024 * 1024 { return String(format: "%.1f KB", b / 1024) }
        if b < 1024 * 1024 * 1024 { return String(format: "%.1f MB", b / (1024 * 1024)) }
        return String(format: "%.2f GB", b / (1024 * 1024 * 1024))
    }
}

private struct DeviceCard: View {
    var entry: DiscoveredHostEntry
    var isConnecting: Bool
    var isSessionOpen: Bool
    var onConnect: () -> Void
    var onDisconnect: () -> Void
    var onEdit: () -> Void
    var onDelete: (() -> Void)?

    var body: some View {
        GlassCard(cornerRadius: 20, padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            StatusDot(active: entry.isOnline, color: .green)
                            Text(entry.name)
                                .font(.headline)
                                .lineLimit(1)
                            if entry.pinRequired {
                                Image(systemName: entry.machine.pin.isEmpty ? "lock.fill" : "lock.open.fill")
                                    .font(.caption2)
                                    .foregroundStyle(entry.machine.pin.isEmpty ? Color.secondary : Color.green)
                                    .help(entry.machine.pin.isEmpty ? "需要 PIN" : "已记住 PIN")
                            }
                        }
                        Text("\(entry.host) · \(entry.source)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let rtt = entry.rttMs, entry.isOnline {
                        Text(String(format: "%.0f ms", rtt))
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.green.opacity(0.18), in: Capsule())
                    } else if !entry.isOnline {
                        Text("离线")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    Button(action: onConnect) {
                        HStack(spacing: 6) {
                            if isConnecting {
                                ProgressView()
                                    .controlSize(.small)
                                Text("连接中…")
                            } else if isSessionOpen {
                                Text("查看窗口")
                            } else {
                                Text("连接")
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!entry.isOnline || isConnecting)

                    Menu {
                        if isSessionOpen {
                            Button("断开连接", role: .destructive, action: onDisconnect)
                            Divider()
                        }
                        Button("编辑", action: onEdit)
                        if let onDelete {
                            Button("删除", role: .destructive, action: onDelete)
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .buttonStyle(.glass)
                }
            }
        }
    }
}

private struct MachineFormSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    @State private var name: String
    @State private var host: String
    @State private var port: UInt16
    @State private var pin: String
    @State private var notes: String

    var onSave: (String, String, UInt16, String, String) -> Void

    init(
        title: String,
        initialName: String = "",
        initialHost: String = "",
        initialPort: UInt16 = 7788,
        initialPin: String = "",
        initialNotes: String = "",
        onSave: @escaping (String, String, UInt16, String, String) -> Void
    ) {
        self.title = title
        self._name = State(initialValue: initialName)
        self._host = State(initialValue: initialHost)
        self._port = State(initialValue: initialPort)
        self._pin = State(initialValue: initialPin)
        self._notes = State(initialValue: initialNotes)
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.title2.weight(.bold))
            Form {
                TextField("名称", text: $name, prompt: Text("例如 Mac mini"))
                TextField("IP / 主机名", text: $host, prompt: Text("192.168.x.x 或 Tailscale IP"))
                TextField("端口", value: $port, format: .number.grouping(.never))
                SecureField("PIN", text: $pin, prompt: Text("可选"))
                TextField("备注", text: $notes)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.glass)
                Button("保存") {
                    onSave(name, host, port, pin, notes)
                    dismiss()
                }
                .buttonStyle(.glassProminent)
                .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}

private struct PinPromptSheet: View {
    let machineName: String
    let errorHint: String?
    var onCancel: () -> Void
    var onSubmit: (String, Bool) -> Void

    @State private var pin = ""
    @State private var saveToMachine = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("输入连接 PIN")
                .font(.title2.weight(.bold))
            Text("「\(machineName)」需要验证连接口令。")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let errorHint {
                Text(errorHint)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            SecureField("PIN 口令", text: $pin)
                .textFieldStyle(.roundedBorder)
            Toggle("记住该设备的 PIN", isOn: $saveToMachine)
                .toggleStyle(.checkbox)

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .buttonStyle(.glass)
                Button("连接") {
                    onSubmit(pin, saveToMachine)
                }
                .buttonStyle(.glassProminent)
                .disabled(pin.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}
