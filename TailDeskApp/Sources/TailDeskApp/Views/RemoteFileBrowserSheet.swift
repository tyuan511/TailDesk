import AppKit
import SwiftUI

/// Liquid Glass Remote File Browser sheet allowing users to browse the remote Mac's
/// filesystem, pull files/folders directly to local Downloads, upload files, create folders, or move items to Trash.
struct RemoteFileBrowserSheet: View {
    @Bindable var session: RemoteSession
    @Environment(\.dismiss) private var dismiss
    @State private var newFolderName = ""
    @State private var showNewFolderAlert = false
    @State private var searchText = ""

    private var filteredEntries: [RemoteFileEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return session.remoteBrowseEntries }
        return session.remoteBrowseEntries.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("Remote Files · \(session.machine.name)", "远端文件浏览器 · \(session.machine.name)"))
                        .font(.headline)
                    Text(session.remoteBrowsePath.isEmpty ? "~" : session.remoteBrowsePath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer()
                Button(L10n.t("Upload to Downloads", "上传到远端下载目录")) {
                    session.pickAndSendFiles()
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
                .disabled(!session.isConnected || session.hostEnforcedViewOnly)

                Button(L10n.t("New Folder", "新建文件夹")) {
                    newFolderName = ""
                    showNewFolderAlert = true
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .disabled(!session.isConnected || session.hostEnforcedViewOnly)

                Button(L10n.t("Close", "关闭")) {
                    dismiss()
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
            .padding(16)

            Divider().opacity(0.3)

            // Quick path bar
            HStack(spacing: 8) {
                Button {
                    session.browseRemoteParent()
                } label: {
                    Text("↑ " + L10n.t("Up", "上级"))
                        .font(.caption)
                }
                .buttonStyle(.glass)
                .controlSize(.small)

                ForEach([
                    (L10n.t("Home", "主目录"), "~"),
                    (L10n.t("Desktop", "桌面"), "~/Desktop"),
                    (L10n.t("Downloads", "下载"), "~/Downloads"),
                    (L10n.t("Documents", "文稿"), "~/Documents"),
                ], id: \.1) { label, path in
                    Button(label) {
                        session.browseRemoteDirectory(path)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }

                Spacer()

                TextField(L10n.t("Filter…", "筛选…"), text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }
                    .frame(width: 150)

                Button {
                    session.browseRemoteDirectory(session.remoteBrowsePath.isEmpty ? "~" : session.remoteBrowsePath)
                } label: {
                    HugeIconView(.refresh, size: 13)
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider().opacity(0.25)

            if session.remoteBrowseLoading {
                VStack(spacing: 10) {
                    Spacer()
                    ProgressView()
                    Text(L10n.t("Loading remote directory…", "正在读取远端目录…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = session.remoteBrowseError {
                VStack(spacing: 10) {
                    Spacer()
                    HugeIconView(.alert, size: 28).foregroundStyle(.orange)
                    Text(err)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button(L10n.t("Back to Home", "返回主目录")) {
                        session.browseRemoteDirectory("~")
                    }
                    .buttonStyle(.glass)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredEntries.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text(L10n.t("This folder is empty", "此目录为空"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredEntries) { entry in
                    HStack(spacing: 10) {
                        HugeIconView(entry.isDirectory ? .folder : .file, size: 16)
                            .foregroundStyle(entry.isDirectory ? .cyan : .secondary)
                            .frame(width: 18)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.name)
                                .font(.callout)
                                .lineLimit(1)
                            if !entry.isDirectory {
                                Text(formatSize(entry.size))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        if entry.isDirectory {
                            Button(L10n.t("Open", "打开")) {
                                session.browseRemoteDirectory(entry.path)
                            }
                            .buttonStyle(.glass)
                            .controlSize(.mini)
                        }

                        Button(L10n.t("Download", "拉取")) {
                            session.pullRemoteFile(path: entry.path, name: entry.name)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.mini)
                        .disabled(!session.isConnected || session.hostEnforcedViewOnly)

                        Button(role: .destructive) {
                            session.deleteRemoteFile(path: entry.path)
                        } label: {
                            HugeIconView(.delete, size: 13)
                        }
                        .buttonStyle(.glass)
                        .controlSize(.mini)
                        .disabled(!session.isConnected || session.hostEnforcedViewOnly)
                        .help(L10n.t("Move to Trash", "移到废纸篓"))
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        if entry.isDirectory {
                            session.browseRemoteDirectory(entry.path)
                        } else {
                            session.pullRemoteFile(path: entry.path, name: entry.name)
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(width: 680, height: 480)
        .containerBackground(.thinMaterial, for: .window)
        .overlay(alignment: .bottom) {
            if let toast = session.transientToast {
                Text(toast)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: Capsule())
                    .padding(.bottom, 12)
                    .allowsHitTesting(false)
            }
        }
        .onAppear {
            session.browseRemoteDirectory(session.remoteBrowsePath.isEmpty ? "~" : session.remoteBrowsePath)
        }
        .alert(L10n.t("New Remote Folder", "新建远端文件夹"), isPresented: $showNewFolderAlert) {
            TextField(L10n.t("Folder name", "文件夹名称"), text: $newFolderName)
            Button(L10n.t("Cancel", "取消"), role: .cancel) {}
            Button(L10n.t("Create", "创建")) {
                let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                let base = session.remoteBrowsePath.isEmpty ? "~" : session.remoteBrowsePath
                session.createRemoteFolder(at: (base as NSString).appendingPathComponent(name))
            }
        }
    }

    private func formatSize(_ n: UInt64) -> String {
        let b = Double(n)
        if b < 1024 { return "\(n) B" }
        if b < 1024 * 1024 { return String(format: "%.1f KB", b / 1024) }
        if b < 1024 * 1024 * 1024 { return String(format: "%.1f MB", b / (1024 * 1024)) }
        return String(format: "%.2f GB", b / (1024 * 1024 * 1024))
    }
}
