import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MainContentView: View {
    @Bindable var state: AppState
    @State private var showAddSheet = false

    var body: some View {
        Group {
            if state.isViewingRemote {
                RemoteViewerView(state: state)
            } else {
                NavigationSplitView {
                    sidebar
                        .navigationSplitViewColumnWidth(min: 200, ideal: 224, max: 260)
                } detail: {
                    ZStack {
                        LiquidAmbientBackground()
                        detailContent
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                    .toolbar {
                        ToolbarItemGroup(placement: .primaryAction) {
                            if state.selectedSection == .machines {
                                Button {
                                    Task { await state.refreshTailscaleAndProbes() }
                                } label: {
                                    Label("刷新", systemImage: "arrow.clockwise")
                                }
                                Button {
                                    showAddSheet = true
                                } label: {
                                    Label("添加机器", systemImage: "plus")
                                }
                            }
                            Button {
                                state.toggleHosting()
                            } label: {
                                Label(
                                    state.isHosting ? "停止被控" : "开启被控",
                                    systemImage: state.isHosting ? "stop.circle.fill" : "antenna.radiowaves.left.and.right"
                                )
                            }
                            .tint(state.isHosting ? .red : .accentColor)
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showAddSheet) {
            MachineFormSheet(title: "添加远程机器") { name, host, port, pin, notes in
                state.addMachine(name: name, host: host, port: port, pin: pin, notes: notes)
            }
        }
        .sheet(item: $state.editingMachine) { machine in
            MachineFormSheet(
                title: "编辑远程机器",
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
            if let err = state.errorBanner, !state.isViewingRemote {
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
            }
        }
    }

    private var sidebar: some View {
        List(SidebarSection.allCases, selection: $state.selectedSection) { section in
            Label(section.rawValue, systemImage: section.systemImage)
                .tag(section)
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    StatusDot(active: state.isHosting, color: state.sessionState == "connected" ? .green : .cyan)
                    Text(state.isHosting ? (state.sessionState == "connected" ? "正在被控中" : "等待远端连接") : "本地就绪")
                        .font(.caption.weight(.medium))
                }
                if let ip = state.localInfo.ips.first {
                    Text("\(state.localInfo.hostname) · \(ip)")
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

    @ViewBuilder
    private var detailContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                switch state.selectedSection {
                case .machines:
                    machinesSection
                case .host:
                    hostSection
                case .quality:
                    qualitySection
                case .files:
                    filesSection
                case .diagnostics:
                    diagnosticsSection
                }
            }
            .padding(24)
        }
    }

    // MARK: - 1. 远程机器管理

    private var machinesSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            header(
                title: "远程机器",
                subtitle: "WebRTC + Rust 内核 · 硬件 HEVC 低延迟直连 Tailscale"
            )

            if state.machines.isEmpty {
                GlassCard {
                    GlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    Text("无人值守与常驻")
                        .font(.headline)
                    HStack(spacing: 24) {
                        Toggle("启动后自动开启被控", isOn: $state.autoStartHost)
                        Toggle("被控期间防休眠", isOn: $state.preventSleepWhileHosting)
                        Toggle(
                            "开机自启动",
                            isOn: Binding(
                                get: { state.launchAtLogin },
                                set: { state.setLaunchAtLogin($0) }
                            )
                        )
                    }
                    .toggleStyle(.switch)
                    Text("关闭主窗口后 TailDesk 仍会常驻右上角菜单栏，保持被控服务可用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 16) {
                        Image(systemName: "desktopcomputer.and.macbook")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("还没有保存的远程机器")
                                .font(.headline)
                            Text("点击右上角「+」手动添加 IP，或从下方 Tailscale 设备一键导入。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("添加机器") { showAddSheet = true }
                            .buttonStyle(.glassProminent)
                    }
                }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 16)], spacing: 16) {
                    ForEach(state.machines) { m in
                        MachineCard(
                            machine: m,
                            probe: state.probeResults[m.id],
                            onConnect: { state.requestConnect(to: m) },
                            onEdit: { state.editingMachine = m },
                            onDelete: { state.removeMachine(m) }
                        )
                    }
                }
            }

            if !state.tailscalePeers.isEmpty {
                Text("Tailscale 自动发现")
                    .font(.headline)
                    .padding(.top, 6)

                GlassCard(padding: 12) {
                    VStack(spacing: 0) {
                        ForEach(state.tailscalePeers) { peer in
                            HStack(spacing: 12) {
                                StatusDot(active: peer.online, color: peer.isSelf ? .blue : .green)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(peer.hostName)
                                            .font(.callout.weight(.medium))
                                        if peer.isSelf {
                                            Text("本机")
                                                .font(.caption2)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.blue.opacity(0.18), in: Capsule())
                                        }
                                    }
                                    Text("\(peer.ip) · \(peer.os)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if !peer.isSelf {
                                    let exists = state.machines.contains(where: { $0.host == peer.ip })
                                    if exists {
                                        Label("已保存", systemImage: "checkmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    } else {
                                        Button("加入列表") {
                                            state.addFromTailscale(peer)
                                        }
                                        .buttonStyle(.glass)
                                        .controlSize(.small)
                                    }
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 8)
                            if peer.id != state.tailscalePeers.last?.id {
                                Divider().opacity(0.35)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 2. 本机被控服务

    private var hostSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            header(
                title: "被控服务",
                subtitle: "允许另一台 Mac 通过 Tailscale / 局域网安全连接并控制本机"
            )

            GlassCard {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                StatusDot(active: state.isHosting, color: state.sessionState == "connected" ? .green : .cyan)
                                Text(state.isHosting ? "被控服务运行中" : "被控服务已停止")
                                    .font(.headline)
                            }
                            Text(state.sessionMessage)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(state.isHosting ? "停止服务" : "启动服务") {
                            state.toggleHosting()
                        }
                        .buttonStyle(.glassProminent)
                        .tint(state.isHosting ? .red : .accentColor)
                    }

                    Divider().opacity(0.4)

                    HStack(spacing: 20) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("信令端口")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("7788", value: $state.hostPort, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 110)
                                .disabled(state.isHosting)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("连接 PIN（可选，留空不校验）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            SecureField("例如 6 位数字", text: $state.hostPin)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 180)
                                .disabled(state.isHosting)
                        }
                        Spacer()
                        if let ip = state.localInfo.ips.first {
                            VStack(alignment: .trailing, spacing: 4) {
                                Text("本机推荐地址")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 6) {
                                    Text("\(ip):\(String(state.hostPort))")
                                        .font(.callout.monospaced().weight(.semibold))
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString("\(ip):\(state.hostPort)", forType: .string)
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                    }
                                    .buttonStyle(.glass)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                }
            }

            GlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    Text("无人值守与常驻")
                        .font(.headline)
                    HStack(spacing: 24) {
                        Toggle("启动后自动开启被控", isOn: $state.autoStartHost)
                        Toggle("被控期间防休眠", isOn: $state.preventSleepWhileHosting)
                        Toggle(
                            "开机自启动",
                            isOn: Binding(
                                get: { state.launchAtLogin },
                                set: { state.setLaunchAtLogin($0) }
                            )
                        )
                    }
                    .toggleStyle(.switch)
                    Text("关闭主窗口后 TailDesk 仍会常驻右上角菜单栏，保持被控服务可用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 16) {
                GlassCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Image(systemName: "record.circle")
                                .foregroundStyle(state.hasScreenPermission ? .green : .orange)
                            Text("屏幕录制权限")
                                .font(.headline)
                            Spacer()
                            Text(state.hasScreenPermission ? "已授权" : "未授权")
                                .font(.caption)
                                .foregroundStyle(state.hasScreenPermission ? .green : .orange)
                        }
                        Text("ScreenCaptureKit 零拷贝采集必需。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack {
                            Button("请求权限") { state.requestScreenPermission() }
                                .buttonStyle(.glass)
                            Button("刷新状态") { state.refreshPermissions() }
                                .buttonStyle(.plain)
                                .font(.caption)
                        }
                    }
                }

                GlassCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Image(systemName: "hand.point.up.left")
                                .foregroundStyle(state.hasAccessibilityPermission ? .green : .orange)
                            Text("辅助功能权限")
                                .font(.headline)
                            Spacer()
                            Text(state.hasAccessibilityPermission ? "已授权" : "未授权")
                                .font(.caption)
                                .foregroundStyle(state.hasAccessibilityPermission ? .green : .orange)
                        }
                        Text("远程鼠标、滚轮与键盘控制注入必需。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack {
                            Button("前往授权") { state.requestAccessibilityPermission() }
                                .buttonStyle(.glass)
                            Button("刷新状态") { state.refreshPermissions() }
                                .buttonStyle(.plain)
                                .font(.caption)
                        }
                    }
                }
            }

            Text("本机显示器（被控端默认采集）")
                .font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 14)], spacing: 14) {
                ForEach(state.hostDisplays) { d in
                    Button {
                        state.switchHostDisplay(to: d.id)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: d.isPrimary ? "display" : "display.2")
                                .font(.title2)
                                .foregroundStyle(state.hostActiveDisplayID == d.id ? .cyan : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(d.name)
                                    .font(.callout.weight(.semibold))
                                    .lineLimit(1)
                                Text("\(d.resolutionLabel) @ \(Int(d.refreshRate))Hz")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if state.hostActiveDisplayID == d.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.cyan)
                            }
                        }
                        .padding(14)
                        .glassEffect(
                            state.hostActiveDisplayID == d.id ? .regular.tint(.cyan.opacity(0.25)) : .regular,
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - 3. 画质与编码

    private var qualitySection: some View {
        VStack(alignment: .leading, spacing: 18) {
            header(
                title: "画质与编码",
                subtitle: "Apple Silicon VideoToolbox 硬件 HEVC + WebRTC TWCC 自适应码率"
            )

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 14)], spacing: 14) {
                ForEach(QualityPreset.allCases) { preset in
                    let selected = state.qualityConfig.preset == preset
                    Button {
                        state.applyQualityPreset(preset)
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Image(systemName: preset.systemImage)
                                    .font(.title3)
                                    .foregroundStyle(selected ? .cyan : .secondary)
                                Spacer()
                                if selected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.cyan)
                                }
                            }
                            Text(preset.title)
                                .font(.headline)
                            Text(preset.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .glassEffect(
                            selected ? .regular.tint(.cyan.opacity(0.22)) : .regular,
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            GlassCard {
                VStack(alignment: .leading, spacing: 16) {
                    Text("编码参数微调")
                        .font(.headline)

                    sliderRow(
                        title: "最大码率上限",
                        valueText: String(format: "%.0f Mbps", state.qualityConfig.maxBitrateMbps),
                        value: $state.qualityConfig.maxBitrateMbps,
                        range: 6...45,
                        step: 1
                    )
                    sliderRow(
                        title: "最小保底码率",
                        valueText: String(format: "%.1f Mbps", state.qualityConfig.minBitrateMbps),
                        value: $state.qualityConfig.minBitrateMbps,
                        range: 1...12,
                        step: 0.5
                    )
                    sliderRow(
                        title: "分辨率缩放",
                        valueText: String(format: "%.0f%%", state.qualityConfig.scale * 100),
                        value: $state.qualityConfig.scale,
                        range: 0.5...1.0,
                        step: 0.05
                    )

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), alignment: .leading)], spacing: 12) {
                        Toggle("HiDPI 原生像素", isOn: $state.qualityConfig.hidpi)
                        Toggle("Wi-Fi 突发平滑", isOn: $state.qualityConfig.wifiPacing)
                        Toggle("优先 HEVC 4:4:4", isOn: $state.qualityConfig.prefer444)
                        Toggle("优先 10-bit (Main10)", isOn: $state.qualityConfig.prefer10bit)
                        Toggle("静止画面锐化低 QP", isOn: $state.qualityConfig.staticSharp)
                    }
                    .toggleStyle(.switch)

                    HStack {
                        capabilityPill("硬件 HEVC", ok: state.codecStatus.hardwareAccelerated)
                        capabilityPill("Main10 10-bit", ok: state.codecStatus.supports10Bit)
                        capabilityPill("HEVC 4:4:4", ok: state.codecStatus.supports444)
                        Spacer()
                        Button("应用设置") {
                            state.applyQualityConfig(state.qualityConfig)
                        }
                        .buttonStyle(.glassProminent)
                    }
                }
            }
        }
    }

    private func sliderRow(title: String, valueText: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double) -> some View {
        HStack(spacing: 14) {
            Text(title)
                .frame(width: 110, alignment: .leading)
                .font(.callout)
            Slider(value: value, in: range, step: step)
            Text(valueText)
                .font(.callout.monospacedDigit())
                .frame(width: 80, alignment: .trailing)
        }
    }

    private func capabilityPill(_ name: String, ok: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ok ? "checkmark.seal.fill" : "xmark.circle")
                .foregroundStyle(ok ? .green : .secondary)
            Text(name)
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: Capsule())
    }

    // MARK: - 4. 文件传输

    private var filesSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            header(
                title: "文件传输",
                subtitle: "通过 WebRTC SCTP 可靠 DataChannel 分片直传，自动 SHA-256 校验"
            )

            GlassCard {
                HStack(spacing: 18) {
                    Image(systemName: "tray.and.arrow.up.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.cyan)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("发送文件到对端")
                            .font(.headline)
                        Text("接收目录：\(state.downloadDir)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("打开接收目录") {
                        try? FileManager.default.createDirectory(atPath: state.downloadDir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(URL(fileURLWithPath: state.downloadDir))
                    }
                    .buttonStyle(.glass)
                    Button("选择文件发送") {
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
                GlassCard {
                    Text(state.stats.filesOpen ? "拖拽文件到上方卡片（或远程画面窗口）即可极速传输。" : "建立 WebRTC 连接后即可双向传输文件。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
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
                                        Text(err).font(.caption).foregroundStyle(.red)
                                    } else {
                                        Label(item.verified ? "SHA-256 已校验" : "完成", systemImage: "checkmark.seal.fill")
                                            .font(.caption)
                                            .foregroundStyle(.green)
                                    }
                                } else {
                                    Text(String(format: "%.1f Mbps", item.speedMbps))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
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

    // MARK: - 5. 性能诊断

    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            header(
                title: "性能诊断",
                subtitle: "Rust str0m WebRTC 核心遥测 · Tailscale MTU 1200 分片保护"
            )

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 14)], spacing: 14) {
                metricCard("RTT", String(format: "%.1f ms", state.stats.rttMs), "timer")
                metricCard("TWCC 估计带宽", String(format: "%.1f Mbps", state.stats.bweMbps), "speedometer")
                metricCard("目标编码码率", String(format: "%.1f Mbps", state.stats.targetBitrateMbps), "gauge.with.dots.needle.67percent")
                metricCard("丢包率", String(format: "%.2f%%", state.stats.lossPct), "exclamationmark.triangle")
                metricCard("上行 / 下行", String(format: "%.1f / %.1f", state.stats.txMbps, state.stats.rxMbps), "arrow.up.arrow.down")
                metricCard("编码 / 解码", String(format: "%.1f / %.1f ms", state.encodeMs, state.decodeMs), "cpu")
                metricCard("已发 / 已收帧", "\(state.stats.framesSent) / \(state.stats.framesReceived)", "film")
                metricCard("关键帧请求", "\(state.stats.keyframeRequests)", "key.fill")
            }

            GlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("运行日志")
                            .font(.headline)
                        Spacer()
                        Button("清空") { state.logs.removeAll() }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    }
                    Divider().opacity(0.35)
                    if state.logs.isEmpty {
                        Text("暂无日志")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(state.logs.prefix(30), id: \.self) { line in
                            Text(line)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    private func metricCard(_ title: String, _ value: String, _ icon: String) -> some View {
        GlassCard(cornerRadius: 16, padding: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: icon)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.title3.monospacedDigit().weight(.semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func header(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.largeTitle.weight(.bold))
            Text(subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

private struct MachineCard: View {
    var machine: MachineRecord
    var probe: ProbeResult?
    var onConnect: () -> Void
    var onEdit: () -> Void
    var onDelete: () -> Void

    var body: some View {
        GlassCard(cornerRadius: 20, padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            StatusDot(active: probe?.ok == true, color: .green)
                            Text(machine.name)
                                .font(.headline)
                                .lineLimit(1)
                            if probe?.health?.pinRequired == true {
                                Image(systemName: "lock.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text("\(machine.host):\(String(machine.port))")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let rtt = probe?.rttMs, probe?.ok == true {
                        Text(String(format: "%.0f ms", rtt))
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.green.opacity(0.18), in: Capsule())
                    } else if probe != nil {
                        Text("离线 / 未开服务")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if let health = probe?.health {
                    Text("\(health.arch) · \(health.displays.count) 个显示器 · v\(health.version)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if !machine.notes.isEmpty {
                    Text(machine.notes)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Button(action: onConnect) {
                        Label("连接", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)

                    Button(action: onEdit) {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.glass)
                    .help("编辑机器")

                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.glass)
                    .help("删除机器")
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
                TextField("名称", text: $name, prompt: Text("例如 office-mac"))
                TextField("IP / 主机名", text: $host, prompt: Text("100.64.0.10"))
                TextField("端口", value: $port, format: .number)
                SecureField("PIN（可选）", text: $pin)
                TextField("备注", text: $notes, prompt: Text("例如 办公电脑"))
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
        .frame(width: 420)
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
            Text("「\(machineName)」已开启连接校验。")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let errorHint {
                Text(errorHint)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            SecureField("PIN 口令", text: $pin)
                .textFieldStyle(.roundedBorder)
            Toggle("记住该机器的 PIN", isOn: $saveToMachine)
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
