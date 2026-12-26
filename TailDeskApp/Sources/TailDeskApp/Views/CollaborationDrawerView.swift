import AppKit
import SwiftUI

/// Lightweight built-in Host ↔ Client text chat & synced clipboard history drawer
/// for remote assistance without switching to third-party messaging apps.
struct CollaborationDrawerView: View {
    @Bindable var session: RemoteSession
    @State private var selectedTab: Int = 0 // 0 = Chat, 1 = Clipboard History
    @State private var draftMessage: String = ""
    @State private var hoverClose = false
    var onClose: () -> Void

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: $selectedTab) {
                    Text(L10n.t("Quick Chat", "远程对话")).tag(0)
                    Text(L10n.t("Clipboard (\(session.clipboardHistory.count))", "剪贴板历史 (\(session.clipboardHistory.count))")).tag(1)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Button(action: onClose) {
                    HugeIconView(.cancel, size: 11)
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(Color.primary.opacity(hoverClose ? 0.10 : 0.0))
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .onHover { hoverClose = $0 }
                .help(L10n.t("Close", "关闭"))
            }
            .padding(12)

            Divider().opacity(0.18)

            if selectedTab == 0 {
                chatBody
            } else {
                clipboardBody
            }
        }
        .frame(width: 316, height: 396)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.26), radius: 18, y: 8)
    }

    private var chatBody: some View {
        VStack(spacing: 0) {
            if session.chatMessages.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    HugeIconView(.chat, size: 24)
                        .foregroundStyle(.tertiary)
                    Text(L10n.t("Send quick messages directly to the host Mac", "直接向被控端发送文字消息（对方屏幕将即时弹窗提示）"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                    Spacer()
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(session.chatMessages) { msg in
                                HStack {
                                    if msg.isLocal { Spacer(minLength: 36) }
                                    VStack(alignment: msg.isLocal ? .trailing : .leading, spacing: 2) {
                                        Text(msg.text)
                                            .font(.callout)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(
                                                msg.isLocal ? Color.accentColor.opacity(0.28) : Color.primary.opacity(0.08),
                                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            )
                                            .textSelection(.enabled)
                                        Text(msg.sender)
                                            .font(.system(size: 9))
                                            .foregroundStyle(.tertiary)
                                    }
                                    if !msg.isLocal { Spacer(minLength: 36) }
                                }
                                .id(msg.id)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: session.chatMessages.count) { _, _ in
                        if let last = session.chatMessages.last {
                            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }
            }

            Divider().opacity(0.18)

            HStack(spacing: 8) {
                TextField(L10n.t("Type message…", "输入消息…"), text: $draftMessage)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(Color.primary.opacity(0.07))
                    )
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }
                    .onSubmit(sendDraft)
                Button(L10n.t("Send", "发送"), action: sendDraft)
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .disabled(draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(10)
        }
    }

    private func sendDraft() {
        let trimmed = draftMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        session.sendChatMessage(trimmed)
        draftMessage = ""
    }

    private var clipboardBody: some View {
        Group {
            if session.clipboardHistory.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text(L10n.t("No synced clipboard items yet", "暂无剪贴板同步历史"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(session.clipboardHistory) { item in
                            HStack(alignment: .top, spacing: 8) {
                                HugeIconView(item.kind == "image" ? .image : .clipboard, size: 14)
                                    .foregroundStyle(item.direction == "remote" ? .green : .cyan)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.preview)
                                        .font(.caption)
                                        .lineLimit(2)
                                    Text(item.direction == "remote" ? L10n.t("From remote", "来自远端") : L10n.t("From this Mac", "来自本机"))
                                        .font(.system(size: 9))
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer()
                                if let text = item.fullText {
                                    Button(L10n.t("Copy", "复制")) {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(text, forType: .string)
                                        session.showToast(L10n.t("Copied to clipboard", "已复制到剪贴板"))
                                    }
                                    .buttonStyle(.glass)
                                    .controlSize(.mini)
                                }
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                    .padding(10)
                }
            }
        }
    }
}
