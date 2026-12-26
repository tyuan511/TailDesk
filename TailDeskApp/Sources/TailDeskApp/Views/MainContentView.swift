import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MainContentView: View {
    @Bindable var state: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var showAddSheet = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var hostChatDraft = ""

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 230)
                .toolbar(removing: .sidebarToggle)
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
                .id(state.selectedSection)
            }
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            columnVisibility = (columnVisibility == .detailOnly) ? .all : .detailOnly
                        }
                    } label: {
                        HugeIconView(.sidebarLeft, size: 15)
                    }
                    .help(L10n.t("Toggle Sidebar", "切换侧边栏"))
                }

                if state.selectedSection == .devices {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            state.showQuickConnect = true
                        } label: {
                            HugeLabel(L10n.t("Quick Connect", "快速连接"), icon: .search, size: 15)
                        }
                        .help(L10n.t("Quick Connect (⌘K)", "快速搜索连接 (⌘K)"))

                        Button {
                            Task { await state.refreshTailscaleAndProbes() }
                        } label: {
                            HugeLabel(L10n.t("Refresh", "刷新"), icon: .refresh, size: 15)
                        }
                        .help(L10n.t("Rescan LAN and Tailscale", "重新扫描局域网与 Tailscale"))

                        Button {
                            showAddSheet = true
                        } label: {
                            HugeLabel(L10n.t("Add", "添加"), icon: .plus, size: 15)
                        }
                        .help(L10n.t("Manually add a device", "手动添加设备"))
                    }
                }
            }
        }
        .onChange(of: state.sessionOpenRequest, initial: true) { _, req in
            if let req {
                openWindow(id: "viewer", value: req.sessionID)
                state.consumeSessionOpenRequest()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state.refreshPermissions()
        }
        .sheet(isPresented: $showAddSheet) {
            MachineFormSheet(title: L10n.t("Add Device", "手动添加设备")) { name, host, port, notes, mac, group, alts, fav, autoUnlock in
                state.addMachine(name: name, host: host, port: port, pin: "", notes: notes, macAddress: mac, group: group, alternateHosts: alts, isFavorite: fav, autoUnlockOnConnect: autoUnlock)
            }
        }
        .sheet(item: $state.editingMachine) { machine in
            MachineFormSheet(
                title: L10n.t("Edit Device", "编辑设备"),
                initialName: machine.name,
                initialHost: machine.host,
                initialPort: machine.port,
                initialNotes: machine.notes,
                initialMAC: machine.macAddress,
                initialGroup: machine.group,
                initialAlternateHosts: machine.alternateHosts.joined(separator: ", "),
                initialFavorite: machine.isFavorite,
                initialAutoUnlock: machine.autoUnlockOnConnect
            ) { name, host, port, notes, mac, group, alts, fav, autoUnlock in
                var updated = machine
                updated.name = name.isEmpty ? host : name
                updated.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
                updated.port = port
                updated.pin = ""
                updated.notes = notes
                updated.macAddress = mac.trimmingCharacters(in: .whitespacesAndNewlines)
                updated.group = group.trimmingCharacters(in: .whitespacesAndNewlines)
                updated.alternateHosts = alts
                updated.isFavorite = fav
                updated.autoUnlockOnConnect = autoUnlock
                state.updateMachine(updated)
            }
        }
        .sheet(isPresented: $state.showQuickConnect) {
            QuickConnectSheet(state: state)
        }
        .sheet(item: $state.incomingSessionApproval, onDismiss: {
            state.respondToIncomingSessionApproval(.deny)
        }) { req in
            IncomingSessionApprovalSheet(
                request: req,
                onDeny: { state.respondToIncomingSessionApproval(.deny) },
                onAllowViewOnly: { state.respondToIncomingSessionApproval(.allowViewOnly) },
                onAllowFull: { state.respondToIncomingSessionApproval(.allowFull) }
            )
            .interactiveDismissDisabled(true)
        }
        .alert(
            L10n.t("Session Already Active", "该设备正在被远程控制"),
            isPresented: Binding(
                get: { state.takeoverPrompt != nil },
                set: { if !$0 { state.takeoverPrompt = nil } }
            ),
            presenting: state.takeoverPrompt
        ) { prompt in
            Button(L10n.t("Cancel", "取消"), role: .cancel) {
                state.takeoverPrompt = nil
            }
            Button(L10n.t("Take Over", "强制接管"), role: .destructive) {
                state.confirmTakeover(prompt)
            }
        } message: { prompt in
            Text(L10n.t(
                "\"\(prompt.machine.name)\" is currently controlled by \"\(prompt.activePeerName)\". Taking over will disconnect their session.",
                "「\(prompt.machine.name)」当前正被「\(prompt.activePeerName)」控制。强制接管将断开对方会话，是否继续？"
            ))
        }
        .sheet(item: $state.pairingMachine) { machine in
            ClientPairingSheet(state: state, machine: machine) {
                state.pairingMachine = nil
                state.requestConnect(to: machine)
            } onCancel: {
                state.pairingMachine = nil
            }
        }
        .sheet(item: $state.incomingPairingRequest, onDismiss: {
            if state.incomingPairingRequest != nil {
                state.respondToIncomingPairing(allow: false)
            }
        }) { req in
            IncomingPairingSheet(
                request: req,
                onDeny: { state.respondToIncomingPairing(allow: false) },
                onAllow: { state.respondToIncomingPairing(allow: true) }
            )
            .interactiveDismissDisabled(true)
        }
        .overlay(alignment: .bottom) {
            if let err = state.errorBanner {
                HStack(spacing: 10) {
                    HugeIconView(.alert, size: 16)
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.callout)
                    Button(L10n.t("Dismiss", "关闭")) { state.errorBanner = nil }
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
            HugeLabel(section.title, icon: section.icon, size: 16)
                .badge(section == .settings && state.updater.release != nil ? 1 : 0)
                .tag(section)
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    StatusDot(active: state.isHosting, color: state.sessionState == "connected" ? .green : .cyan)
                    Text(state.isHosting ? (state.sessionState == "connected" ? L10n.t("Controlled", "正在被控中") : L10n.t("Ready", "已就绪")) : L10n.t("Stopped", "服务未启动"))
                        .font(.caption.weight(.medium))
                    Spacer()
                    if state.isHosting, let ip = state.localInfo.ips.first {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("\(ip):\(state.hostPort)", forType: .string)
                            state.showToast(L10n.t("Copied local address", "已复制本机地址"))
                        } label: {
                            HugeIconView(.copy, size: 13)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help(L10n.t("Copy local address", "复制本机地址"))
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
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 14) {
                            ZStack {
                                Circle()
                                    .fill(.green.opacity(0.16))
                                    .frame(width: 44, height: 44)
                                HugeIconView(.monitorDot, size: 22)
                                    .foregroundStyle(.green)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 8) {
                                    StatusDot(active: true, color: .green)
                                    Text(L10n.t("This Mac is being remotely controlled", "本机正在被远程控制中"))
                                        .font(.headline)
                                }
                                Text(hostActiveDetail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                state.toggleHostInputLock()
                            } label: {
                                Text(state.hostInputLocked ? L10n.t("Unlock Keys", "解锁键鼠") : L10n.t("Lock Keys", "锁键鼠"))
                            }
                            .buttonStyle(.glass)

                            Button {
                                state.toggleHostViewOnly()
                            } label: {
                                Text(state.hostSessionViewOnly ? L10n.t("Allow Control", "允许操控") : L10n.t("View-Only", "切只读"))
                            }
                            .buttonStyle(.glass)

                            Button {
                                state.toggleHostPrivacyShield()
                            } label: {
                                HugeLabel(
                                    state.hostPrivacyActive ? L10n.t("Exit Privacy", "退出黑屏") : L10n.t("Privacy Screen", "防窥黑屏"),
                                    icon: state.hostPrivacyActive ? .eye : .eyeOff,
                                    size: 14
                                )
                            }
                            .buttonStyle(.glass)

                            Button(role: .destructive) {
                                state.disconnectHostPeer()
                            } label: {
                                Text(L10n.t("Disconnect", "断开"))
                            }
                            .buttonStyle(.glassProminent)
                            .tint(.red)
                        }

                        if !state.hostChatMessages.isEmpty {
                            Divider().opacity(0.25)
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(state.hostChatMessages.suffix(3)) { msg in
                                    HStack(spacing: 6) {
                                        Text("\(msg.sender):")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(msg.isLocal ? .cyan : .green)
                                        Text(msg.text)
                                            .font(.caption)
                                            .textSelection(.enabled)
                                    }
                                }
                                HStack(spacing: 8) {
                                    TextField(L10n.t("Reply to remote controller…", "回复远端控制者…"), text: $hostChatDraft)
                                        .textFieldStyle(.roundedBorder)
                                        .onSubmit {
                                            state.sendHostChatReply(hostChatDraft)
                                            hostChatDraft = ""
                                        }
                                    Button(L10n.t("Reply", "回复")) {
                                        state.sendHostChatReply(hostChatDraft)
                                        hostChatDraft = ""
                                    }
                                    .buttonStyle(.glassProminent)
                                    .controlSize(.small)
                                    .disabled(hostChatDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                            }
                        }
                    }
                }
            }

            if state.hostPrivacyActive && !(state.isHosting && state.sessionState == "connected") {
                HStack(spacing: 10) {
                    HugeIconView(.eyeOff, size: 15).foregroundStyle(.cyan)
                    Text(L10n.t("Privacy screen is active. Press Esc twice to exit.", "本机防窥黑屏已开启，双击 Esc 可立即退出。"))
                        .font(.callout)
                    Spacer()
                    Button(L10n.t("Close", "关闭")) { state.toggleHostPrivacyShield() }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
                .padding(12)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            // UU-style Quick Local Host / Assist Banner right on the Devices home page
            if state.isHosting {
                GlassCard(cornerRadius: 18, padding: 14) {
                    HStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.cyan.opacity(0.14))
                                .frame(width: 40, height: 40)
                            HugeIconView(.macMini, size: 20)
                                .foregroundStyle(.cyan)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(L10n.t("This Mac · Ready for Remote Control", "本机被控就绪"))
                                    .font(.subheadline.weight(.semibold))
                                Text(state.hostAccessPolicy.title)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                            }
                            if let ip = state.localInfo.ips.first {
                                HStack(spacing: 8) {
                                    Text("\(ip):\(String(state.hostPort))")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                    Text("·")
                                        .foregroundStyle(.tertiary)
                                    Text(state.deviceID)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }

                        Spacer()

                        if let code = state.activePairingCode {
                            HStack(spacing: 6) {
                                Text(code.formatted)
                                    .font(.callout.monospaced().weight(.bold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(.blue.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(code.formatted, forType: .string)
                                    state.showToast(L10n.t("Copied pairing code", "已复制配对码"))
                                } label: {
                                    HugeIconView(.copy, size: 13)
                                }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                            }
                        } else {
                            Button(L10n.t("Assist Code", "生成协助码")) {
                                state.generateHostPairingCode()
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                        }

                        if let ip = state.localInfo.ips.first {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString("\(ip):\(state.hostPort)", forType: .string)
                                state.showToast(L10n.t("Copied local address", "已复制本机地址"))
                            } label: {
                                HugeLabel(L10n.t("Copy Address", "复制地址"), icon: .copy, size: 13)
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                        }
                    }
                }
            }

            if !state.hasScreenPermission || !state.hasAccessibilityPermission {
                HStack(spacing: 12) {
                    HugeIconView(.shieldKey, size: 16).foregroundStyle(.orange)
                    Text(L10n.t("Grant Screen Recording and Accessibility permissions to allow remote control.", "作为被控端需要授予「屏幕录制」与「辅助功能」权限。"))
                        .font(.callout)
                    Spacer()
                    if !state.hasScreenPermission {
                        Button(L10n.t("Screen Recording", "授权录屏")) { state.requestScreenPermission() }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    }
                    if !state.hasAccessibilityPermission {
                        Button(L10n.t("Accessibility", "授权控制")) { state.requestAccessibilityPermission() }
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
                        HugeIconView(.devicesEmpty, size: 42)
                            .foregroundStyle(.secondary)
                        Text(L10n.t("Discovering TailDesk Macs on LAN & Tailscale", "正在自动发现局域网与 Tailscale 上的 TailDesk"))
                            .font(.headline)
                        Text(L10n.t("Launch TailDesk on another Mac and it will appear here automatically (non-macOS hosts are filtered out).", "另一台 Mac 打开 TailDesk 后会自动出现在这里（已过滤 Linux 等不支持的设备）。"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button(L10n.t("Add IP Manually", "手动添加 IP")) {
                            showAddSheet = true
                        }
                        .buttonStyle(.glass)
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                let groups = state.availableDeviceGroups
                let hasFavs = state.discoveredDevices.contains(where: { $0.machine.isFavorite })
                if !groups.isEmpty || hasFavs {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            groupPill(title: L10n.t("All", "全部"), tag: "")
                            if hasFavs {
                                groupPill(title: L10n.t("Favorites", "收藏"), tag: "__favorites__", icon: .starFilled)
                            }
                            ForEach(groups, id: \.self) { g in
                                groupPill(title: g, tag: g)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                let _ = state.thumbnailRevision
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 260), spacing: 16, alignment: .top)],
                    alignment: .leading,
                    spacing: 16
                ) {
                    ForEach(state.filteredDiscoveredDevices) { entry in
                        DeviceCard(
                            entry: entry,
                            thumbnail: DeviceThumbnailStore.shared.thumbnail(for: entry.id),
                            isConnecting: state.connectingHostKeys.contains(entry.id),
                            isSessionOpen: state.sessions[entry.id] != nil,
                            onConnect: { state.requestConnect(to: entry) },
                            onDisconnect: { state.closeSession(id: entry.id) },
                            onToggleFavorite: { state.toggleFavorite(for: entry) },
                            onWake: entry.machine.macAddress.isEmpty ? nil : { state.wakeDevice(entry.machine) },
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
        let targets = state.activeTransferTargets
        return VStack(alignment: .leading, spacing: 16) {
            GlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 16) {
                        HugeIconView(.uploadTray, size: 28)
                            .foregroundStyle(.cyan)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L10n.t("Drop files or folders here to send", "拖拽文件或文件夹到这里发送"))
                                .font(.headline)
                            Text(L10n.t("Downloads: \(state.downloadDir)", "接收目录：\(state.downloadDir)"))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(L10n.t("Change Folder", "更改目录")) {
                            state.pickDownloadDirectory()
                        }
                        .buttonStyle(.glass)
                        Button(L10n.t("Open Folder", "打开目录")) {
                            try? FileManager.default.createDirectory(atPath: state.downloadDir, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(URL(fileURLWithPath: state.downloadDir))
                        }
                        .buttonStyle(.glass)
                        Button(L10n.t("Choose Files / Folders", "选择文件 / 文件夹")) {
                            state.pickAndSendFilesToSelectedTarget()
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(!state.canTransferFiles)
                    }

                    if targets.count > 1 {
                        HStack(spacing: 8) {
                            Text(L10n.t("Target Session:", "目标连接："))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Picker(L10n.t("Target Session", "目标连接"), selection: Binding(
                                get: { state.resolvedTransferTargetID() ?? "" },
                                set: { state.selectedTransferTargetID = $0 }
                            )) {
                                ForEach(targets, id: \.id) { t in
                                    Text(t.label).tag(t.id)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .frame(maxWidth: 260, alignment: .leading)
                        }
                    }
                }
            }
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                for p in providers {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        guard let url else { return }
                        Task { @MainActor in
                            state.sendFilesToSelectedTarget([url])
                        }
                    }
                }
                return true
            }

            if state.transfers.isEmpty {
                Text(state.canTransferFiles ? L10n.t("No transfers yet. Paste files with ⌘C / ⌘V inside the viewer to send directly.", "暂无传输记录，支持远程画面内直接 ⌘C / ⌘V 粘贴文件发送。") : L10n.t("Connect to a device to transfer files at high speed.", "连接设备后即可双向高速传输。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                ForEach(state.transfers) { item in
                    GlassCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                HugeIconView(item.direction == "send" ? .arrowUpCircle : .arrowDownCircle, size: 18)
                                    .foregroundStyle(item.direction == "send" ? .cyan : .green)
                                Text(item.fileName)
                                    .font(.callout.weight(.semibold))
                                if let peer = item.peerName, !peer.isEmpty {
                                    Text(peer)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.primary.opacity(0.06), in: Capsule())
                                }
                                Spacer()
                                if item.completed {
                                    if let err = item.error {
                                        HStack(spacing: 8) {
                                            Text(err).font(.caption).foregroundStyle(.red)
                                            if item.direction == "send", item.sourcePath != nil {
                                                let canResume = item.confirmedResumeOffset > 0 && item.confirmedResumeOffset < item.totalBytes
                                                Button(canResume ? L10n.t("Resume", "断点续传") : L10n.t("Retry", "重试")) {
                                                    state.retryFileTransfer(item)
                                                }
                                                .buttonStyle(.glass)
                                                .controlSize(.small)
                                            }
                                        }
                                    } else {
                                        HugeLabel(L10n.t("Done", "已完成"), icon: .checkCircle, size: 13)
                                            .font(.caption)
                                            .foregroundStyle(.green)
                                    }
                                } else {
                                    HStack(spacing: 8) {
                                        Text(item.totalBytes == 0 ? L10n.t("Preparing…", "准备中…") : String(format: "%.1f Mbps", item.speedMbps))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        Button {
                                            state.cancelFileTransfer(item)
                                        } label: {
                                            HugeIconView(.cancelCircle, size: 15)
                                                .foregroundStyle(.secondary)
                                                .frame(width: 24, height: 24)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(L10n.t("Cancel transfer", "取消传输"))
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
                                    Button(L10n.t("Show in Finder", "在 Finder 中显示")) {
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
            parts.append(String(format: L10n.t("TX %.1fM", "上行 %.1fM"), state.stats.txMbps))
        }
        if state.stats.rttMs > 0 {
            parts.append(String(format: L10n.t("RTT %.0fms", "延迟 %.0fms"), state.stats.rttMs))
        }
        return parts.isEmpty ? L10n.t("Remote session active (TailLink AES-256-GCM)", "远端会话已建立（TailLink AES-256-GCM 加密）") : parts.joined(separator: " · ")
    }

    private func groupPill(title: String, tag: String, icon: HugeIcon? = nil) -> some View {
        let selected = state.selectedDeviceGroup == tag
        return Button {
            state.selectedDeviceGroup = tag
        } label: {
            HStack(spacing: 5) {
                if let icon {
                    HugeIconView(icon, size: 11)
                        .foregroundStyle(selected ? .yellow : .secondary)
                }
                Text(title)
                    .font(.caption.weight(selected ? .semibold : .medium))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                selected ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.06),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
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
    var thumbnail: NSImage? = nil
    var isConnecting: Bool
    var isSessionOpen: Bool
    var onConnect: () -> Void
    var onDisconnect: () -> Void
    var onToggleFavorite: () -> Void
    var onWake: (() -> Void)?
    var onEdit: () -> Void
    var onDelete: (() -> Void)?

    var body: some View {
        GlassCard(cornerRadius: 20, padding: 14) {
            VStack(alignment: .leading, spacing: 11) {
                // Recent desktop thumbnail preview (uniform height so grid rows align cleanly)
                ZStack(alignment: .bottomLeading) {
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: 112)
                        .overlay {
                            if let thumbnail {
                                Image(nsImage: thumbnail)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            } else {
                                LinearGradient(
                                    colors: [
                                        (entry.isOnline ? Color.cyan : Color.gray).opacity(0.14),
                                        Color.indigo.opacity(0.08),
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                                .overlay {
                                    HugeIconView(.computer, size: 28)
                                        .foregroundStyle(.secondary.opacity(0.45))
                                }
                            }
                        }
                        .clipped()

                    if isSessionOpen {
                        Text(L10n.t("Live", "连接中"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.green.opacity(0.85), in: Capsule())
                            .padding(8)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .center, spacing: 7) {
                        StatusDot(active: entry.isOnline, color: .green)
                        Text(entry.name)
                            .font(.headline)
                            .lineLimit(1)
                        if !entry.machine.group.isEmpty {
                            Text(entry.machine.group)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        Spacer(minLength: 4)
                        HStack(alignment: .center, spacing: 4) {
                            Button(action: onToggleFavorite) {
                                HugeIconView(entry.machine.isFavorite ? .starFilled : .star, size: 14)
                                    .foregroundStyle(entry.machine.isFavorite ? .yellow : .secondary)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(entry.machine.isFavorite ? L10n.t("Remove Favorite", "取消收藏") : L10n.t("Favorite", "置顶收藏"))

                            if let rtt = entry.rttMs, entry.isOnline {
                                Text(String(format: "%.0f ms", rtt))
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(.green.opacity(0.18), in: Capsule())
                            } else if !entry.isOnline {
                                Text(L10n.t("Offline", "离线"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                    .frame(height: 24)

                    HStack(spacing: 5) {
                        Text(entry.host)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if !entry.machine.alternateHosts.isEmpty {
                            Text("+\(entry.machine.alternateHosts.count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.cyan)
                                .help(L10n.t("Failover routes: \(entry.machine.alternateHosts.joined(separator: ", "))", "备用故障切换路径：\(entry.machine.alternateHosts.joined(separator: ", "))"))
                        }
                    }
                    .frame(height: 16, alignment: .leading)
                }

                HStack(spacing: 8) {
                    if !entry.isOnline, let onWake {
                        Button(action: onWake) {
                            HugeLabel(L10n.t("Wake (WoL)", "局域网唤醒"), icon: .power, size: 14)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                    } else {
                        Button(action: onConnect) {
                            HStack(spacing: 6) {
                                if isConnecting {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text(L10n.t("Connecting…", "连接中…"))
                                } else if isSessionOpen {
                                    Text(L10n.t("View Window", "查看窗口"))
                                } else {
                                    Text(L10n.t("Connect", "连接"))
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(!entry.isOnline || isConnecting)
                    }

                    Menu {
                        if isSessionOpen {
                            Button(L10n.t("Disconnect", "断开连接"), role: .destructive, action: onDisconnect)
                            Divider()
                        }
                        if let onWake {
                            Button(L10n.t("Wake-on-LAN (WoL)", "发送局域网唤醒包"), action: onWake)
                        }
                        Button(entry.machine.isFavorite ? L10n.t("Unfavorite", "取消收藏") : L10n.t("Favorite", "置顶收藏"), action: onToggleFavorite)
                        Button(L10n.t("Edit", "编辑"), action: onEdit)
                        if let onDelete {
                            Button(L10n.t("Delete", "删除"), role: .destructive, action: onDelete)
                        }
                    } label: {
                        HugeIconView(.more, size: 15)
                    }
                    .menuIndicator(.hidden)
                    .buttonStyle(.glass)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}

private struct MachineFormSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    @State private var name: String
    @State private var host: String
    @State private var port: UInt16
    @State private var notes: String
    @State private var macAddress: String
    @State private var group: String
    @State private var alternateHostsText: String
    @State private var isFavorite: Bool
    @State private var autoUnlockOnConnect: Bool
    @State private var unlockUsername: String
    @State private var unlockPassword: String = ""
    @State private var hasSavedPassword: Bool
    @State private var clearSavedPassword: Bool = false

    private let originalCredentialKey: String
    var onSave: (String, String, UInt16, String, String, String, [String], Bool, Bool) -> Void

    init(
        title: String,
        initialName: String = "",
        initialHost: String = "",
        initialPort: UInt16 = 7788,
        initialNotes: String = "",
        initialMAC: String = "",
        initialGroup: String = "",
        initialAlternateHosts: String = "",
        initialFavorite: Bool = false,
        initialAutoUnlock: Bool = false,
        onSave: @escaping (String, String, UInt16, String, String, String, [String], Bool, Bool) -> Void
    ) {
        self.title = title
        self._name = State(initialValue: initialName)
        self._host = State(initialValue: initialHost)
        self._port = State(initialValue: initialPort)
        self._notes = State(initialValue: initialNotes)
        self._macAddress = State(initialValue: initialMAC)
        self._group = State(initialValue: initialGroup)
        self._alternateHostsText = State(initialValue: initialAlternateHosts)
        self._isFavorite = State(initialValue: initialFavorite)
        self._autoUnlockOnConnect = State(initialValue: initialAutoUnlock)
        let key = UnlockCredentialStore.accountKey(host: initialHost, port: initialPort)
        self.originalCredentialKey = initialHost.isEmpty ? "" : key
        let existing = initialHost.isEmpty ? nil : UnlockCredentialStore.loadCredential(forKey: key)
        self._unlockUsername = State(initialValue: existing?.username ?? "")
        self._hasSavedPassword = State(initialValue: existing != nil)
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.title2.weight(.bold))
            Form {
                Section {
                    TextField(L10n.t("Name", "名称"), text: $name, prompt: Text(L10n.t("e.g. Mac mini", "例如 Mac mini")))
                    TextField(L10n.t("IP / Hostname", "IP / 主机名"), text: $host, prompt: Text(L10n.t("LAN, IPv6, Tailscale IP or MagicDNS", "局域网 IP / IPv6 / Tailscale IP 或 MagicDNS")))
                    TextField(L10n.t("Backup Hosts", "备用地址"), text: $alternateHostsText, prompt: Text(L10n.t("Comma-separated failover IPs", "逗号分隔，断线自动故障切换")))
                    TextField(L10n.t("Port", "端口"), value: $port, format: .number.grouping(.never))
                    TextField(L10n.t("MAC (WoL)", "MAC 地址（唤醒）"), text: $macAddress, prompt: Text("AA:BB:CC:DD:EE:FF"))
                    TextField(L10n.t("Group", "设备分组"), text: $group, prompt: Text(L10n.t("e.g. Office / Home", "例如 办公室 / 家里")))
                    Toggle(L10n.t("Pin as Favorite", "置顶收藏"), isOn: $isFavorite)
                    TextField(L10n.t("Notes", "备注"), text: $notes)
                }

                Section(L10n.t("Auto-Unlock (Stored in macOS Keychain)", "锁屏自动解锁（仅存本机钥匙串）")) {
                    SecureField(
                        L10n.t("Mac Login Password", "系统登录密码"),
                        text: $unlockPassword,
                        prompt: Text(hasSavedPassword && !clearSavedPassword
                            ? L10n.t("Saved in Keychain (leave blank to keep)", "已保存在钥匙串（留空保持不变）")
                            : L10n.t("Optional — encrypted in local Keychain", "可选 — 仅加密存储在本机钥匙串"))
                    )
                    TextField(
                        L10n.t("Login Username (Optional)", "系统用户名（可选）"),
                        text: $unlockUsername,
                        prompt: Text(L10n.t("Only needed if Login Window asks for username", "仅在登录界面需要输入用户名时填写"))
                    )
                    Toggle(L10n.t("Auto-Unlock When Connecting", "连接时自动解锁锁屏"), isOn: $autoUnlockOnConnect)
                    if hasSavedPassword && !clearSavedPassword {
                        Button(L10n.t("Remove Saved Password from Keychain", "从钥匙串清除已存密码"), role: .destructive) {
                            clearSavedPassword = true
                            unlockPassword = ""
                            autoUnlockOnConnect = false
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(L10n.t("Cancel", "取消")) { dismiss() }
                    .buttonStyle(.glass)
                Button(L10n.t("Save", "保存")) {
                    let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
                    let newKey = UnlockCredentialStore.accountKey(host: trimmedHost, port: port)
                    if clearSavedPassword {
                        if !originalCredentialKey.isEmpty {
                            UnlockCredentialStore.deleteCredential(forKey: originalCredentialKey)
                        }
                        UnlockCredentialStore.deleteCredential(forKey: newKey)
                    } else if !unlockPassword.isEmpty {
                        if !originalCredentialKey.isEmpty && originalCredentialKey != newKey {
                            UnlockCredentialStore.deleteCredential(forKey: originalCredentialKey)
                        }
                        _ = UnlockCredentialStore.saveCredential(username: unlockUsername, password: unlockPassword, forKey: newKey)
                    } else if hasSavedPassword, !originalCredentialKey.isEmpty,
                              let existing = UnlockCredentialStore.loadCredential(forKey: originalCredentialKey) {
                        // Migrate or update optional username if host/port or username changed.
                        if originalCredentialKey != newKey || existing.username != unlockUsername.trimmingCharacters(in: .whitespacesAndNewlines) {
                            if originalCredentialKey != newKey {
                                UnlockCredentialStore.deleteCredential(forKey: originalCredentialKey)
                            }
                            _ = UnlockCredentialStore.saveCredential(username: unlockUsername, password: existing.password, forKey: newKey)
                        }
                    }
                    let alts = alternateHostsText
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    onSave(name, trimmedHost, port, notes, macAddress, group, alts, isFavorite, autoUnlockOnConnect)
                    dismiss()
                }
                .buttonStyle(.glassProminent)
                .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

private struct IncomingSessionApprovalSheet: View {
    let request: PendingSessionApproval
    var onDeny: () -> Void
    var onAllowViewOnly: () -> Void
    var onAllowFull: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.t("Incoming Remote Connection", "收到远程连接请求"))
                .font(.title2.weight(.bold))
            Text(L10n.t(
                "\"\(request.clientName)\" (\(request.clientDeviceID)) wants to connect to this Mac via \(request.viaTailscale ? "Tailscale" : "LAN").",
                "「\(request.clientName)」(\(request.clientDeviceID)) 正在通过\(request.viaTailscale ? " Tailscale " : "局域网")请求连接此 Mac。"
            ))
            .font(.callout)
            .foregroundStyle(.secondary)

            HStack {
                Button(L10n.t("Deny", "拒绝"), role: .destructive, action: onDeny)
                    .buttonStyle(.glass)
                Spacer()
                Button(L10n.t("View-Only", "仅允许观看"), action: onAllowViewOnly)
                    .buttonStyle(.glass)
                Button(L10n.t("Allow Control", "允许控制"), action: onAllowFull)
                    .buttonStyle(.glassProminent)
            }
        }
        .padding(22)
        .frame(width: 430)
    }
}

private struct IncomingPairingSheet: View {
    let request: PendingPairingRequest
    var onDeny: () -> Void
    var onAllow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.t("Pairing Request", "设备配对请求"))
                .font(.title2.weight(.bold))
            Text(L10n.t(
                "\"\(request.clientName)\" (\(request.clientDeviceID)) wants to pair with this Mac. Confirm the 6-digit code matches on both screens:",
                "「\(request.clientName)」(\(request.clientDeviceID)) 请求与此 Mac 配对。请确认两台设备屏幕上显示的 6 位校验码一致："
            ))
            .font(.callout)
            .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Text(request.sasCode)
                    .font(.system(size: 32, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(.blue.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
                Spacer()
            }

            HStack {
                Spacer()
                Button(L10n.t("Deny", "拒绝"), action: onDeny)
                    .buttonStyle(.glass)
                Button(L10n.t("Allow & Trust", "允许并信任"), action: onAllow)
                    .buttonStyle(.glassProminent)
            }
        }
        .padding(22)
        .frame(width: 400)
    }
}

private struct ClientPairingSheet: View {
    @Bindable var state: AppState
    let machine: MachineRecord
    var onPaired: () -> Void
    var onCancel: () -> Void

    @State private var mode: String = "sas" // "sas" or "code"
    @State private var sasCode: String = ""
    @State private var pairingCodeInput: String = ""
    @State private var statusText: String = ""
    @State private var errorText: String?
    @State private var busy = false
    @State private var pollTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.t("Pair with \(machine.name)", "配对设备：\(machine.name)"))
                .font(.title2.weight(.bold))

            Picker("", selection: $mode) {
                Text(L10n.t("In-Person (6-Digit Code)", "当面配对 (6 位校验码)")).tag("sas")
                Text(L10n.t("One-Time Code", "一次性配对码")).tag("code")
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if mode == "sas" {
                Text(L10n.t(
                    "Confirm this 6-digit code matches the popup on \"\(machine.name)\", then click Allow on the host.",
                    "请核对下方 6 位校验码与「\(machine.name)」弹窗一致，然后在被控端点击「允许并信任」。"
                ))
                .font(.callout)
                .foregroundStyle(.secondary)

                HStack {
                    Spacer()
                    if sasCode.isEmpty {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(sasCode)
                            .font(.system(size: 32, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(.blue.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
                    }
                    Spacer()
                }
                if !statusText.isEmpty {
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(L10n.t(
                    "Enter the 8-character one-time code generated in Settings on \"\(machine.name)\".",
                    "请输入在「\(machine.name)」设置中生成的 8 位一次性配对码。"
                ))
                .font(.callout)
                .foregroundStyle(.secondary)

                TextField("XXXX-XXXX", text: $pairingCodeInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.title3.monospaced())
            }

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button(L10n.t("Cancel", "取消")) {
                    pollTask?.cancel()
                    onCancel()
                }
                .buttonStyle(.glass)

                if mode == "code" {
                    Button(L10n.t("Pair & Connect", "配对并连接")) {
                        submitCodePairing()
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(busy || TailLinkSecurity.normalizePairingCode(pairingCodeInput).count < 8)
                }
            }
        }
        .padding(22)
        .frame(width: 420)
        .onAppear { startSASFlow() }
        .onChange(of: mode) { _, newMode in
            errorText = nil
            if newMode == "sas" {
                startSASFlow()
            } else {
                pollTask?.cancel()
            }
        }
        .onDisappear { pollTask?.cancel() }
    }

    private func startSASFlow() {
        pollTask?.cancel()
        sasCode = ""
        errorText = nil
        statusText = L10n.t("Requesting verification code…", "正在请求校验码…")
        pollTask = Task {
            let initRes = await state.startClientPairing(host: machine.host, port: machine.port, mode: "sas")
            guard !Task.isCancelled else { return }
            switch initRes {
            case .failure(let err):
                errorText = err.message
                statusText = ""
            case .success(let info):
                sasCode = info.sasCode
                statusText = L10n.t("Waiting for approval on host…", "等待被控端确认…")
                for _ in 0..<60 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled else { return }
                    let pollRes = await state.completeClientPairing(
                        host: machine.host, port: machine.port, requestID: info.requestID,
                        hostName: info.hostName, hostEdPub: info.hostEdPub,
                        clientNonce: info.clientNonce, hostNonce: info.hostNonce,
                        transcript: info.transcript, pairingCode: nil
                    )
                    switch pollRes {
                    case .success("approved"):
                        onPaired()
                        return
                    case .success("pending"):
                        continue
                    case .success(let st):
                        errorText = L10n.t("Pairing failed (\(st))", "配对未通过 (\(st))")
                        return
                    case .failure(let err):
                        errorText = err.message
                        return
                    }
                }
                errorText = L10n.t("Pairing timed out", "配对超时，请重试")
            }
        }
    }

    private func submitCodePairing() {
        busy = true
        errorText = nil
        let code = pairingCodeInput
        Task {
            defer { busy = false }
            let initRes = await state.startClientPairing(host: machine.host, port: machine.port, mode: "code")
            switch initRes {
            case .failure(let err):
                errorText = err.message
            case .success(let info):
                let compRes = await state.completeClientPairing(
                    host: machine.host, port: machine.port, requestID: info.requestID,
                    hostName: info.hostName, hostEdPub: info.hostEdPub,
                    clientNonce: info.clientNonce, hostNonce: info.hostNonce,
                    transcript: info.transcript, pairingCode: code
                )
                switch compRes {
                case .success("approved"):
                    onPaired()
                case .success(let st):
                    errorText = L10n.t("Pairing failed (\(st))", "配对未通过 (\(st))")
                case .failure(let err):
                    errorText = err.message
                }
            }
        }
    }
}
