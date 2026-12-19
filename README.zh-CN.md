<div align="center">

<img src="assets/logo.svg" width="96" height="96" alt="TailDesk logo" />

# TailDesk

**基于 Rust WebRTC（HEVC）与零拷贝 Metal 的原生 macOS 液态玻璃远程桌面。**

[English](README.md) · [简体中文](README.zh-CN.md)

[![macOS](https://img.shields.io/badge/macOS-26%2B-000000?logo=apple&logoColor=white)](https://developer.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Rust](https://img.shields.io/badge/Rust-str0m%200.26-DEA584?logo=rust&logoColor=black)](https://github.com/algesten/str0m)
[![HEVC](https://img.shields.io/badge/Codec-HEVC%208%2F10--bit-2563EB)](#视频与色彩管线)

</div>

---

TailDesk 是面向 Apple Silicon Mac 与 [Tailscale](https://tailscale.com/) / 局域网组网设计的低延迟远程桌面应用。前端采用原生 SwiftUI 液态玻璃（Liquid Glass）界面，内核基于纯 Rust `str0m` WebRTC，提供硬件加速 HEVC 串流、准确的 8/10-bit 色彩还原、立体声音频、双向剪贴板与 SHA-256 校验文件传输，无需自建中继服务器。

## 界面预览

> [!NOTE]
> 以下为应用界面的 **Mock 示意截图**，用于展示 TailDesk 的窗口布局、标题栏实时指标与核心配置项。

### 独立远程桌面窗口

每次连接都会在独立窗口中打开（自动记住每台设备的窗口大小），原生标题栏实时展示 **帧率、分辨率、码率、延迟**，不遮挡远端 macOS 菜单栏。

![TailDesk 远程桌面窗口 mock 截图](assets/mock-viewer.png)

### 设备列表与被控状态页

通过 Bonjour（`_taildesk._tcp`）与 Tailscale 自动发现已启动服务的 macOS 设备，支持同时连接多台被控端；本机被远程控制时，首页会展示醒目的状态卡片并支持一键开启防窥黑屏或断开。

![TailDesk 设备页 mock 截图](assets/mock-devices.png)

### 设置页

直接调整目标码率、分辨率、目标帧率（最高 120 FPS）、10-bit 色彩、Wi-Fi 突发平滑、立体声音频、双向剪贴板及无人值守选项。

![TailDesk 设置页 mock 截图](assets/mock-settings.png)

## 核心特性

| 模块 | 能力 |
| :--- | :--- |
| **视频与色彩** | `ScreenCaptureKit` → `VideoToolbox` HEVC（严格 `4:2:0`）→ `Metal`（`CAMetalLayer`）零拷贝管线。支持 **8-bit（BT.709）** 与 **10-bit Main10（自动对齐 BT.601 矩阵）**、HiDPI / 1x 缩放及 **30 / 60 / 90 / 120 FPS**。 |
| **网络与自适应** | 纯 Rust `str0m 0.26.0` WebRTC（DTLS-SRTP、ICE、SCTP），RFC 7798 MTU 保护分片（1140–1200 B 适配 Tailscale），TWCC 自适应码率、无线程 Token-Bucket **Wi-Fi 突发平滑**、指数退避自动重连（`1s → 15s`）。 |
| **键鼠与光标** | `CGEvent` 事件注入，含修饰键清洗、左/右/中键拖动、触控板精确滚动校准、系统快捷键透传、失焦/断开防卡键全释放，以及本地零延迟原生光标渲染。 |
| **音频** | 通过 `ScreenCaptureKit` 采集 48 kHz 16-bit 立体声 PCM，经不可靠无序 `audio` DataChannel 低延迟传输，支持被控端静音运行。 |
| **剪贴板与文件** | 双向文本与 PNG 图片剪贴板同步（SHA-256 防回环去重）；支持拖拽或 **`⌘C / ⌘V`** 直传文件与文件夹（`ditto` 自动打包），48 KB 分片 + SHA-256 校验，支持取消与失败重试。 |
| **无人值守与隐私** | 被控服务启动后默认监听 `:7788`，`MenuBarExtra` 常驻后台，被控期间持有 IOKit 防休眠断言，支持设备级记住 PIN、断开自动锁屏及**防窥黑屏**（`sharingType = .none`，**双击 `Esc` 退出**）。 |

## 架构概览

```text
TailDesk.app (Swift 6.2 / SwiftUI Liquid Glass, macOS 26+)
 ├── Media & Input
 │    ├── ScreenCaptureEngine     多显示器零拷贝采集（HiDPI / 1x）+ 立体声音频
 │    ├── HEVCCodec               VideoToolbox 硬件 H.265（8-bit BT.709 / 10-bit BT.601）
 │    ├── MetalVideoView          CVMetalTextureCache NV12 / P010 着色器渲染
 │    ├── AudioEngine             48 kHz 立体声 PCM 采集/播放 + 被控静音
 │    ├── InputInjector           CGEvent 键鼠、拖动、滚轮注入与防卡键释放
 │    ├── CursorMonitor           远端光标形状推送 + 本地原生零延迟渲染
 │    └── ClipboardSync           双向文本 / PNG 同步（SHA-256 去重）
 │
 ├── App & Reliability
 │    ├── RemoteSession           独立多会话窗口与每设备尺寸记忆
 │    ├── LANDiscovery            Bonjour（_taildesk._tcp）局域网发现（仅显示 macOS）
 │    ├── PrivacyShield           防窥黑屏遮罩（双击 Esc 退出）
 │    ├── PowerAssertionManager   IOKit 防系统/显示器休眠断言
 │    └── PreferencesStore        偏好设置、设备 PIN 与开机自启持久化
 │
 └── CTailDeskCore (C ABI FFI)
      └── taildesk-core (Rust staticlib)
           ├── str0m 0.26.0       DTLS-SRTP (apple-crypto)、ICE、SCTP DataChannel
           ├── TxPacer            无线程 Token-Bucket UDP 发包平滑
           ├── AdaptiveBitrate    TWCC BWE + 丢包/RTT 滞回控制
           ├── Direct Signaling   内置 HTTP/JSON 信令服务（默认 TCP :7788 + PIN）
           ├── Protocol           48 KB 分片文件传输 + SHA-256 校验
           └── Store              Tailscale 自动发现（`tailscale status --json`）与持久化
```

## 环境要求

- **macOS 26.0+**（推荐 Apple Silicon）
- **Xcode / Swift 6.2** 命令行工具
- **Rust 工具链**（支持 Edition 2024）
- **Tailscale** *（可选）*，用于跨网络直连

## 快速开始

### 1. 编译与打包

```bash
git clone https://github.com/tyuan511/TailDesk.git
cd TailDesk
./scripts/build.sh
```

脚本会编译 Rust 静态库（`taildesk-core`）、Release 模式构建 SwiftUI 应用、打包并签名生成 `TailDesk.app`。

> [!TIP]
> `scripts/build.sh` 会自动从钥匙串选取 `Developer ID Application` 或 `Apple Development` 证书签名，确保重新编译后 macOS 的**屏幕录制**与**辅助功能**权限不会失效；无证书时自动回退 ad-hoc 签名，也可通过 `TAILDESK_CODESIGN_IDENTITY="..."` 手动指定。

### 2. 运行内核测试

```bash
cargo test --manifest-path taildesk-core/Cargo.toml
```

包含本机回环 WebRTC H.265 + DataChannel + SHA-256 文件传输集成测试。

### 3. 双机连接

1. 在**被控端** Mac 打开 `TailDesk.app`，被控服务会默认自动启动并监听 TCP `:7788`。
2. 进入「设置」授予**屏幕录制**与**辅助功能**权限（可选设置连接 PIN）。
3. 在**主控端** Mac 打开 `TailDesk.app`，「设备」列表会自动通过 Bonjour 或 Tailscale 发现对方（也可点 **+** 手动添加 `<IP>:7788`）。
4. 点击「连接」，远程桌面将在独立窗口打开，主窗口保持可用。

### 单机回环测试

没有第二台 Mac 时，可在同机另起一个辅助被控实例用于本地调试：

```bash
./TailDesk.app/Contents/MacOS/TailDesk --dev-host 7799 --allow-input
```

随后在主窗口中连接 `127.0.0.1:7799` 即可。

## 快捷键

| 快捷键 | 功能 |
| :--- | :--- |
| `⌃⌥1` – `⌃⌥9` | 切换远端显示器 |
| `⌃⌘F` | 进入 / 退出远程窗口全屏 |
| `⌘C` / `⌘V`（选中文件时） | 直接向远端发送 Finder 文件 |
| `Esc`（双击） | 退出被控端防窥黑屏遮罩 |

## 视频与色彩管线

- **码率选项：** 自动自适应（最高 40 Mbps）、`10`、`20`、`35`、`50`、`80 Mbps`
- **分辨率选项：** `HiDPI 100%`、`HiDPI 75%`、`1x 100%`、`1x 75%`
- **帧率选项：** `30`、`60`、`90`、`120 FPS`（受被控端显示器物理刷新率限制）
- **色彩一致性：** `ScreenCaptureKit` 在 8-bit `420v` 下输出 **BT.709** 并附带完整标记，但在 10-bit `x420` 下会忽略 `colorMatrix`、省略附件并以 **BT.601** 系数编码。TailDesk 会在编码输入时按帧检测像素格式并精准保留/补齐对应矩阵（8-bit 用 `ITU_R_709_2`，10-bit 用 `ITU_R_601_4`），使 `MetalVideoView` 在两种位深下呈现一致的色彩。

## 当前已知边界

- **音频压缩：** 当前立体声音频采用 48 kHz 16-bit PCM 无压缩传输（约 1.5 Mbps），换取极低延迟与零外部依赖；暂未接入 Opus 压缩。
- **公网中继：** 未内置 STUN/TURN 中继，连接依赖于局域网或 Tailscale 组网。
- **文件传输：** 支持多文件/文件夹自动打包、取消与重试，暂不支持断点续传。
- **编码范围：** 仅启用硬件 HEVC `4:2:0`；已禁用 `4:4:4` 与软件 AV1 以避免色度花屏与高 CPU 占用。
