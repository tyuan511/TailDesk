import AppKit
import SwiftUI

struct SettingsView: View {
    @Bindable var state: AppState
    @State private var showAdvanced = false
    @State private var showAddMacroSheet = false

    private var targetFpsSubtitle: String {
        if let disp = state.hostDisplays.first(where: { $0.id == state.hostActiveDisplayID }),
           Double(state.qualityConfig.targetFps) > disp.refreshRate + 1 {
            return L10n.t(
                "Current display refresh limit is \(Int(disp.refreshRate))Hz; ProMotion displays support up to 120 FPS",
                "当前显示器物理上限 \(Int(disp.refreshRate))Hz；ProMotion / 高刷屏最高支持 120 FPS"
            )
        }
        return L10n.t("Capture and HEVC encoding frame rate cap (up to 120 FPS)", "设定画面采集与编码帧率上限（最高支持 120 FPS）")
    }

    var body: some View {
        let _ = AppLanguageObserver.shared.language
        VStack(alignment: .leading, spacing: 20) {
            if state.supportsUpdates {
                UpdateSettings(state: state, updater: state.updater)
            }

            // 1. Video & Network
            SettingsGroup(title: L10n.t("Video & Network", "画面与网络")) {
                SettingsRow(
                    title: L10n.t("Scene Preset", "场景画质预设"),
                    subtitle: state.qualityConfig.preset.subtitle
                ) {
                    Picker(L10n.t("Scene Preset", "场景画质预设"), selection: Binding(
                        get: { state.qualityConfig.preset },
                        set: { state.applyQualityPreset($0) }
                    )) {
                        ForEach(QualityPreset.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 156, alignment: .trailing)
                }

                SettingsDivider()

                SettingsRow(
                    title: L10n.t("Target Bitrate", "目标码率"),
                    subtitle: state.currentBitrateChoice == 0
                        ? L10n.t("Dynamically adapts to network bandwidth (up to 60 Mbps)", "根据网络带宽自动动态调节（最高 60 Mbps）")
                        : L10n.t("Fixed cap at \(state.currentBitrateChoice) Mbps", "固定上限 \(state.currentBitrateChoice) Mbps")
                ) {
                    Picker(L10n.t("Target Bitrate", "目标码率"), selection: Binding(
                        get: { state.currentBitrateChoice },
                        set: { state.setBitrateChoice($0) }
                    )) {
                        Text(L10n.t("Auto Adaptive", "自动自适应")).tag(0)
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
                    title: L10n.t("Resolution", "分辨率"),
                    subtitle: L10n.t("Scale host capture and HEVC encoding resolution", "按比例调整被控端采集与编码分辨率")
                ) {
                    Picker(L10n.t("Resolution", "分辨率"), selection: Binding(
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
                    title: L10n.t("Target Frame Rate", "目标帧率"),
                    subtitle: targetFpsSubtitle
                ) {
                    Picker(L10n.t("Target Frame Rate", "目标帧率"), selection: Binding(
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
                    title: L10n.t("10-bit Color", "10-bit 色彩"),
                    subtitle: L10n.t("Enable HEVC Main10 (P010) to reduce color banding", "启用 HEVC Main10（P010）减少色带断层"),
                    isOn: Binding(
                        get: { state.qualityConfig.prefer10bit },
                        set: { _ in state.toggle10BitColor() }
                    )
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("YUV 4:4:4 Chroma", "YUV 4:4:4 全色度"),
                    subtitle: L10n.t("Crisp colored text & UI edges for coding and design (~2ms extra latency, higher bandwidth; best on LAN)", "保留完整色度采样，让代码与红蓝小字边缘更锐利（约增加 2ms 延迟与较高码率，建议局域网开启）"),
                    isOn: Binding(
                        get: { state.qualityConfig.prefer444 },
                        set: { _ in state.toggle444Color() }
                    )
                )

                SettingsDivider()

                SettingsRow(
                    title: L10n.t("Text Sharpness (CAS)", "画面锐化增强 (CAS)"),
                    subtitle: L10n.t("Contrast-adaptive luma sharpening for crisp code & UI text", "自适应对比度亮度锐化，让代码与小字体更锐利")
                ) {
                    Picker(L10n.t("Text Sharpness (CAS)", "画面锐化增强 (CAS)"), selection: $state.sharpnessLevel) {
                        ForEach(SharpnessLevel.allCases) { s in
                            Text(s.title).tag(s)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 175, alignment: .trailing)
                }

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Wi-Fi Burst Pacing", "Wi-Fi 突发平滑"),
                    subtitle: L10n.t("Space out packet bursts and frames that arrive together. Turn off for lowest latency.", "平滑发包和连续到达的视频帧。追求最低延迟时可关闭。"),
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

            // 2. Interaction & Audio
            SettingsGroup(title: L10n.t("Interaction & Audio", "交互与音频")) {
                SettingsToggleRow(
                    title: L10n.t("Remote Stereo Audio", "远端立体声音频"),
                    subtitle: L10n.t("Play system sound from the controlled Mac", "主控时播放被控设备的系统声音"),
                    isOn: $state.audioEnabled
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Bidirectional Clipboard", "双向剪贴板"),
                    subtitle: L10n.t("Sync text and PNG images between both Macs", "在两台 Mac 间自动同步文本与图片"),
                    isOn: $state.clipboardSyncEnabled
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Local Zero-Latency Cursor", "本地零延迟光标"),
                    subtitle: L10n.t("Render native pointer locally for crisp responsiveness", "优先在本地绘制鼠标指针，提升操作跟手度"),
                    isOn: $state.localCursorEnabled
                )

                SettingsDivider()

                SettingsRow(
                    title: L10n.t("Modifier Key Remap", "修饰键映射"),
                    subtitle: L10n.t("Swap Command / Control / Option keys when controlling remote Macs", "跨键盘或跨习惯操作时互换 ⌘ / ⌃ / ⌥ 修饰键")
                ) {
                    Picker(L10n.t("Modifier Key Remap", "修饰键映射"), selection: $state.modifierRemap) {
                        ForEach(ModifierRemapMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 210, alignment: .trailing)
                }

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Merge Viewer Windows into Tabs", "多会话合并为标签页窗口"),
                    subtitle: L10n.t("Open multiple remote Macs as native macOS window tabs instead of separate windows", "同时连接多台 Mac 时合并为原生标签页，减少桌面窗口杂乱"),
                    isOn: $state.preferTabbedWindows
                )

                SettingsDivider()

                SettingsRow(
                    title: L10n.t("Custom Shortcut Macros (\(state.customMacros.count))", "自定义快捷宏 (\(state.customMacros.count))"),
                    subtitle: L10n.t("One-click shortcuts shown in the viewer menu", "在远程控制菜单中一键发送的自定义组合键")
                ) {
                    Button(L10n.t("Add Macro", "添加快捷宏")) {
                        showAddMacroSheet = true
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }

                if !state.customMacros.isEmpty {
                    ForEach(state.customMacros) { macro in
                        SettingsDivider()
                        HStack(spacing: 10) {
                            Text(macro.displayCombo)
                                .font(.caption.monospaced().weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            Text(macro.title)
                                .font(.callout)
                            Spacer()
                            Button(L10n.t("Remove", "删除")) {
                                state.removeCustomMacro(macro)
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                }
            }

            // 3. System Permissions
            SettingsGroup(
                title: L10n.t("System Permissions", "系统权限"),
                footer: L10n.t(
                    "After updating TailDesk, macOS may keep a stale Screen Recording entry. Remove TailDesk with \"−\" and re-add it (or run tccutil reset ScreenCapture dev.fastvibe.taildesk), then relaunch TailDesk.",
                    "更新版本后若提示录屏 TCC 权限被拒，请在「录屏与系统录音」中选中 TailDesk 点「−」删除后重新添加（或运行重置命令），再重启 TailDesk。"
                )
            ) {
                SettingsRow(
                    title: L10n.t("Screen & System Audio Recording", "录屏与系统录音"),
                    subtitle: state.needsScreenPermissionAttention
                        ? L10n.t("Required to stream this Mac's screen (relaunch after granting)", "用于共享本机画面与音频（授权后需重启应用）")
                        : L10n.t("Granted · Screen streaming ready", "已授权 · 可正常共享本机画面")
                ) {
                    HStack(spacing: 8) {
                        StatusDot(active: !state.needsScreenPermissionAttention, color: .green)
                        if state.needsScreenPermissionAttention {
                            Button(L10n.t("Copy Reset Cmd", "复制重置命令")) {
                                state.copyScreenPermissionResetCommand()
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .help(AppState.screenPermissionResetCommand)
                        }
                        if state.needsScreenPermissionAttention {
                            Button(L10n.t("Open Settings", "打开设置")) {
                                state.openScreenRecordingSettings()
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.small)
                        } else {
                            Button(L10n.t("Open Settings", "打开设置")) {
                                state.openScreenRecordingSettings()
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                        }
                    }
                }

                SettingsDivider()

                SettingsRow(
                    title: L10n.t("Accessibility", "辅助功能"),
                    subtitle: state.needsAccessibilityAttention
                        ? L10n.t("Required to inject remote mouse and keyboard input", "用于响应远端鼠标点击与键盘输入")
                        : L10n.t("Granted · Remote input control ready", "已授权 · 可正常响应远程键鼠控制")
                ) {
                    HStack(spacing: 8) {
                        StatusDot(active: !state.needsAccessibilityAttention, color: .green)
                        if state.needsAccessibilityAttention {
                            Button(L10n.t("Open Settings", "打开设置")) {
                                state.requestAccessibilityPermission()
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.small)
                        } else {
                            Button(L10n.t("Open Settings", "打开设置")) {
                                state.requestAccessibilityPermission()
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                        }
                    }
                }

                if state.needsScreenPermissionAttention || state.needsAccessibilityAttention {
                    SettingsDivider()
                    SettingsRow(
                        title: L10n.t("Apply New Permissions", "使新权限生效"),
                        subtitle: L10n.t("macOS requires relaunching TailDesk after granting Screen Recording", "授予录屏权限后，需要重启 TailDesk 才能生效")
                    ) {
                        Button(L10n.t("Relaunch TailDesk", "重启 TailDesk")) {
                            state.relaunchApp()
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }
                }
            }

            // 4. Host Service & Pairing Security
            SettingsGroup(
                title: L10n.t("Host Service & Pairing", "被控服务与设备配对"),
                footer: L10n.t(
                    "LAN connections require pairing (in-person 6-digit code or one-time pairing code). Verified Tailscale devices under your account pair automatically.",
                    "局域网陌生设备连接需要强制配对（当面核对 6 位校验码或输入一次性配对码）；同账号下的 Tailscale 设备支持无感自动配对。"
                )
            ) {
                hostStatusRow

                SettingsDivider()

                SettingsRow(
                    title: L10n.t("Device Fingerprint", "本机设备指纹"),
                    subtitle: L10n.t("Ed25519 hardware-backed cryptographic identity", "基于 Ed25519 密钥派生的不可伪造设备身份")
                ) {
                    Text(state.deviceID)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                SettingsDivider()

                SettingsRow(
                    title: L10n.t("One-Time Pairing Code", "一次性远程配对码"),
                    subtitle: state.activePairingCode != nil
                        ? L10n.t("Valid for 10 minutes, single use (5 wrong tries voids it)", "10 分钟内有效、单次使用（连续输错 5 次自动作废）")
                        : L10n.t("Generate a temporary 8-character code for unattended pairing", "生成 8 位临时配对码，用于无人值守时远程配对")
                ) {
                    HStack(spacing: 8) {
                        if let code = state.activePairingCode {
                            Text(code.formatted)
                                .font(.title3.monospaced().weight(.bold))
                                .textSelection(.enabled)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(.blue.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                            Button(L10n.t("Clear", "清除")) {
                                state.clearHostPairingCode()
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                        }
                        Button(L10n.t("Generate", "生成配对码")) {
                            state.generateHostPairingCode()
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.small)
                    }
                }

                SettingsDivider()

                SettingsRow(
                    title: L10n.t("Trusted Devices (\(state.trustedPeers.count))", "已配对受信任设备 (\(state.trustedPeers.count))"),
                    subtitle: state.trustedPeers.isEmpty
                        ? L10n.t("No paired devices yet", "暂无已配对设备")
                        : L10n.t("Pinned Ed25519 keys connect directly without prompting", "已固定 Ed25519 公钥，下次连接免确认直连")
                ) {
                    EmptyView()
                }

                if !state.trustedPeers.isEmpty {
                    ForEach(state.trustedPeers) { peer in
                        SettingsDivider()
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(peer.name)
                                    .font(.callout.weight(.medium))
                                Text(peer.deviceID)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(L10n.t("Revoke", "移除")) {
                                state.revokeTrustedPeer(peer)
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                }

                SettingsDivider()

                SettingsRow(
                    title: L10n.t("Listening Port (TCP)", "监听端口 (TCP)"),
                    subtitle: L10n.t("Local TCP port for signaling & pairing (default 7788)", "本机 TCP 信令与配对端口，默认为 7788")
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
                    title: L10n.t("Media Port (UDP)", "传输端口 (UDP)"),
                    subtitle: L10n.t("Fixed host UDP port for video, audio & control (default 7789, 0 = random)", "被控端固定 UDP 媒体与控制端口，默认为 7789（填 0 使用随机端口）")
                ) {
                    TextField("7789", value: $state.hostUDPPort, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 96)
                        .disabled(state.isHosting)
                }

                SettingsDivider()

                SettingsRow(
                    title: L10n.t("Host Access Policy", "被控访问策略"),
                    subtitle: L10n.t("Choose whether incoming sessions get full control, read-only view, or ask every time", "控制连入设备默认获得完全操控、仅限观看，或每次连接均弹窗确认")
                ) {
                    Picker(L10n.t("Host Access Policy", "被控访问策略"), selection: $state.hostAccessPolicy) {
                        ForEach(HostAccessPolicy.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 190, alignment: .trailing)
                }

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Floating Host Control Bar", "被控时显示悬浮控制条"),
                    subtitle: L10n.t("Show a discreet local overlay to switch View-Only or disconnect (hidden from remote stream)", "有设备连入时在屏幕底部显示可拖拽控制条，随时切只读或断开（对远端不可见）"),
                    isOn: $state.showHostControlBar
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Confirm Session Takeover", "多客户端抢占需确认"),
                    subtitle: L10n.t("Warn a second device instead of silently disconnecting the active controller", "已有设备控制本机时，另一台设备连入需确认接管，避免静默踢人"),
                    isOn: $state.confirmSessionTakeover
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Headless Virtual Display", "无头 Mac 自动虚拟屏"),
                    subtitle: L10n.t("Create a HiDPI CGVirtualDisplay automatically when no physical monitor is connected", "Mac mini 无显示器或合盖时自动创建 HiDPI 虚拟屏以保证正常采集"),
                    isOn: $state.headlessVirtualDisplay
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Mute Host Speakers", "被控期间静音本机"),
                    subtitle: L10n.t("Automatically mute local speakers during remote sessions", "有设备连入时自动静音本机扬声器"),
                    isOn: $state.muteHostSpeaker
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Prevent Sleep While Hosting", "被控期间防休眠"),
                    subtitle: L10n.t("Prevent system and display sleep while hosting", "被控时阻止系统与显示器进入休眠"),
                    isOn: $state.preventSleepWhileHosting
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Lock Screen on Disconnect", "断开后自动锁屏"),
                    subtitle: L10n.t("Immediately lock this Mac when the remote session ends (pair with Remote Screen Unlock & System Service for unattended Macs)", "远端断开后立即锁屏（无人值守设备建议配合下方「允许远程解锁」与「系统级后台服务」一起开启）"),
                    isOn: $state.autoLockOnDisconnect
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Allow Remote Screen Unlock", "允许受信任设备远程解锁锁屏"),
                    subtitle: L10n.t("Let paired, non-view-only clients send their Keychain-saved Mac password over the encrypted channel to unlock this Mac", "允许已配对且具完全控制权的主控端通过加密通道自动输入系统密码解锁本机（本机不保存密码）"),
                    isOn: $state.allowRemoteUnlock
                )

                SettingsDivider()

                SettingsRow(
                    title: L10n.t("System Background Service (Lock & Login Window)", "系统级后台服务（锁屏与登录界面可用）"),
                    subtitle: L10n.t(
                        "Installs system LaunchAgents so TailDesk stays reachable at the macOS Login Window and after login. Note: FileVault pre-boot encryption still requires local unlock or `fdesetup authrestart`.",
                        "安装系统级 LaunchAgent，使本机在重启后的登录界面与登录后均可被连接和解锁。注：开启 FileVault 磁盘加密时，重启后的磁盘解锁页仍需本地输入。"
                    )
                ) {
                    VStack(alignment: .trailing, spacing: 6) {
                        HStack(spacing: 8) {
                            let badgeTitle: String = {
                                if !state.systemServiceStatus.isInstalled {
                                    return L10n.t("Not Installed", "未安装")
                                }
                                return state.systemServiceStatus.needsSync
                                    ? L10n.t("Sync Needed", "需同步配置")
                                    : L10n.t("Installed", "已安装")
                            }()
                            let badgeColor: Color = {
                                if !state.systemServiceStatus.isInstalled { return .secondary }
                                return state.systemServiceStatus.needsSync ? .orange : .green
                            }()
                            Text(badgeTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(badgeColor)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(badgeColor.opacity(0.14), in: Capsule())

                            if state.systemServiceBusy {
                                ProgressView()
                                    .controlSize(.small)
                            } else if state.systemServiceStatus.isInstalled {
                                if state.systemServiceStatus.needsSync {
                                    Button(L10n.t("Sync Config", "同步配置")) {
                                        state.installOrSyncSystemService()
                                    }
                                    .buttonStyle(.glassProminent)
                                    .controlSize(.small)
                                } else {
                                    Button(L10n.t("Sync Config", "同步配置")) {
                                        state.installOrSyncSystemService()
                                    }
                                    .buttonStyle(.glass)
                                    .controlSize(.small)
                                }
                                Button(L10n.t("Uninstall", "卸载")) {
                                    state.uninstallSystemService()
                                }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                            } else {
                                Button(L10n.t("Install Service", "安装系统服务")) {
                                    state.installOrSyncSystemService()
                                }
                                .buttonStyle(.glassProminent)
                                .controlSize(.small)
                            }
                        }
                        if !state.systemServiceStatus.appInApplications {
                            Text(L10n.t("Move TailDesk.app to /Applications first", "请先将 TailDesk.app 放入「应用程序」"))
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        } else if state.systemServiceStatus.isInstalled && state.systemServiceStatus.needsSync {
                            Text(L10n.t("Host settings or trusted peers changed — click Sync Config so Login Window uses the latest config.", "端口、解锁开关或信任列表已变更，请点击「同步配置」以同步到登录界面服务。"))
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(2)
                                .multilineTextAlignment(.trailing)
                        } else if let notice = state.systemServiceNotice {
                            Text(notice)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                }
                .onAppear {
                    state.refreshSystemServiceStatus()
                }
            }

            // 4. General & Startup
            SettingsGroup(title: L10n.t("General & Startup", "通用与启动")) {
                SettingsRow(
                    title: L10n.t("Language", "界面语言"),
                    subtitle: L10n.t("Switch immediately without restarting", "切换后立即生效，无需重启")
                ) {
                    Picker(L10n.t("Language", "界面语言"), selection: $state.language) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 156, alignment: .trailing)
                }

                SettingsDivider()

                SettingsRow(
                    title: L10n.t("Download Folder", "默认文件接收目录"),
                    subtitle: state.downloadDir
                ) {
                    Button(L10n.t("Change…", "更改目录…")) {
                        state.pickDownloadDirectory()
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Auto-Start Host on Launch", "启动时自动开启被控"),
                    subtitle: L10n.t("Listen for incoming connections when TailDesk opens", "打开 TailDesk 后自动监听远端连接"),
                    isOn: $state.autoStartHost
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Launch at Login", "开机自启动"),
                    subtitle: L10n.t("Start in the menu bar when you log in to macOS", "登录 macOS 后在菜单栏后台运行"),
                    isOn: Binding(
                        get: { state.launchAtLogin },
                        set: { state.setLaunchAtLogin($0) }
                    )
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: L10n.t("Show in Dock", "在 Dock 中显示图标"),
                    subtitle: L10n.t("Turn off to hide the Dock icon and keep TailDesk in the menu bar", "关闭后隐藏 Dock 栏图标，仅在菜单栏运行"),
                    isOn: $state.showDockIcon
                )
            }

            // 5. Diagnostics & Logs
            diagnosticsGroup
        }
        .sheet(isPresented: $showAddMacroSheet) {
            AddCustomMacroSheet { title, keyCode, modsRaw, combo in
                state.addCustomMacro(title: title, keyCode: keyCode, modifiersRaw: modsRaw, displayCombo: combo)
            }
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
                            state.showToast(L10n.t("Copied local address", "已复制本机地址"))
                        } label: {
                            HugeIconView(.copy, size: 13)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help(L10n.t("Copy local address", "复制本机地址"))
                    }
                } else {
                    Text(state.isHosting ? L10n.t("Waiting for incoming connections", "正在等待远端连接") : L10n.t("Not accepting incoming connections", "当前不接受远端连接"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 16)

            if state.isHosting {
                Button(L10n.t("Stop", "停止服务")) {
                    state.toggleHosting()
                }
                .buttonStyle(.glass)
            } else {
                Button(L10n.t("Start", "启动服务")) {
                    state.toggleHosting()
                }
                .buttonStyle(.glassProminent)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var hostStatusTitle: String {
        if !state.isHosting { return L10n.t("Service Stopped", "服务已停止") }
        return state.sessionState == "connected" ? L10n.t("Being Controlled", "正在被控中") : L10n.t("Running", "服务运行中")
    }

    private var diagnosticsGroup: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    showAdvanced.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    HugeIconView(.activity, size: 16)
                        .foregroundStyle(.secondary)
                    Text(L10n.t("Diagnostics & Logs", "高级诊断与日志"))
                        .font(.body)
                        .foregroundStyle(.primary)
                    Spacer()
                    HugeIconView(.chevronRight, size: 13)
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
                        DiagnosticMetricTile(label: "RTT", value: String(format: "%.0f ms", state.diagnosticStats.rttMs))
                        DiagnosticMetricTile(label: L10n.t("BWE", "带宽估计"), value: String(format: "%.1f Mbps", state.diagnosticStats.bweMbps))
                        DiagnosticMetricTile(label: L10n.t("Loss", "丢包率"), value: String(format: "%.1f%%", state.diagnosticStats.lossPct))
                        DiagnosticMetricTile(label: L10n.t("Enc / Dec", "编 / 解码"), value: String(format: "%.1f / %.1f ms", state.encodeMs, state.diagnosticDecodeMs))
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(L10n.t("Connection Audit Log (\(state.auditRecords.count))", "连接历史与审计日志 (\(state.auditRecords.count))"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(L10n.t("Clear", "清空")) {
                                state.clearAuditRecords()
                            }
                            .buttonStyle(.plain)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .disabled(state.auditRecords.isEmpty)
                        }

                        if state.auditRecords.isEmpty {
                            Text(L10n.t("No completed sessions recorded yet", "暂无连接审计记录"))
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 8)
                        } else {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(state.auditRecords.prefix(15)) { rec in
                                        HStack {
                                            Text(rec.direction == "incoming" ? "↓" : "↑")
                                                .foregroundStyle(rec.direction == "incoming" ? .green : .cyan)
                                            Text(rec.peerName)
                                                .font(.caption2.weight(.medium))
                                            Spacer()
                                            Text("\(rec.durationSeconds)s")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .padding(10)
                            }
                            .frame(maxHeight: 110)
                            .background(
                                Color.primary.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(L10n.t("Runtime Logs", "运行日志"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(L10n.t("Clear", "清空日志")) {
                                state.logs.removeAll()
                            }
                            .buttonStyle(.plain)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .disabled(state.logs.isEmpty)
                        }

                        Group {
                            if state.logs.isEmpty {
                                Text(L10n.t("No logs yet", "暂无日志记录"))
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

private struct UpdateSettings: View {
    let state: AppState
    @Bindable var updater: SoftwareUpdater
    @State private var showNotes = false
    @State private var confirmRestart = false

    private var status: String {
        switch updater.phase {
        case .idle: return L10n.t("Check for a newer version of TailDesk.", "检查是否有可用的新版本。")
        case .checking: return L10n.t("Checking for updates…", "正在检查更新…")
        case .current: return L10n.t("TailDesk is up to date.", "当前已是最新版本。")
        case .available: return L10n.t("A newer version is available.", "发现新版本。")
        case .downloading: return L10n.t("Downloading…", "正在下载…")
        case .verifying: return L10n.t("Verifying signature and notarization…", "正在验证签名与公证…")
        case .ready: return updater.installOnQuit
            ? L10n.t("Ready to install when you quit.", "已就绪，正常退出时安装。")
            : L10n.t("Verified. Restart to install.", "验证通过，重启即可安装。")
        case .installing: return L10n.t("Installing…", "正在安装…")
        case .failed: return updater.error ?? L10n.t("Update failed.", "更新失败。")
        }
    }

    var body: some View {
        SettingsGroup(title: L10n.t("Software Updates", "软件更新"),
                      footer: updater.lastCheck.map { L10n.t("Last checked: \($0.formatted())", "上次检查：\($0.formatted())") }) {
            SettingsRow(title: L10n.t("Installed: v\(HostEnvironment.appVersion)", "当前版本：v\(HostEnvironment.appVersion)"), subtitle: status) {
                if updater.busy {
                    if updater.phase != .downloading { ProgressView().controlSize(.small) }
                    if updater.phase != .installing {
                        Button(L10n.t("Cancel", "取消")) { updater.cancel() }.buttonStyle(.glass)
                    }
                } else if !updater.canInstall {
                    Button(L10n.t("Check Now", "检查更新")) { updater.check() }.buttonStyle(.glass)
                }
            }
            if let item = updater.release {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("TailDesk v\(item.version.text)").font(.headline)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if updater.canInstall {
                            Button(L10n.t("Install & Restart…", "安装并重启…")) { confirmRestart = true }
                                .buttonStyle(.glassProminent)
                                .disabled(!state.canInstallUpdateInteractively)
                        } else if !updater.busy {
                            Button(L10n.t("Download Update", "下载更新")) { updater.download() }
                                .buttonStyle(.glassProminent)
                        }
                    }
                    if updater.canInstall && !state.canInstallUpdateInteractively {
                        Text(L10n.t(
                            "Finish active file transfers, resolve pending approvals, and close any other TailDesk instances first.",
                            "请先完成正在进行的文件传输与配对确认，并关闭其他 TailDesk 实例。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if updater.phase == .downloading {
                        HStack {
                            ProgressView(value: updater.progress)
                            Text(updater.progress.formatted(.percent.precision(.fractionLength(0))))
                                .monospacedDigit().font(.caption)
                        }
                    }
                    DisclosureGroup(L10n.t("Release Notes", "更新说明"), isExpanded: $showNotes) {
                        ScrollView {
                            Text(verbatim: item.notes).font(.callout).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 160)
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 12)
            }
            SettingsDivider()
            SettingsToggleRow(title: L10n.t("Include Pre-releases", "接收测试版更新"),
                              subtitle: L10n.t("Include Alpha, Beta and RC releases. Never downgrade.", "包括 Alpha、Beta 和 RC 版本，不会降级。"),
                              isOn: $updater.includePreviews)
            SettingsDivider()
            SettingsToggleRow(title: L10n.t("Automatically Check for Updates", "自动检查更新"),
                              subtitle: L10n.t("Check at launch and every 12 hours when due.", "启动时按需检查，之后每 12 小时检查一次。"),
                              isOn: $updater.automaticChecks)
            SettingsDivider()
            SettingsToggleRow(title: L10n.t("Automatically Install Updates", "自动安装更新"),
                              subtitle: L10n.t("Download in the background and install on quit if no sessions or transfers are active.", "后台下载，正常退出时若无活跃会话或传输则自动安装。"),
                              isOn: $updater.installOnQuit)
                .disabled(!updater.automaticChecks)
        }
        .alert(L10n.t("Restart TailDesk to install?", "安装更新并重启 TailDesk？"), isPresented: $confirmRestart) {
            Button(L10n.t("Cancel", "取消"), role: .cancel) {}
            Button(L10n.t("Install & Restart", "安装并重启")) {
                state.installUpdateAndRestart()
            }
        } message: {
            Text(state.hasActiveSessionsForUpdate
                ? L10n.t(
                    "Active remote sessions will briefly pause during restart and reconnect automatically once the update finishes.",
                    "重启更新期间会短暂中断当前远程连接，新版启动后将自动重连恢复画面。"
                )
                : L10n.t(
                    "The host service will briefly stop during restart.",
                    "重启期间被控服务会短暂停止。"
                ))
        }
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

private struct AddCustomMacroSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title: String = ""
    @State private var selectedKeyIndex: Int = 0
    @State private var useCommand: Bool = true
    @State private var useShift: Bool = false
    @State private var useOption: Bool = false
    @State private var useControl: Bool = false

    var onAdd: (String, UInt16, UInt, String) -> Void

    private static let keyOptions: [(label: String, code: UInt16)] = [
        ("A", 0), ("B", 11), ("C", 8), ("D", 2), ("E", 14), ("F", 3), ("G", 5),
        ("H", 4), ("I", 34), ("J", 38), ("K", 40), ("L", 37), ("M", 46), ("N", 45),
        ("O", 31), ("P", 35), ("Q", 12), ("R", 15), ("S", 1), ("T", 17), ("U", 32),
        ("V", 9), ("W", 13), ("X", 7), ("Y", 16), ("Z", 6),
        ("0", 29), ("1", 18), ("2", 19), ("3", 20), ("4", 21),
        ("5", 23), ("6", 22), ("7", 26), ("8", 28), ("9", 25),
        ("Space", 49), ("Tab", 48), ("Return", 36), ("Esc", 53), ("Delete", 51),
        ("↑", 126), ("↓", 125), ("←", 123), ("→", 124),
        ("F1", 122), ("F2", 120), ("F3", 99), ("F4", 118), ("F5", 96), ("F6", 97),
        ("F7", 98), ("F8", 100), ("F9", 101), ("F10", 109), ("F11", 103), ("F12", 111),
    ]

    private var computedFlags: NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        if useControl { f.insert(.control) }
        if useOption { f.insert(.option) }
        if useShift { f.insert(.shift) }
        if useCommand { f.insert(.command) }
        return f
    }

    private var computedCombo: String {
        var parts: [String] = []
        if useControl { parts.append("⌃") }
        if useOption { parts.append("⌥") }
        if useShift { parts.append("⇧") }
        if useCommand { parts.append("⌘") }
        let keyLabel = Self.keyOptions[selectedKeyIndex].label
        return parts.joined() + (parts.isEmpty ? "" : " ") + keyLabel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.t("Add Custom Shortcut Macro", "添加自定义快捷宏"))
                .font(.title3.weight(.bold))

            Form {
                TextField(L10n.t("Name", "名称"), text: $title, prompt: Text(L10n.t("e.g. Lock & Hide", "例如 截图 / 终端")))
                Picker(L10n.t("Key", "按键"), selection: $selectedKeyIndex) {
                    ForEach(Array(Self.keyOptions.enumerated()), id: \.offset) { idx, item in
                        Text(item.label).tag(idx)
                    }
                }
                HStack(spacing: 12) {
                    Toggle("⌘ Cmd", isOn: $useCommand)
                    Toggle("⇧ Shift", isOn: $useShift)
                    Toggle("⌥ Opt", isOn: $useOption)
                    Toggle("⌃ Ctrl", isOn: $useControl)
                }
                .toggleStyle(.checkbox)

                LabeledContent(L10n.t("Preview", "组合键预览")) {
                    Text(computedCombo)
                        .font(.callout.monospaced().weight(.semibold))
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(L10n.t("Cancel", "取消")) { dismiss() }
                    .buttonStyle(.glass)
                Button(L10n.t("Add", "添加")) {
                    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = Self.keyOptions[selectedKeyIndex]
                    onAdd(trimmed.isEmpty ? computedCombo : trimmed, key.code, computedFlags.rawValue, computedCombo)
                    dismiss()
                }
                .buttonStyle(.glassProminent)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}
