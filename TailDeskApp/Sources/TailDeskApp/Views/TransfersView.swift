import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum TransferFilter: String, CaseIterable, Identifiable {
    case all
    case active
    case completed
    case failed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: L10n.t("All", "全部")
        case .active: L10n.t("Active", "进行中")
        case .completed: L10n.t("Completed", "已完成")
        case .failed: L10n.t("Failed", "失败")
        }
    }
}

struct TransfersView: View {
    @Bindable var state: AppState
    @State private var filter: TransferFilter = .all
    @State private var searchText: String = ""
    @State private var isDropTargeted: Bool = false
    @State private var renamingItem: FileTransferItem?
    @State private var renameDraft: String = ""
    @State private var confirmTrashItem: FileTransferItem?

    private var activeCount: Int {
        state.transfers.filter { $0.isActive }.count
    }

    private var completedCount: Int {
        state.transfers.filter { $0.isSucceeded }.count
    }

    private var failedCount: Int {
        state.transfers.filter { $0.isFailed }.count
    }

    private var retryableFailedCount: Int {
        state.transfers.filter { $0.isFailed && $0.direction == "send" && $0.sourcePath != nil }.count
    }

    private var filteredTransfers: [FileTransferItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return state.transfers.filter { item in
            switch filter {
            case .all: break
            case .active: if !item.isActive { return false }
            case .completed: if !item.isSucceeded { return false }
            case .failed: if !item.isFailed { return false }
            }
            guard !q.isEmpty else { return true }
            return item.fileName.localizedCaseInsensitiveContains(q)
                || (item.peerName?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    private var abbreviatedDownloadDir: String {
        let home = NSHomeDirectory()
        if state.downloadDir == home { return "~" }
        if state.downloadDir.hasPrefix(home + "/") {
            return "~" + state.downloadDir.dropFirst(home.count)
        }
        return state.downloadDir
    }

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        VStack(alignment: .leading, spacing: 18) {
            transferWorkbenchCard

            if !state.transfers.isEmpty {
                taskToolbar

                if filteredTransfers.isEmpty {
                    filteredEmptyCard
                } else {
                    GlassCard(cornerRadius: 20, padding: 0) {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(filteredTransfers.enumerated()), id: \.element.id) { idx, item in
                                if idx > 0 {
                                    Divider()
                                        .opacity(0.18)
                                        .padding(.leading, 62)
                                }
                                TransferTaskRow(
                                    item: item,
                                    state: state,
                                    onRename: { startRename(item) },
                                    onConfirmTrash: { confirmTrashItem = item }
                                )
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            } else {
                emptyTransfersView
            }
        }
        .sheet(item: $renamingItem) { item in
            TransferRenameSheet(
                item: item,
                draft: $renameDraft,
                onCancel: { renamingItem = nil },
                onSave: {
                    if state.renameTransferFile(item, to: renameDraft) {
                        renamingItem = nil
                    }
                }
            )
        }
        .alert(
            L10n.t("Move File to Trash?", "将文件移到废纸篓？"),
            isPresented: Binding(
                get: { confirmTrashItem != nil },
                set: { if !$0 { confirmTrashItem = nil } }
            ),
            presenting: confirmTrashItem
        ) { item in
            Button(L10n.t("Cancel", "取消"), role: .cancel) {
                confirmTrashItem = nil
            }
            Button(L10n.t("Move to Trash", "移到废纸篓"), role: .destructive) {
                state.trashFileAndRemoveTransfer(item)
                confirmTrashItem = nil
            }
        } message: { item in
            Text(L10n.t(
                "\"\(item.fileName)\" will be moved to the Trash and removed from the transfer list.",
                "「\(item.fileName)」将被移到废纸篓，并从传输列表中移除。"
            ))
        }
    }

    // MARK: - Top Workbench Card (Drop Zone + Target + Download Directory)

    private var transferWorkbenchCard: some View {
        let targets = state.activeTransferTargets
        let currentTargetLabel = targets.first(where: { $0.id == state.resolvedTransferTargetID() })?.label ?? targets.first?.label

        return GlassCard(cornerRadius: 20, padding: 0) {
            VStack(spacing: 0) {
                // Drop / Send area
                HStack(spacing: 16) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(isDropTargeted ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                            .frame(width: 48, height: 48)
                        HugeIconView(.uploadTray, size: 22)
                            .foregroundStyle(isDropTargeted ? Color.accentColor : (state.canTransferFiles ? Color.accentColor : Color.secondary))
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        Text(isDropTargeted
                             ? (currentTargetLabel.map { L10n.t("Drop to send to \($0)", "松手立即发送到「\($0)」") }
                                ?? L10n.t("Drop files to send", "松手立即发送文件"))
                             : L10n.t("Drop files or folders here to send", "拖拽文件或文件夹到这里发送"))
                            .font(.headline)
                            .lineLimit(1)

                        HStack(spacing: 8) {
                            StatusDot(active: state.canTransferFiles, color: .green)
                            if targets.count > 1 {
                                Text(L10n.t("Target:", "发送到："))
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
                                .controlSize(.small)
                                .frame(maxWidth: 220, alignment: .leading)
                            } else if let targetLabel = currentTargetLabel {
                                Text(L10n.t("Ready to send to \(targetLabel)", "已就绪 · 目标设备：\(targetLabel)"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else {
                                Text(L10n.t("No active connection · Connect a device to start transferring", "未连接设备 · 连接后即可双向高速传输"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }

                    Spacer(minLength: 12)

                    Button {
                        state.pickAndSendFilesToSelectedTarget()
                    } label: {
                        HStack(spacing: 6) {
                            HugeIconView(.fileUpload, size: 14)
                            Text(L10n.t("Send Files", "选择文件 / 文件夹"))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 4)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .disabled(!state.canTransferFiles)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                .background {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.accentColor.opacity(0.07))
                            .overlay {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(Color.accentColor.opacity(0.65), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                            }
                            .padding(6)
                    }
                }

                Divider().opacity(0.18)

                // Download directory footer bar
                HStack(spacing: 10) {
                    HugeIconView(.folder, size: 14)
                        .foregroundStyle(.secondary)
                    Text(L10n.t("Receive Folder", "接收目录"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(abbreviatedDownloadDir)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(state.downloadDir)

                    Spacer(minLength: 12)

                    Button {
                        try? FileManager.default.createDirectory(atPath: state.downloadDir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(URL(fileURLWithPath: state.downloadDir))
                    } label: {
                        Text(L10n.t("Open", "打开目录"))
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)

                    Button {
                        state.pickDownloadDirectory()
                    } label: {
                        Text(L10n.t("Change…", "更改目录"))
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard !providers.isEmpty else { return false }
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
        .animation(.easeInOut(duration: 0.16), value: isDropTargeted)
    }

    // MARK: - Task Filter, Search & One-Click Cleanup Bar

    private var taskToolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                filterPill(.all, count: state.transfers.count)
                filterPill(.active, count: activeCount)
                filterPill(.completed, count: completedCount)
                filterPill(.failed, count: failedCount)
            }

            Spacer(minLength: 8)

            // Compact capsule search field
            HStack(spacing: 6) {
                HugeIconView(.search, size: 12)
                    .foregroundStyle(.secondary)
                TextField(L10n.t("Filter tasks…", "筛选任务…"), text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.caption)
                    .frame(width: 128)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        HugeIconView(.cancel, size: 10)
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("Clear search", "清空搜索"))
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Color.primary.opacity(0.06), in: Capsule())

            Button {
                state.clearCompletedTransfers()
            } label: {
                HStack(spacing: 5) {
                    HugeIconView(.delete, size: 12)
                    Text(L10n.t("Clear Completed", "清理已完成"))
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .frame(height: 26)
                .contentShape(Capsule())
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(completedCount == 0)
            .help(L10n.t("Remove all completed transfers from the list", "一键清理所有已完成的传输记录"))

            Menu {
                if retryableFailedCount > 0 {
                    Button {
                        state.retryAllFailedTransfers()
                    } label: {
                        HugeLabel(L10n.t("Retry All Failed (\(retryableFailedCount))", "重试全部失败 (\(retryableFailedCount))"), icon: .reload, size: 13)
                    }
                }
                if activeCount > 0 {
                    Button(role: .destructive) {
                        state.cancelAllActiveTransfers()
                    } label: {
                        HugeLabel(L10n.t("Cancel All Active (\(activeCount))", "取消全部进行中 (\(activeCount))"), icon: .cancelCircle, size: 13)
                    }
                }
                if retryableFailedCount > 0 || activeCount > 0 {
                    Divider()
                }
                Button {
                    state.clearCompletedTransfers()
                } label: {
                    HugeLabel(L10n.t("Clear Completed (\(completedCount))", "清理已完成 (\(completedCount))"), icon: .checkCircle, size: 13)
                }
                .disabled(completedCount == 0)

                Button {
                    state.clearFailedTransfers()
                } label: {
                    HugeLabel(L10n.t("Clear Failed & Cancelled (\(failedCount))", "清理失败与已取消 (\(failedCount))"), icon: .alert, size: 13)
                }
                .disabled(failedCount == 0)

                Divider()

                Button(role: .destructive) {
                    state.clearAllFinishedTransfers()
                } label: {
                    HugeLabel(L10n.t("Clear All Finished History", "清空全部历史记录"), icon: .delete, size: 13)
                }
                .disabled(completedCount + failedCount == 0)
            } label: {
                HugeIconView(.more, size: 14)
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.primary.opacity(0.06), in: Circle())
                    .contentShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help(L10n.t("Batch Actions", "批量管理任务"))
        }
    }

    private func filterPill(_ target: TransferFilter, count: Int) -> some View {
        let selected = filter == target
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                filter = target
            }
        } label: {
            HStack(spacing: 5) {
                Text(target.title)
                    .font(.caption.weight(selected ? .semibold : .medium))
                if count > 0 {
                    Text("\(count)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.08),
                            in: Capsule()
                        )
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(
                selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Empty States

    private var emptyTransfersView: some View {
        GlassCard(cornerRadius: 20, padding: 34) {
            VStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color.primary.opacity(0.05))
                        .frame(width: 52, height: 52)
                    HugeIconView(.transfers, size: 22)
                        .foregroundStyle(.secondary)
                }

                Text(state.canTransferFiles
                     ? L10n.t("No File Transfers Yet", "暂无传输任务")
                     : L10n.t("Ready for High-Speed File Transfer", "连接设备后即可双向高速传输"))
                    .font(.headline)

                Text(state.canTransferFiles
                     ? L10n.t("Drag files onto the card above, pick files, or paste with ⌘C / ⌘V inside the remote viewer.", "将文件拖入上方卡片、点击选择文件，或在远程桌面窗口内直接 ⌘C / ⌘V 粘贴发送。")
                     : L10n.t("TailLink transfers files and folders directly over encrypted peer-to-peer UDP with SHA-256 verification and resume support.", "通过 TailLink 点对点加密通道直传文件与文件夹，支持断点续传与 SHA-256 校验。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)

                if !state.canTransferFiles {
                    Button {
                        state.selectedSection = .devices
                    } label: {
                        HStack(spacing: 6) {
                            HugeIconView(.computer, size: 14)
                            Text(L10n.t("Go to Devices", "前往设备列表"))
                        }
                        .padding(.horizontal, 6)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var filteredEmptyCard: some View {
        GlassCard(cornerRadius: 18, padding: 26) {
            VStack(spacing: 10) {
                Text(L10n.t("No matching transfer tasks", "没有符合条件的传输任务"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                Button(L10n.t("Show All Tasks", "显示全部任务")) {
                    filter = .all
                    searchText = ""
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func startRename(_ item: FileTransferItem) {
        renameDraft = item.fileName
        renamingItem = item
    }
}

// MARK: - Single Transfer Task Row

private struct TransferTaskRow: View {
    let item: FileTransferItem
    @Bindable var state: AppState
    var onRename: () -> Void
    var onConfirmTrash: () -> Void
    @State private var isHovered = false

    private var badgeColor: Color {
        if item.isFailed { return .red }
        return item.direction == "send" ? .cyan : .green
    }

    private var badgeIcon: HugeIcon {
        if item.isFailed { return .alert }
        return item.direction == "send" ? .arrowUpCircle : .arrowDownCircle
    }

    private var canRetry: Bool {
        item.isFailed && item.direction == "send" && item.sourcePath != nil
    }

    private var canResume: Bool {
        canRetry && item.confirmedResumeOffset > 0 && item.confirmedResumeOffset < item.totalBytes
    }

    private var canTrashLocalFile: Bool {
        item.isSucceeded && item.direction == "receive" && item.localFileExists
    }

    private var canMoveLocalFile: Bool {
        item.isSucceeded && item.direction == "receive" && item.localFileExists
    }

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(badgeColor.opacity(0.12))
                    .frame(width: 36, height: 36)
                HugeIconView(badgeIcon, size: 18)
                    .foregroundStyle(badgeColor)
            }

            VStack(alignment: .leading, spacing: 5) {
                // Line 1: Filename + peer + verified badge
                HStack(spacing: 7) {
                    Text(item.fileName)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let peer = item.peerName, !peer.isEmpty {
                        Text(peer)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .lineLimit(1)
                    }

                    if item.isSucceeded && item.verified {
                        HugeIconView(.shieldKey, size: 12)
                            .foregroundStyle(.green)
                            .help(L10n.t("SHA-256 verified", "SHA-256 完整性已校验"))
                    }
                }

                // Line 2 (Active only): Progress bar
                if item.isActive {
                    ProgressView(value: item.progress)
                        .tint(badgeColor)
                }

                // Line 3: Metadata & status
                HStack(spacing: 8) {
                    if item.isActive {
                        Text("\(formatBytes(item.transferredBytes)) / \(formatBytes(item.totalBytes))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text("\(Int((item.progress * 100).rounded()))%")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(.primary.opacity(0.8))
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(item.totalBytes == 0
                             ? L10n.t("Preparing…", "准备中…")
                             : formatTransferSpeed(item.speedMbps))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if let eta = item.estimatedRemainingSeconds {
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text(formatETA(eta))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } else if let err = item.error {
                        Text(err)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.red)
                            .lineLimit(1)
                        if item.totalBytes > 0 {
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text("\(formatBytes(item.transferredBytes)) / \(formatBytes(item.totalBytes))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(Self.timeFormatter.string(from: item.createdAt))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    } else {
                        Text(formatBytes(item.totalBytes))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(item.direction == "send"
                             ? L10n.t("Sent", "已发送")
                             : (item.localFileExists ? L10n.t("Saved", "已保存") : L10n.t("File moved or removed", "本地文件已移走")))
                            .font(.caption2)
                            .foregroundStyle(item.direction == "receive" && !item.localFileExists ? .orange : .secondary)
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(Self.timeFormatter.string(from: item.createdAt))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Spacer(minLength: 8)

            // Trailing actions
            HStack(spacing: 6) {
                if item.isActive {
                    Button {
                        state.cancelFileTransfer(item)
                    } label: {
                        HStack(spacing: 4) {
                            HugeIconView(.cancelCircle, size: 13)
                            Text(L10n.t("Cancel", "取消"))
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .help(L10n.t("Cancel transfer", "取消当前传输"))
                } else if item.isFailed {
                    if canRetry {
                        Button {
                            state.retryFileTransfer(item)
                        } label: {
                            HStack(spacing: 4) {
                                HugeIconView(.reload, size: 12)
                                Text(canResume ? L10n.t("Resume", "断点续传") : L10n.t("Retry", "重试"))
                                    .font(.caption.weight(.medium))
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    }

                    rowIconButton(
                        icon: .delete,
                        helpText: L10n.t("Remove record", "删除此记录"),
                        tint: .secondary
                    ) {
                        state.removeTransferRecord(item)
                    }
                } else {
                    if let path = item.localFilePath, FileManager.default.fileExists(atPath: path) {
                        rowIconButton(
                            icon: .folder,
                            helpText: L10n.t("Show in Finder", "在 Finder 中显示"),
                            tint: .secondary
                        ) {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                        }
                    }

                    Menu {
                        taskMenuItems
                    } label: {
                        HugeIconView(.more, size: 14)
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(Color.primary.opacity(isHovered ? 0.08 : 0.04), in: Circle())
                            .contentShape(Circle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .help(L10n.t("More actions", "编辑与管理任务"))

                    rowIconButton(
                        icon: .cancel,
                        helpText: L10n.t("Remove record", "移除此记录"),
                        tint: .secondary
                    ) {
                        state.removeTransferRecord(item)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(isHovered ? Color.primary.opacity(0.035) : Color.clear)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture(count: 2) {
            if item.isSucceeded, let path = item.localFilePath, FileManager.default.fileExists(atPath: path) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        }
        .contextMenu {
            taskMenuItems
        }
    }

    @ViewBuilder
    private var taskMenuItems: some View {
        if item.isActive {
            Button(role: .destructive) {
                state.cancelFileTransfer(item)
            } label: {
                HugeLabel(L10n.t("Cancel Transfer", "取消传输"), icon: .cancelCircle, size: 13)
            }
        } else {
            if let path = item.localFilePath, FileManager.default.fileExists(atPath: path) {
                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                } label: {
                    HugeLabel(L10n.t("Open File", "打开文件"), icon: .file, size: 13)
                }
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                } label: {
                    HugeLabel(L10n.t("Show in Finder", "在 Finder 中显示"), icon: .folder, size: 13)
                }
                Divider()
            }

            if canRetry {
                Button {
                    state.retryFileTransfer(item)
                } label: {
                    HugeLabel(canResume ? L10n.t("Resume Transfer", "断点续传") : L10n.t("Retry Transfer", "重试传输"), icon: .reload, size: 13)
                }
            }

            if item.isSucceeded && item.localFileExists && state.canTransferFiles {
                let targets = state.activeTransferTargets
                if targets.count > 1 {
                    Menu {
                        ForEach(targets, id: \.id) { target in
                            Button(target.label) {
                                state.resendTransfer(item, toTargetID: target.id)
                            }
                        }
                    } label: {
                        HugeLabel(L10n.t("Send Again to…", "重新发送到…"), icon: .fileUpload, size: 13)
                    }
                } else {
                    Button {
                        state.resendTransfer(item)
                    } label: {
                        HugeLabel(L10n.t("Send Again", "重新发送"), icon: .fileUpload, size: 13)
                    }
                }
            }

            Button {
                onRename()
            } label: {
                HugeLabel(
                    item.direction == "receive" && item.localFileExists
                        ? L10n.t("Rename File…", "重命名文件…")
                        : L10n.t("Edit Task Name…", "修改任务名称…"),
                    icon: .editPen,
                    size: 13
                )
            }

            if canMoveLocalFile {
                Button {
                    state.moveReceivedTransferFile(item)
                } label: {
                    HugeLabel(L10n.t("Move to Folder…", "移动到其他目录…"), icon: .folder, size: 13)
                }
            }

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.localFilePath ?? item.fileName, forType: .string)
                state.showToast(L10n.t("Copied to clipboard", "已复制到剪贴板"))
            } label: {
                HugeLabel(
                    item.localFilePath != nil
                        ? L10n.t("Copy Path", "复制文件路径")
                        : L10n.t("Copy Name", "复制文件名"),
                    icon: .copy,
                    size: 13
                )
            }

            Divider()

            if canTrashLocalFile {
                Button(role: .destructive) {
                    onConfirmTrash()
                } label: {
                    HugeLabel(L10n.t("Move to Trash & Remove", "移到废纸篓并移除"), icon: .delete, size: 13)
                }
            }

            Button(role: .destructive) {
                state.removeTransferRecord(item)
            } label: {
                HugeLabel(L10n.t("Remove from List", "仅从列表移除"), icon: .cancel, size: 13)
            }
        }
    }

    private func rowIconButton(icon: HugeIcon, helpText: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HugeIconView(icon, size: 13)
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(Color.primary.opacity(isHovered ? 0.08 : 0.04), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(helpText)
    }

    private func formatTransferSpeed(_ mbps: Double) -> String {
        let mbytesPerSec = mbps / 8.0
        if mbytesPerSec >= 1.0 {
            return String(format: "%.1f MB/s", mbytesPerSec)
        }
        return String(format: "%.0f KB/s", max(0, mbytesPerSec * 1024.0))
    }

    private func formatETA(_ seconds: Double) -> String {
        let s = max(1, Int(seconds.rounded()))
        if s < 60 {
            return L10n.t("\(s)s left", "剩余 \(s)s")
        }
        let m = s / 60
        let rem = s % 60
        if m < 60 {
            return L10n.t("\(m)m \(rem)s left", "剩余 \(m)分\(rem)秒")
        }
        let h = m / 60
        let remM = m % 60
        return L10n.t("\(h)h \(remM)m left", "剩余 \(h)小时\(remM)分")
    }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df
    }()
}

// MARK: - Rename Sheet

private struct TransferRenameSheet: View {
    let item: FileTransferItem
    @Binding var draft: String
    var onCancel: () -> Void
    var onSave: () -> Void

    private var renamesOnDisk: Bool {
        item.direction == "receive" && item.localFileExists
    }

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                HugeIconView(.editPen, size: 18)
                    .foregroundStyle(Color.accentColor)
                Text(renamesOnDisk
                     ? L10n.t("Rename Downloaded File", "重命名已接收文件")
                     : L10n.t("Edit Task Name", "修改传输任务名称"))
                    .font(.headline)
            }

            VStack(alignment: .leading, spacing: 6) {
                TextField(L10n.t("File name", "输入新名称"), text: $draft)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }
                    .onSubmit {
                        if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            onSave()
                        }
                    }

                Text(renamesOnDisk
                     ? L10n.t("This will rename the file in your receive folder and update the record.", "将直接重命名本地接收目录中的文件，并同步更新任务记录。")
                     : L10n.t("Updates the display name in the transfer history list.", "仅更新当前传输列表中的任务显示名称。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button(L10n.t("Cancel", "取消"), action: onCancel)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("Save", "保存"), action: onSave)
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}
