import SwiftUI

/// `⌘K` Quick Switcher / Launcher for instantly searching and connecting to any discovered or saved Mac.
struct QuickConnectSheet: View {
    @Bindable var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var matches: [DiscoveredHostEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return state.discoveredDevices }
        return state.discoveredDevices.filter {
            $0.name.localizedCaseInsensitiveContains(q) ||
            $0.host.localizedCaseInsensitiveContains(q) ||
            $0.machine.group.localizedCaseInsensitiveContains(q) ||
            $0.machine.notes.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(L10n.t("Quick Connect — type Mac name, IP, or group…", "快速连接 — 输入 Mac 名称、IP 或分组…"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($searchFocused)
                    .onSubmit {
                        if let online = matches.first(where: { $0.isOnline }) {
                            state.requestConnect(to: online)
                            dismiss()
                        } else if let wol = matches.first(where: { !$0.machine.macAddress.isEmpty }) {
                            state.wakeDevice(wol.machine)
                            dismiss()
                        }
                    }
                Text("⇧⌘K")
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
            }
            .padding(16)

            Divider().opacity(0.3)

            if matches.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text(L10n.t("No matching Macs", "未找到匹配的设备"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(height: 220)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(matches) { entry in
                            Button {
                                if entry.isOnline {
                                    state.requestConnect(to: entry)
                                    dismiss()
                                } else if !entry.machine.macAddress.isEmpty {
                                    state.wakeDevice(entry.machine)
                                    dismiss()
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    StatusDot(active: entry.isOnline, color: .green)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(entry.name)
                                                .font(.callout.weight(.semibold))
                                            if entry.machine.isFavorite {
                                                Image(systemName: "star.fill")
                                                    .font(.caption2)
                                                    .foregroundStyle(.yellow)
                                            }
                                            if !entry.machine.group.isEmpty {
                                                Text(entry.machine.group)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1)
                                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                            }
                                        }
                                        Text("\(entry.host) · \(L10n.sourceLabel(for: entry.source))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if state.sessions[entry.id] != nil {
                                        Text(L10n.t("Open", "查看"))
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.cyan)
                                    } else if let rtt = entry.rttMs, entry.isOnline {
                                        Text(String(format: "%.0f ms", rtt))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    } else if !entry.isOnline && !entry.machine.macAddress.isEmpty {
                                        Text(L10n.t("Wake (WoL)", "唤醒"))
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.orange)
                                    } else {
                                        Text(L10n.t("Offline", "离线"))
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .contentShape(Rectangle())
                                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 300)
            }
        }
        .frame(width: 500)
        .onAppear { searchFocused = true }
    }
}
