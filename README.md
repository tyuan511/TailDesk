# TailDesk

原生 macOS **液态玻璃 (Liquid Glass)** 远程桌面客户端/服务端，面向 Apple Silicon（M 系列芯片）与 Tailscale 组网深度优化。

## 架构

```text
TailDesk.app (Swift 6 / SwiftUI Liquid Glass, macOS 26/27)
 ├── Media & Control (零拷贝 GPU 管线)
 │    ├── ScreenCaptureKit        多显示器零拷贝采集（支持 HiDPI 原生像素 / 1x 逻辑像素）+ 动态切换显示器
 │    ├── VideoToolbox HEVC       硬件 H.265 编解码（严格 4:2:0，8-bit BT.709 / 10-bit BT.601 自动对齐）
 │    ├── Metal (CAMetalLayer)    CVMetalTextureCache 零拷贝 NV12/P010 渲染（自适应 / 1:1 原生像素）
 │    ├── CGEvent InputInjector   修饰键清洗 + 左/右/中键拖动 + 精确滚动 + 防卡键全释放
 │    ├── CursorMonitor           系统光标形状变化通道 + 本地零延迟原生光标渲染
 │    ├── ClipboardSync           双向文本 / PNG 图片剪贴板同步（SHA-256 去重 + 分片防阻塞）
 │    └── AudioEngine             ScreenCaptureKit 48kHz 立体声采集 + AVAudioEngine 播放 + 被控静音
 │
 ├── App & Reliability (无人值守与常驻)
 │    ├── MenuBarExtra            菜单栏常驻（关闭主窗口保持被控运行）
 │    ├── PowerAssertionManager   IOKit 防系统 / 显示器休眠断言
 │    ├── PrivacyShield           防窥黑屏遮罩（`sharingType = .none` + 双击 `Esc` 退出）+ 断开锁屏
 │    ├── PreferencesStore        偏好持久化（默认自动开启被控 + 记住设备 PIN）+ 开机自启
 │    ├── LANDiscovery            Bonjour `_taildesk._tcp.` 局域网自动发现（过滤 Linux / 非 TailDesk 设备）
 │    └── Auto-Reconnect          指数退避自动重连 + 心跳保活 + 恢复显示器/画质
 │
 └── CTailDeskCore (C ABI FFI)
      └── taildesk-core (Rust, staticlib)
           ├── str0m 0.26.0       纯 Rust WebRTC (apple-crypto DTLS-SRTP, ICE, SCTP)
           ├── RFC 7798 H.265 RTP MTU 1140–1200 分片保护（适配 Tailscale MTU 1280）
           ├── TxPacer            无线程 Token-Bucket UDP 突发平滑（缓解 Wi-Fi 100ms 顿挫）
           ├── AdaptiveBitrate    TWCC BWE + 丢包/RTT 滞回控制（抗 Wi-Fi 100ms 突吐）
           ├── Direct Signaling   内置 HTTP/JSON 信令服务（默认 TCP :7788 + 可选 PIN）
           ├── File Transfer      SCTP 可靠 DataChannel 48KB 分片直传 + SHA-256 校验
           └── Machine Store      Tailscale 自动发现 (`tailscale status --json`) + 本地持久化
```

## 构建与打包

```bash
cd ~/Code/TailDesk
./scripts/build.sh
```

输出：
- `~/Code/TailDesk/TailDesk.app`（自动使用钥匙串中的 `Developer ID Application` / `Apple Development` 签名，无证书时回退 ad-hoc）

运行 Rust 内核测试（包含本机回环 WebRTC H.265 + DataChannel + SHA-256 文件传输集成测试）：

```bash
cd ~/Code/TailDesk/taildesk-core
cargo test
```

## 双机联调步骤

1. 将 `TailDesk.app` 拷到另一台 Mac（或同步源码运行 `./scripts/build.sh`）。
2. **被控端**：打开 TailDesk 后默认自动启动被控服务（监听 `:7788`）；首次使用在「设置」中授权「屏幕录制」与「辅助功能」，可选设置连接 PIN。本机正在被远程控制时，「设备」页会显示状态卡片并支持一键开启防窥黑屏或断开连接。
3. **主控端**：打开 TailDesk → 在「设备」中自动发现局域网（Bonjour）与 Tailscale 内已启动服务的 macOS 设备（也可手动添加 `<IP>:7788`）→ 点击「连接」。连接后会在**独立窗口**打开远程画面，保留主窗口并支持**同时连接多台被控端**；首次打开按远端画面比例初始化，后续自动记住每台设备的窗口大小。
4. 远程窗口顶部原生标题栏（不遮挡远端菜单栏，支持拖动与双击放大/复原，实时显示 `帧率 / 分辨率 / 码率 / 延迟`）提供：
   - 多显示器切换（快捷键 **`⌃⌥1~9`** 秒切显示器）
   - **目标码率**（自动自适应 / 10 / 20 / 35 / 50 / 80 Mbps）、**分辨率**（HiDPI 100% / 75%、1x 100% / 75%）、**目标帧率**（30 / 60 / 90 / 120 FPS）、**10-bit 色彩**、**自适应 / 1:1 缩放**、**Wi-Fi 突发平滑 (Pacing)** 切换
   - 常用系统快捷键菜单（`⌘Tab`、`⌘Space`、`⌃↑`、`⌘W/H/Q`、`⌘⌥Esc`、`⌃⌘Q` 锁屏）与快捷键透传开关
   - 键鼠控制开关、本地零延迟光标开关、双向剪贴板开关、**远端立体声开关**、**远端防窥黑屏开关**（双击 **`Esc`** 退出）、请求关键帧、全屏、断开
   - 拖拽文件/文件夹（自动 `ditto` zip 打包）或 **`⌘C / ⌘V` 文件直传**，支持多任务取消与失败重试
5. 无人值守与隐私安全：
   - 支持编辑机器信息与连接时 **PIN 校验弹窗**（可选记住 PIN）
   - 关闭主窗口后常驻右上角菜单栏，提供「启动后自动开启被控」「被控期间防休眠」「被控期间静音本机扬声器」「断开后自动锁屏」「开机自启动」「防窥黑屏」开关
   - 网络短暂中断时自动按指数退避重连（`1s → 2s → 4s → 8s → 15s`）并恢复显示器与画质设置

## 已知边界（MVP v0.2）

- 立体声音频当前走 WebRTC 不可靠无序 `audio` DataChannel（48kHz 16-bit PCM，约 1.5 Mbps，零外部依赖、超低延迟）；在极窄带宽场景后续可按需接入 Opus 压缩。
- Apple Silicon 硬件编解码优先走 **HEVC (H.265)**；由于部分机型缺乏 AV1 硬件编解码支持，暂不走软件 AV1。
- **跨公网非 Tailscale 环境**暂未内置 STUN/TURN 中继；当前直连覆盖 Tailscale (`100.64.0.0/10`) 与局域网。
- 文件传输当前支持单/多文件与文件夹自动打包（暂不含断点续传）。
- `./scripts/build.sh` 会自动检测本机钥匙串中的 `Developer ID Application` / `Apple Development` 证书签名，重编译后 **不会丢失** 屏幕录制与辅助功能权限（无证书时回退 ad-hoc 签名；也可通过 `TAILDESK_CODESIGN_IDENTITY` 指定）。
