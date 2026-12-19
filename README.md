# TailDesk

原生 macOS **液态玻璃 (Liquid Glass)** 远程桌面客户端/服务端，面向 Apple Silicon（M 系列芯片）与 Tailscale 组网深度优化。

## 架构

```text
TailDesk.app (Swift 6 / SwiftUI Liquid Glass, macOS 26/27)
 ├── Media & Control (零拷贝 GPU 管线)
 │    ├── ScreenCaptureKit        多显示器零拷贝采集（支持 HiDPI 原生像素 / 1x 逻辑像素）+ 动态切换显示器
 │    ├── VideoToolbox HEVC       硬件 H.265 编码/解码（运行时探测 10-bit / 4:4:4，动态码率）
 │    ├── Metal (CAMetalLayer)    CVMetalTextureCache 零拷贝 NV12/P010 渲染（自适应 / 1:1 原生像素）
 │    ├── CGEvent InputInjector   修饰键清洗 + 左/右/中键拖动 + 精确滚动 + 防卡键全释放
 │    ├── CursorMonitor           系统光标形状变化通道 + 本地零延迟原生光标渲染
 │    └── ClipboardSync           双向文本 / PNG 图片剪贴板同步（SHA-256 去重 + 分片防阻塞）
 │
 ├── App & Reliability (无人值守与常驻)
 │    ├── MenuBarExtra            菜单栏常驻（关闭主窗口保持被控运行）
 │    ├── PowerAssertionManager   IOKit 防系统 / 显示器休眠断言
 │    ├── PreferencesStore        偏好持久化 + SMAppService 开机自启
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
- `~/Code/TailDesk/TailDesk.app`（已 ad-hoc 签名）

运行 Rust 内核测试（包含本机回环 WebRTC H.265 + DataChannel + SHA-256 文件传输集成测试）：

```bash
cd ~/Code/TailDesk/taildesk-core
cargo test
```

## 双机联调步骤

1. 将 `TailDesk.app` 拷到另一台 Mac（或同步源码运行 `./scripts/build.sh`）。
2. **被控端**：打开 TailDesk → 切到「被控服务」→ 授权「屏幕录制」与「辅助功能」→ 可选设置 PIN → 点击「启动服务」（默认监听 `:7788`）。
3. **主控端**：打开 TailDesk → 在「远程机器」中会自动通过 Tailscale 发现对方（或手动添加 `<被控端 Tailscale IP>:7788`）→ 点击「连接」。
4. 远程画面顶部的液态玻璃工具栏（首帧后自动收起，鼠标移至顶部唤出，支持固定）支持：
   - 多显示器切换
   - 画质与自适应预设、**HiDPI 原生像素 / 1x**、**自适应 / 1:1 缩放**、**Wi-Fi 突发平滑 (Pacing)** 切换
   - 常用系统快捷键菜单（`⌘Tab`、`⌘Space`、`⌃↑`、`⌘W/H/Q`、`⌘⌥Esc`、`⌃⌘Q` 锁屏）与快捷键透传开关
   - 键鼠控制开关、本地零延迟光标开关、双向剪贴板开关、请求关键帧、全屏、断开
   - 拖拽文件到画面窗口（或点击发送按钮）直传文件
   - 底部实时性能 HUD（FPS / 码率 / TWCC BWE / RTT / 丢包 / 解码耗时 / 编码规格）
5. 无人值守与常驻：
   - 支持编辑机器信息与连接时 **PIN 校验弹窗**（可选记住 PIN）
   - 关闭主窗口后常驻右上角菜单栏，提供「启动后自动开启被控」「被控期间防休眠」「开机自启动」开关
   - 网络短暂中断时自动按指数退避重连（`1s → 2s → 4s → 8s → 15s`）并恢复显示器与画质设置

## 已知边界（MVP v0.1）

- **音频转发**尚未纳入当前版本，后续可通过 `ScreenCaptureKit` 音频采集 + Opus 音轨扩展。
- Apple Silicon 硬件编解码优先走 **HEVC (H.265)**；由于部分机型缺乏 AV1 硬件编解码支持，暂不走软件 AV1。
- **跨公网非 Tailscale 环境**暂未内置 STUN/TURN 中继；当前直连覆盖 Tailscale (`100.64.0.0/10`) 与局域网。
- 文件传输当前仅支持单/多普通文件（暂不含文件夹递归、断点续传）。
- Ad-hoc 签名应用每次重新编译后，macOS 可能需要重新确认「屏幕录制 / 辅助功能」权限。
