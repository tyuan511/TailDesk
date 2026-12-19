import AppKit
import SwiftUI

struct SettingsView: View {
    @Bindable var state: AppState
    @State private var showAdvanced = false

    private var targetFpsSubtitle: String {
        if let disp = state.hostDisplays.first(where: { $0.id == state.hostActiveDisplayID }),
           Double(state.qualityConfig.targetFps) > disp.refreshRate + 1 {
            return "当前显示器物理上限 \(Int(disp.refreshRate))Hz；ProMotion / 高刷屏最高支持 120 FPS"
        }
        return "设定画面采集与编码帧率上限（最高支持 120 FPS）"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            // 1. 画面与网络
            SettingsGroup(title: "画面与网络") {
                SettingsRow(
                    title: "目标码率",
                    subtitle: state.currentBitrateChoice == 0 ? "根据网络带宽自动动态调节（最高 40 Mbps）" : "固定上限 \(state.currentBitrateChoice) Mbps"
                ) {
                    Picker("目标码率", selection: Binding(
                        get: { state.currentBitrateChoice },
                        set: { state.setBitrateChoice($0) }
                    )) {
                        Text("自动自适应").tag(0)
                        Text("10 Mbps").tag(10)
                        Text("20 Mbps").tag(20)
                        Text("35 Mbps").tag(35)
                        Text("50 Mbps").tag(50)
                        Text("80 Mbps").tag(80)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 156, alignment: .trailing)
                }

                SettingsDivider()

                SettingsRow(
                    title: "分辨率",
                    subtitle: "按比例调整被控端采集与编码分辨率"
                ) {
                    Picker("分辨率", selection: Binding(
                        get: { state.currentResolutionChoice },
                        set: { state.setResolutionChoice($0) }
                    )) {
                        Text(state.resolutionTitle(for: "hidpi_100")).tag("hidpi_100")
                        Text(state.resolutionTitle(for: "hidpi_75")).tag("hidpi_75")
                        Text(state.resolutionTitle(for: "1x_100")).tag("1x_100")
                        Text(state.resolutionTitle(for: "1x_75")).tag("1x_75")
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 210, alignment: .trailing)
                }

                SettingsDivider()

                SettingsRow(
                    title: "目标帧率",
                    subtitle: targetFpsSubtitle
                ) {
                    Picker("目标帧率", selection: Binding(
                        get: { state.qualityConfig.targetFps },
                        set: { state.setTargetFps($0) }
                    )) {
                        Text("30").tag(UInt32(30))
                        Text("60").tag(UInt32(60))
                        Text("90").tag(UInt32(90))
                        Text("120").tag(UInt32(120))
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 190)
                }

                SettingsDivider()

                SettingsToggleRow(
                    title: "10-bit 色彩",
                    subtitle: "启用 HEVC Main10（P010）减少色带断层",
                    isOn: Binding(
                        get: { state.qualityConfig.prefer10bit },
                        set: { _ in state.toggle10BitColor() }
                    )
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: "Wi-Fi 突发平滑",
                    subtitle: "平滑无线网络数据包发送，减少画面卡顿与抖动",
                    isOn: Binding(
                        get: { state.qualityConfig.wifiPacing },
                        set: { v in
                            var cfg = state.qualityConfig
                            cfg.wifiPacing = v
                            state.applyQualityConfig(cfg)
                        }
                    )
                )
            }

            // 2. 交互与音频
            SettingsGroup(title: "交互与音频") {
                SettingsToggleRow(
                    title: "远端立体声音频",
                    subtitle: "主控时播放被控设备的系统声音",
                    isOn: $state.audioEnabled
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: "双向剪贴板",
                    subtitle: "在两台 Mac 间自动同步文本与文件",
                    isOn: $state.clipboardSyncEnabled
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: "本地零延迟光标",
                    subtitle: "优先在本地绘制鼠标指针，提升操作跟手度",
                    isOn: $state.localCursorEnabled
                )
            }

            // 3. 本机被控服务
            SettingsGroup(
                title: "本机被控服务",
                footer: state.isHosting ? "停止服务后可修改监听端口与连接 PIN。" : nil
            ) {
                hostStatusRow

                SettingsDivider()

                SettingsRow(
                    title: "监听端口",
                    subtitle: "本机 TCP 被控端口，默认为 7788"
                ) {
                    TextField("7788", value: $state.hostPort, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 96)
                        .disabled(state.isHosting)
                }

                SettingsDivider()

                SettingsRow(
                    title: "连接 PIN",
                    subtitle: "留空则允许免密连接"
                ) {
                    SecureField("可选", text: $state.hostPin)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 156)
                        .disabled(state.isHosting)
                }

                SettingsDivider()

                SettingsToggleRow(
                    title: "被控期间静音本机",
                    subtitle: "有设备连入时自动静音本机扬声器",
                    isOn: $state.muteHostSpeaker
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: "被控期间防休眠",
                    subtitle: "被控时阻止系统与显示器进入休眠",
                    isOn: $state.preventSleepWhileHosting
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: "断开后自动锁屏",
                    subtitle: "远端结束连接后立即锁定本机屏幕",
                    isOn: $state.autoLockOnDisconnect
                )
            }

            // 4. 通用与启动
            SettingsGroup(title: "通用与启动") {
                SettingsToggleRow(
                    title: "启动时自动开启被控",
                    subtitle: "打开 TailDesk 后自动监听远端连接",
                    isOn: $state.autoStartHost
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: "开机自启动",
                    subtitle: "登录 macOS 后在菜单栏后台运行",
                    isOn: Binding(
                        get: { state.launchAtLogin },
                        set: { state.setLaunchAtLogin($0) }
                    )
                )
            }

            // 5. 高级诊断与日志
            diagnosticsGroup
        }
    }

    private var hostStatusRow: some View {
        HStack(spacing: 12) {
            StatusDot(
                active: state.isHosting,
                color: state.sessionState == "connected" ? .green : .cyan
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(hostStatusTitle)
                    .font(.body)
                if state.isHosting, let ip = state.localInfo.ips.first {
                    HStack(spacing: 6) {
                        Text("\(ip):\(String(state.hostPort))")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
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
                } else {
                    Text(state.isHosting ? "正在等待远端连接" : "当前不接受远端连接")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 16)

            if state.isHosting {
                Button("停止服务") {
                    state.toggleHosting()
                }
                .buttonStyle(.glass)
            } else {
                Button("启动服务") {
                    state.toggleHosting()
                }
                .buttonStyle(.glassProminent)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var hostStatusTitle: String {
        if !state.isHosting { return "服务已停止" }
        return state.sessionState == "connected" ? "正在被控中" : "服务运行中"
    }

    private var diagnosticsGroup: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    showAdvanced.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.path.ecg")
                        .foregroundStyle(.secondary)
                    Text("高级诊断与日志")
                        .font(.body)
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showAdvanced ? 90 : 0))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showAdvanced {
                SettingsDivider(leadingInset: 0)

                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        DiagnosticMetricTile(label: "RTT", value: String(format: "%.0f ms", state.stats.rttMs))
                        DiagnosticMetricTile(label: "带宽估计", value: String(format: "%.1f Mbps", state.stats.bweMbps))
                        DiagnosticMetricTile(label: "丢包率", value: String(format: "%.1f%%", state.stats.lossPct))
                        DiagnosticMetricTile(label: "编 / 解码", value: String(format: "%.1f / %.1f ms", state.encodeMs, state.decodeMs))
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("运行日志")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("清空日志") {
                                state.logs.removeAll()
                            }
                            .buttonStyle(.plain)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .disabled(state.logs.isEmpty)
                        }

                        Group {
                            if state.logs.isEmpty {
                                Text("暂无日志记录")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 14)
                            } else {
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 4) {
                                        ForEach(Array(state.logs.prefix(30).enumerated()), id: \.offset) { _, line in
                                            Text(line)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .textSelection(.enabled)
                                        }
                                    }
                                    .padding(10)
                                }
                                .frame(maxHeight: 160)
                            }
                        }
                        .background(
                            Color.primary.opacity(0.04),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                    }
                }
                .padding(16)
                .transition(.opacity)
            }
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct SettingsGroup<Content: View>: View {
    let title: String
    var footer: String? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)

            VStack(spacing: 0) {
                content()
            }
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
            }
        }
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 16)
            control()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

private struct SettingsToggleRow: View {
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        SettingsRow(title: title, subtitle: subtitle) {
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }
}

private struct SettingsDivider: View {
    var leadingInset: CGFloat = 16

    var body: some View {
        Divider()
            .padding(.leading, leadingInset)
    }
}

private struct DiagnosticMetricTile: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.monospacedDigit().weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            Color.primary.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }
}
