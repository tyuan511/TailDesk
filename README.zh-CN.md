<div align="center">

<img src="assets/AppIcon-1024.png" width="96" height="96" alt="TailDesk icon" />

# TailDesk

**基于纯 Swift 自研 TailLink（UDP）、硬件 HEVC 与零拷贝 Metal 的原生 macOS 液态玻璃远程桌面。**

[English](README.md) · [简体中文](README.zh-CN.md)

[![macOS](https://img.shields.io/badge/macOS-26%2B-000000?logo=apple&logoColor=white)](https://developer.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Protocol](https://img.shields.io/badge/Protocol-TailLink%20(UDP)-0EA5E9)](#为什么选择-taillink-而不是-webrtc)
[![HEVC](https://img.shields.io/badge/Codec-HEVC%208%2F10--bit%20%7C%204%3A4%3A4-2563EB)](#视频与色彩管线)
[![License](https://img.shields.io/badge/License-MIT-10B981)](LICENSE)

</div>

---

> [!NOTE]
> 已签名并经 Apple 公证的 Apple Silicon 安装包可在 [GitHub Releases](https://github.com/tyuan511/TailDesk/releases) 下载，应用内置自动更新。各版本变更可查看[双语发布说明](docs/release/)，也可按下方说明[从源码构建](#从源码构建)。

TailDesk 是面向 Apple Silicon Mac 与 [Tailscale](https://tailscale.com/) / 局域网组网设计的超低延迟远程桌面应用。采用**全链路纯 Swift 6.2**、零第三方依赖实现：原生 SwiftUI 液态玻璃（Liquid Glass）界面 + 自研 **TailLink** UDP 传输协议，提供硬件 HEVC（8/10-bit 与可选 YUV 4:4:4）、硬件 VSync 对齐 Metal 渲染、AAC-ELD 立体声音频与麦克风透传、双向剪贴板、断点续传文件传输、远端文件浏览器及钥匙串远程锁屏自动解锁，无需自建中继服务器。

## 界面预览

### 独立远程桌面窗口

每次连接可在独立窗口（或原生 macOS 标签页）中打开并自动记住每台设备的窗口尺寸，悬浮液态玻璃标题栏提供多屏切换标签与实时 **帧率、分辨率、码率、延迟** 状态，不遮挡远端 macOS 菜单栏。

![TailDesk 远程桌面窗口截图](assets/mock-viewer.png)

### 设备列表与被控状态页

通过 Bonjour（`_taildesk._tcp`）与 Tailscale 自动发现被控端，支持同时连接多台设备、收藏与分组、局域网唤醒（Wake-on-LAN）、备用地址故障转移，并在首页展示醒目的被控状态与系统权限引导卡片。

![TailDesk 设备页截图](assets/mock-devices.png)

### 设置页

即时生效的场景画质预设、码率、分辨率、帧率（最高 120 FPS）、10-bit / YUV 4:4:4 / CAS 锐化、音频、剪贴板、修饰键映射、配对安全、系统后台服务、权限诊断与自动更新控制。

![TailDesk 设置页截图](assets/mock-settings.png)

## 核心特性

| 模块 | 能力 |
| :--- | :--- |
| **视频、色彩与显示** | 零拷贝 `ScreenCaptureKit` → `VideoToolbox` HEVC → `Metal`（`CVMetalTextureCache`），支持硬件 VSync 相位对齐（`presentedTime`）。支持 **8-bit（BT.709）**、**10-bit Main10（P010）**、可选 **YUV 4:4:4 全色度**、**CAS 文字锐化**、**30 / 60 / 90 / 120 FPS**、HiDPI / 1x 缩放、**千兆局域网自动加速至 120–150 Mbps**、多显示器无缝原地切换（`⌃⌥1–9`），以及**无头 Mac 自动虚拟屏与虚拟屏分辨率预设**（`CGVirtualDisplay`）。 |
| **TailLink 传输协议（UDP）** | 纯 Swift UDP，16 字节帧头，默认 **X25519 + AES-256-GCM** 加密，**GF(2⁸) Cauchy RS FEC** + Fast NACK，四类流量隔离（`motion` / `input` / `media` / `bulk`），可配置固定 UDP 媒体端口（默认 `7789`），**DPLPMTUD** 路径 MTU 探测 + Tailscale `1172 B` 初始限长，**会话中 NAT 热迁移**，LAN / Wi-Fi / WAN 自适应节拍与实时端到端**延迟拆解 HUD**。 |
| **安全与访问治理** | 钥匙串持久化 **Ed25519** 设备身份。局域网陌生设备强制 **Pairing A**（6 位 SAS 当面确认或 8 位一次性 Crockford Base32 配对码）；同账号 Tailscale 设备通过 `tailscale status --json` 自动无感配对。支持被控访问策略（**自动允许完全控制 / 仅限观看 / 每次弹窗确认**）、多客户端抢占确认、本地悬浮**被控控制条**与**连接审计日志**。 |
| **无人值守与隐私保护** | **系统级后台服务**（`LoginWindow` + `Aqua` LaunchAgent，自动检测配置变更提示同步）、**基于本地钥匙串的远程锁屏与登录界面自动解锁**（密码仅保存在主控端钥匙串）、**Wake-on-LAN**（支持 ARP 自动查 MAC）、IOKit 防休眠、断开自动锁屏、**防窥黑屏**（`sharingType = .none`）与**锁定被控端物理键鼠**（本机紧急退出：双击 `Esc` 或 `⌃⌥⌘L`）。 |
| **输入、光标与手柄** | `CGEvent` 键鼠注入（修饰键清洗、离散滚轮逐格精准还原）、系统快捷键自动透传（`⌘Tab`、`⌘Space` 等，`⌃⌥Esc` 退出）、**修饰键映射**（`⌘↔⌃`、`⌘↔⌥`）、**自定义快捷宏**、**相对鼠标锁定**、触控板双指捏合与双指轻点缩放、本地零延迟原生光标，以及免驱 **Gamepad 手柄桥接**（Xbox / DualSense / Switch Pro / MFi）。 |
| **音频与远程协作** | 硬件 **AAC-ELD**（48 kHz 立体声、10 ms 帧）、被控端静音运行、**双向麦克风透传**、内置**远程对话与剪贴板历史**抽屉、**激光笔与屏幕批注**、无损 **PNG 截屏**以及硬件 **HEVC MP4 会话录制**。 |
| **剪贴板与文件传输** | 双向文本与 PNG 图片剪贴板同步（SHA-256 防回环，走后台通道不阻塞键鼠）。全新**文件传输工作台**支持拖拽或 `⌘C / ⌘V` 互传文件与文件夹（`ditto` 自动打包）、**断点续传**（`file_resume_ready`）、SHA-256 校验、千兆局域网独立高吞吐、状态筛选与搜索、剩余时间预估、原地重命名、移到废纸篓，并内置路径沙箱保护的**远端文件浏览器**。 |
| **更新与系统体验** | 自动多源竞速与故障切换更新（`GitHub`、`gh-proxy.com`、`ghproxy.net`），全链路校验固定 Ed25519 签名、SHA-256、Developer ID 签名与 Apple 公证；通过 LaunchServices 重启避免更新后录屏 TCC 权限失效；设置页与远程窗口内置分步权限引导；支持隐藏 Dock 图标**纯菜单栏运行**与中英文即时切换。 |

## 为什么选择 TailLink 而不是 WebRTC？

WebRTC 在跨平台浏览器与通用视频会议领域非常成熟，但**局域网 / Tailscale 下的交互式远程桌面**面临完全不同的约束：**极小控制包、绝对的键鼠优先级、超大突发关键帧、Wi-Fi 周期性微冻结、以及直连可达性**。

自研的 **TailLink** 协议完全围绕这些场景用纯 Swift 从头设计，针对远程桌面每一层延迟来源做了定制优化。

### 核心架构对比

| 维度 | 传统 WebRTC 方案 | TailLink（纯 Swift UDP） |
| :--- | :--- | :--- |
| **协议头与协议栈** | 多层 ICE / DTLS / SRTP / RTP / RTCP / SCTP 协议栈 | 单一原生 Swift UDP Socket，精简 **16 字节二进制帧头**（`magic = 0xD5`），`poll`/`kqueue` 唤醒管道事件循环，无多余协议层开销 |
| **加密与认证** | DTLS-SRTP 握手 + SDP 协商 + 静态 PIN | 默认强制 **X25519 + HKDF-SHA256 + 硬件 AES-256-GCM**（16 字节帧头 AAD）+ 轻量控制包 **SipHash-2-4** MAC；**Ed25519** 设备身份，零 SDP/ICE 开销 |
| **键鼠与大块数据隔离** | DataChannel 共用 SCTP 关联；大截图或文件易阻塞键鼠 | 多通道严格隔离：**`motion`**（仅保留最新鼠标位置、永不重传）、可靠有序 **`input`/`control`**（Lane 0）、实时 **`video`/`audio`**、平滑后台 **`clipboard`/`file`**（Lane 1） |
| **丢包恢复** | 以 1-RTT NACK / RTX 和 PLI 全关键帧重置为主 | **0-RTT GF(2⁸) Cauchy Reed-Solomon FEC**（`SIMD16<UInt8>` NEON 异或快路径 + 64 KB L1 常驻乘法表）+ 选择性 Fast NACK + 参考帧依赖感知恢复 |
| **LAN / Wi-Fi / WAN 自适应** | 面向通用视频会议假设；大 IDR 易打爆 Wi-Fi 队列 | 优质千兆局域网自动开启 **120–150 Mbps 高带宽与文件独立通道**；Wi-Fi/公网自动切换突发平滑、拥塞感知动态 QP 与 2 槽有界抖动平滑（WAN `25 ms` / LAN `50 ms` 反馈） |
| **NAT 与 MTU 适配** | 依赖完整 ICE / STUN / TURN 候选协商 | 固定 UDP 端口（默认 `7789`）、认证首包锁源、**AES-256-GCM 会话中 NAT 热迁移**，以及 **DPLPMTUD** 动态探测 + `1172 B` Tailscale/代理初始防分片上限 |
| **信令与配对** | HTTP SDP offer/answer + ICE 交换 + 手输 PIN | 直连 POSIX HTTP/JSON 信令（默认 `:7788`）；**局域网强制配对 A**（6 位 SAS 确认或 8 位一次性配对码），**Tailscale 同账号设备自动校验免配对**（比对 `UserID`） |
| **构建与依赖** | 通常需要引入大型第三方 WebRTC 库或 C++ 工具链及封装层 | **纯 Swift 6.2**，仅依赖苹果系统框架（`CryptoKit`、`Network`、`VideoToolbox`、`Metal`、`AudioToolbox`、`GameController`） |

### TailLink 流量分层示意

```mermaid
flowchart LR
    A[鼠标移动] --> B["motion 通道（最新位置覆盖，不重传）"]
    C[点击与键盘] --> D["input / control（Lane 0 · 可靠有序）"]
    E[控制指令] --> D
    F[长文本与 PNG 截图] --> G["bulk 通道（Lane 1 · 平滑限速，可靠）"]
    H[断点续传文件] --> G
    I[HEVC 与 AAC-ELD 媒体] --> J["实时媒体通道（RS FEC + Fast NACK）"]

    B --> K["单一 UDP Socket (:7789) · AES-256-GCM"]
    D --> K
    J --> K
    G --> K
```

因为鼠标移动不会重传过时坐标，而大截图和文件传输被完全隔离在后台平滑通道并实时礼让视频帧，**复制大截图或高速传大文件的同时继续打字与拖动窗口**不会出现队头阻塞卡顿。

### 实测优化数据（TailLink 深度优化对照）

使用真实编程桌面帧大小轨迹，在本机网络模拟器（`benchmarks/realworld_v2/bench_v2.swift`）中各跑 **5 轮** 混合负载对照（模拟 **35 Mbps** 带宽、**每 1.5 秒断流 100 ms**、**0.3% 随机丢包**，同时持续传输截图与键鼠输入）：

| 指标 | 深度优化前 | 深度优化后 | 变化 |
| :--- | ---: | ---: | ---: |
| **输入延迟 P99** | 15.05 ms | **3.87 ms** | **↓ 74.3%** |
| **首张完整关键帧到达** | 502.1 ms | **177.5 ms** | **↓ 64.6%** |
| **未交付帧比例** | 10.9% | **3.9%** | **↓ 64.2%** |
| 视频传输 P50 | 7.3 ms | **6.8 ms** | ↓ 6.8% |
| 视频传输 P95 | 72.0 ms | **68.5 ms** | ↓ 4.9% |
| 首秒之后视频 P99 | 101.3 ms | **90.9 ms** | ↓ 10.3% |
| 额外恢复关键帧次数 | 2 | **0** | **↓ 100%** |
| 截图分块完整到达 | 40 / 40 | **40 / 40** | 保持完整 |
| 超过 100 ms 的画面间隔 | 3 | 3 | 持平 |
| 含启动阶段视频 P99 | 101.3 ms | 157.2 ms | ↑ 55.2% *（启动尾延迟）* |

> [!NOTE]
> 以上数据为本机网络模拟器的**传输层**实测结果，不包含物理双机的采集、硬件编解码与屏幕扫描延迟。含启动阶段的视频 P99 上升是因为新版保留了更多等待有效参考帧的画面而非提前丢弃。

### WebRTC 依然擅长的场景（客观取舍）

TailLink 并不是 WebRTC 的通用替代品：
- **不支持浏览器端：** TailLink 基于原生 UDP，无法直接在网页中运行。
- **不内置 STUN/TURN 中继：** 跨公网连接依赖局域网或 Tailscale 组网，而非 ICE 打洞与公网 TURN 服务器。
- **聚焦 Apple 生态：** TailDesk 专注于 macOS ↔ macOS 原生体验，用更窄的平台边界换取更低的延迟、更简化的代码与零外部依赖。

## 架构概览

```text
TailDesk.app (纯 Swift 6.2 / SwiftUI Liquid Glass, macOS 26+)
 ├── 传输层 (TailLink)
 │    ├── TailDeskTransport       TailLink 统一传输门面
 │    ├── TailLinkEngine          16B 帧头 UDP 引擎、通道调度、DPLPMTUD、NAT 热迁移、ABR 与断点续传
 │    ├── TailLinkRS              GF(2^8) Cauchy Reed-Solomon FEC（NEON SIMD16 快路径）
 │    ├── TailLinkCrypto          X25519 + HKDF-SHA256 + AES-256-GCM + SipHash-2-4 控制 MAC
 │    ├── TailLinkSecurity        Ed25519 钥匙串身份、Pairing A 与 Tailscale status 校验器
 │    └── TailLinkSignaling       内置 HTTP/JSON 信令与配对服务（默认 :7788）
 │
 ├── 媒体与输入
 │    ├── ScreenCaptureEngine     多显示器零拷贝采集（原地热切换）+ 系统立体声音频
 │    ├── HEVCCodec               VideoToolbox 硬件 H.265（8-bit / 10-bit / 4:4:4 + 拥塞感知 QP）
 │    ├── MetalVideoView          CVMetalTextureCache 渲染（NV12 / P010 / BGRA、CAS 锐化、VSync 对齐）
 │    ├── VideoCadence            LAN / WAN 自适应呈现节拍与硬件 VSync 对齐
 │    ├── AudioEngine             硬件 AAC-ELD 48 kHz 立体声 + 被控静音 + 双向麦克风透传
 │    ├── InputInjector           CGEvent 键鼠、拖动、滚轮注入与防卡键释放
 │    ├── ShortcutTap             系统快捷键透传拦截（⌘Tab、⌘Space 等）
 │    ├── CursorMonitor           远端光标形状同步 + 本地原生零延迟渲染
 │    ├── ClipboardSync           双向文本 / PNG 同步（后台通道 + SHA-256 去重）
 │    ├── GamepadBridge           免驱 GCController 手柄到远端输入映射
 │    └── SessionRecorder         无损 PNG 截屏与硬件 HEVC MP4 会话录制
 │
 └── 核心与治理
      ├── AppState / RemoteSession 被控端控制器与独立多会话主控状态
      ├── HostEnvironment         设备存储、Tailscale 发现与直连 POSIX /health 探测
      ├── LANDiscovery / WakeOnLAN Bonjour（_taildesk._tcp）发现与 Magic Packet / ARP 唤醒
      ├── VirtualDisplayManager   无头 Mac 与预设 HiDPI CGVirtualDisplay 管理
      ├── RemoteScreenUnlocker    锁屏 / 登录界面监控与钥匙串加密远程解锁
      ├── SystemServiceManager    LoginWindow + Aqua LaunchAgent 安装与配置变更检测
      ├── RemoteFileBrowser       带符号链接与根目录沙箱保护的远端文件浏览
      ├── PrivacyShield / HostInputBlocker / HostControlBar   防窥黑屏、物理键鼠锁与被控控制条
      ├── RemoteAnnotationOverlay 激光笔与实时屏幕批注浮层
      ├── SoftwareUpdater         多源竞速更新器（Ed25519 + SHA-256 + 公证校验）
      └── PreferencesStore / ConnectionAuditStore / PowerAssertionManager
```

## 视频与色彩管线

- **场景画质预设：** `自动自适应`（常规最高 60 Mbps，洁净千兆局域网自动扩展至 **120–150 Mbps**）、`极致锐利`（最高 70 Mbps，启用 10-bit）、`均衡流畅`（最高 28 Mbps）、`超低延迟`（最高 16 Mbps，极限低队列）
- **手动码率上限：** 自动自适应、`10`、`20`、`35`、`50`、`80 Mbps`
- **分辨率与虚拟屏：** `HiDPI 100%`、`HiDPI 75%`、`1x 100%`、`1x 75%`，并内置一键虚拟屏预设（`自动匹配本机屏幕比例`、`1920×1080`、`2560×1440`、`1920×1200 HiDPI`、`3840×2160 4K HiDPI`）
- **目标帧率：** `30`、`60`、`90`、`120 FPS`（受被控端显示器物理刷新率限制）
- **色彩与锐度：**
  - **8-bit（`420v`）** 使用 BT.709；**10-bit（`x420` / Main10）** 会按帧识别 ScreenCaptureKit 的 BT.601 矩阵输出并精准补齐 `ITU_R_601_4` 标记，使两种位深呈现一致色彩。
  - **YUV 4:4:4 全色度**（可选开启）在兼容 Apple Silicon 硬件上保留完整色度采样，让红蓝小字与代码高亮边缘更清晰。
  - **CAS 画面锐化**（`关闭`、`自动`、`文字增强`）在 Metal 着色器中执行自适应对比度亮度锐化。

## 快速开始

### 环境要求

- **macOS 26.0+**（推荐 Apple Silicon）
- **Tailscale** *（可选）*，用于跨网络直连
- **Xcode / Swift 6.2** 命令行工具 *（仅从源码编译时需要）*

### 下载安装（推荐）

1. 在两台 Mac 上从 [GitHub Releases](https://github.com/tyuan511/TailDesk/releases) 下载最新的 `TailDesk-*-macOS-arm64.zip`。
2. 解压后将 **TailDesk.app** 拖入 `/Applications`（应用程序）目录。
3. 在**被控端** Mac 打开 `TailDesk.app`，进入「设置 → 系统权限」授予**录屏与系统录音**与**辅助功能**权限（弹窗时允许**本地网络**），授予录屏权限后重启一次 TailDesk。
4. 在**主控端** Mac 打开 `TailDesk.app`，「设备」页会自动通过 Bonjour 或 Tailscale 发现对方（也可按 `⇧⌘K` 或点 **+** 手动输入 `<IP>:7788`）。
5. 点击「连接」：
   - **同账号 Tailscale 设备**经 `tailscale status --json` 校验后自动无感配对。
   - **局域网设备**首次连接需完成 **Pairing A**（被控端确认 6 位验证码，或输入「设置」中生成的 8 位一次性配对码）。

> [!TIP]
> **防火墙与端口转发：** 若经过防火墙或 Tailscale 代理，请放行 **TCP `7788`**（信令与配对）和 **UDP `7789`**（音视频、输入与文件传输），或在「设置 → 被控服务与设备配对」中自定义端口。
>
> **无人值守主机：** 若需在锁屏或重启后的登录界面远程连接并解锁，请先将 `TailDesk.app` 放入 `/Applications`，在「设置 → 被控服务与设备配对」中开启**允许受信任设备远程解锁锁屏**并安装**系统级后台服务**。

### 从源码构建

```bash
git clone https://github.com/tyuan511/TailDesk.git
cd TailDesk
./scripts/build.sh
```

脚本会以 Release 模式构建纯 Swift 应用、嵌入应用图标、打包并签名生成 `TailDesk.app`。

> [!TIP]
> `scripts/build.sh` 会自动从钥匙串选取 `Developer ID Application` 或 `Apple Development` 证书签名，确保重新编译后 macOS 的**屏幕录制**与**辅助功能**权限不会失效；无证书时自动回退 ad-hoc 签名，也可通过 `TAILDESK_CODESIGN_IDENTITY="..."` 手动指定。

### 单机回环测试

没有第二台 Mac 时，可在同机另起一个使用独立临时 Ed25519 身份的辅助被控实例（自动回环免配对）：

```bash
./TailDesk.app/Contents/MacOS/TailDesk --dev-host 7789
# 仅在需要显式测试远程键鼠注入时附加 --allow-input
```

主窗口（`:7788`）会通过 Bonjour 自动发现该实例，方便端到端联调。

## 测试与性能基准

### 协议与帧节拍测试

```bash
SDK="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"

# 安全配对、AAC-ELD 编解码往返、防重放保护与核心回归测试
swiftc -O -sdk "$SDK" \
  TailDeskApp/Sources/TailDeskApp/Media/AudioEngine.swift \
  TailDeskApp/Sources/TailDeskApp/Media/ClipboardSync.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkRS.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkSecurity.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkCrypto.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkSignaling.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkEngine.swift \
  benchmarks/realworld_v2/phase1_tests.swift \
  -o /tmp/taildesk_phase1 && /tmp/taildesk_phase1

# 自适应渲染节拍与 VSync 对齐测试
swiftc -O -sdk "$SDK" \
  TailDeskApp/Sources/TailDeskApp/Media/VideoCadence.swift \
  benchmarks/realworld_v2/cadence_tests.swift \
  -o /tmp/taildesk_cadence && /tmp/taildesk_cadence
```

### 流畅度、带宽与资源负载基准

```bash
./scripts/build.sh
TAILDESK_BENCH_FPS=60 ./scripts/local_bench.sh code wifi 15 /tmp/td-code.json
./scripts/bench_v2.sh --scenario 7_pause --runs 5 --fps 60
```

请保持 Mac 解锁且测试窗口可见。排查抖动时可设置 `TAILDESK_BENCH_STAGES=/tmp/td-stages.csv`，采样结束后按实际上屏顺序写出每帧的源画面时间、编码完成、进入传输、首包、收齐、解码完成和 Metal 上屏时间（单调时钟，单位纳秒，不含图像数据）。

| 字段 | 含义 |
| :--- | :--- |
| `fps_1pct_low` | `1000` 除以最慢 1% 帧间隔的平均毫秒数（样本数向上取整），越高越好 |
| `interframe_p99_ms` | 相邻上屏时间间隔的第 99 百分位（最近秩），越低越好；不同于端到端延迟 `g2g_p99_ms` |
| `rx_mbps` / `tx_mbps` / `bandwidth_mbps` | 主控端实收、实发及双向合计平均 Mbps（含 TailLink 头、纠错和重传，不含 IP/UDP 头） |
| `client_cpu_pct` / `host_cpu_pct` | 主控端 / 被控端进程平均 CPU 占用（单核满载为 100%，可超过 100%） |
| `client_rss_mib` / `host_rss_mib` | 两端进程的时间加权平均驻留内存（约每 250 ms 采样）；`*_peak_rss_mib` 为采样峰值 |

数据不可用时字段为 `null`。传输层回放使用真实帧大小轨迹（`benchmarks/realworld_v2/traces/`），按完整帧到达计算帧间隔，多轮报告中位数。

## 快捷键与手势

| 快捷键 / 手势 | 功能 |
| :--- | :--- |
| `⇧⌘K` | 打开快速连接（Quick Connect） |
| `⌃⌥1` – `⌃⌥9` | 切换远端显示器 |
| `⌃⌘F` | 进入 / 退出远程窗口全屏 |
| `⌃⌥Esc` | 退出系统快捷键透传或释放相对鼠标锁定 |
| `⌘C` / `⌘V` *（选中 Finder 文件时）* | 直接向远端发送已复制的文件 |
| 触控板捏合 / 双指轻点 | 缩放远程画面（接近 `1.0×` 自动吸附；双指轻点在 `1.0× ↔ 2.0×` 间切换） |
| `Esc` *（被控端双击）* | 退出防窥黑屏遮罩或解锁被控端物理键鼠锁 |
| `⌃⌥⌘L` *（被控端）* | 紧急本地解除被控端物理键鼠锁 |

## 当前已知边界

- **无公网中继：** 未内置 STUN/TURN 中继，连接依赖于局域网或 Tailscale 组网。
- **平台范围：** 仅支持 macOS 26+ 原生应用（推荐 Apple Silicon），暂不支持浏览器或其他平台客户端。
- **FileVault 开机前解密：** 开启 FileVault 磁盘加密时，重启后的磁盘解密界面因系统与网络尚未启动，任何远程桌面都无法连接，需本地解锁或在重启前使用 `fdesetup authrestart`。
- **YUV 4:4:4 要求：** 需要兼容的 Apple Silicon 硬件并消耗更高带宽，建议在局域网环境下开启。
