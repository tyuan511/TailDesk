<div align="center">

<img src="assets/AppIcon-1024.png" width="96" height="96" alt="TailDesk icon" />

# TailDesk

**基于纯 Swift 自研 TailLink（UDP）、硬件 HEVC 与零拷贝 Metal 的原生 macOS 液态玻璃远程桌面。**

[English](README.md) · [简体中文](README.zh-CN.md)

[![macOS](https://img.shields.io/badge/macOS-26%2B-000000?logo=apple&logoColor=white)](https://developer.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Protocol](https://img.shields.io/badge/Protocol-TailLink%20(UDP)-0EA5E9)](#为什么选择-taillink-而不是-webrtc)
[![HEVC](https://img.shields.io/badge/Codec-HEVC%208%2F10--bit-2563EB)](#视频与色彩管线)
[![License](https://img.shields.io/badge/License-MIT-10B981)](LICENSE)

</div>

---

> [!WARNING]
> **开发中：** TailDesk 目前仍处于积极开发阶段，功能与体验持续迭代中。Apple 芯片 Mac 的测试包通过 [GitHub 预发布](https://github.com/tyuan511/TailDesk/releases) 提供。可查看[双语发布说明](docs/release/)，或按照下方步骤从源码构建。

TailDesk 是面向 Apple Silicon Mac 与 [Tailscale](https://tailscale.com/) / 局域网组网设计的超低延迟远程桌面应用。采用**全链路纯 Swift 6.2** 实现：原生 SwiftUI 液态玻璃（Liquid Glass）界面 + 自研的 **TailLink** 传输协议（基于 UDP），提供硬件加速 HEVC 串流、准确的 8/10-bit 色彩还原、AAC-ELD 立体声音频、双向剪贴板与 SHA-256 校验文件传输，无需自建中继服务器，零外部运行时依赖。

## 界面预览

### 独立远程桌面窗口

每次连接都会在独立窗口中打开（自动记住每台设备的窗口大小），原生标题栏实时展示 **帧率、分辨率、码率、延迟**，不遮挡远端 macOS 菜单栏。

![TailDesk 远程桌面窗口截图](assets/mock-viewer.png)

### 设备列表与被控状态页

通过 Bonjour（`_taildesk._tcp`）与 Tailscale 自动发现已启动服务的 macOS 设备，支持同时连接多台被控端；本机被远程控制时，首页会展示醒目的状态卡片并支持一键开启防窥黑屏或断开。

![TailDesk 设备页截图](assets/mock-devices.png)

### 设置页

直接调整目标码率、分辨率、目标帧率（最高 120 FPS）、10-bit 色彩、Wi-Fi 突发平滑、立体声音频、双向剪贴板、设备配对安全及无人值守选项。

![TailDesk 设置页截图](assets/mock-settings.png)

## 为什么选择 TailLink 而不是 WebRTC？

WebRTC 在跨平台浏览器与通用视频会议领域非常成熟，但**局域网 / Tailscale 下的交互式远程桌面**面临完全不同的约束：**极小控制包、绝对的键鼠优先级、超大突发关键帧、Wi-Fi 周期性微冻结、以及直连可达性**。

自研的 **TailLink** 协议完全围绕这些场景用纯 Swift 从头设计，针对远程桌面每一层延迟来源做了定制优化。

### 核心架构对比

| 维度 | 传统 WebRTC 方案 | TailLink（纯 Swift UDP） |
| :--- | :--- | :--- |
| **协议头与协议栈** | 多层 ICE / DTLS / SRTP / RTP / RTCP / SCTP 协议栈 | 单一原生 Swift UDP Socket，精简 **16 字节二进制帧头**（`magic = 0xD5`），`poll` 唤醒管道事件循环，无多余协议层开销 |
| **加密与认证** | DTLS-SRTP 握手 + SDP 协商 + 静态 PIN | 默认强制 **X25519 + HKDF-SHA256 + 硬件 AES-256-GCM**（16 字节帧头 AAD）+ 轻量控制包 **SipHash-2-4** MAC；**Ed25519** 设备身份，零 SDP/ICE 开销 |
| **键鼠与大块数据隔离** | DataChannel 共用 SCTP 关联；大截图或长文本易阻塞键鼠 | 多通道严格隔离：**`motion`**（仅保留最新鼠标位置、永不重传）、可靠有序 **`input`/`control`**、实时 **`video`/`audio`**、平滑后台 **`clipboard`/`file*`** |
| **丢包恢复** | 以 1-RTT NACK / RTX 和 PLI 全关键帧重置为主 | **0-RTT GF(2⁸) Cauchy Reed-Solomon FEC**（`SIMD16<UInt8>` NEON 异或快路径 + 64 KB L1 常驻乘法表）+ 选择性 Fast NACK + 参考帧依赖感知恢复 |
| **Wi-Fi 大关键帧抗抖动** | 面向通用视频会议假设；大 IDR 易打爆 Wi-Fi 队列引发连续 PLI | 关键帧前短暂限码并分段恢复，Wi-Fi 码率定时器仅在有新反馈时调整。优先修复帧内缺口，合并排队中的重复重传，不抢发尚未发送的帧尾；大关键帧同时进行链路探测。 |
| **拥塞控制与排队预算** | 通用 TWCC / GCC，默认允许 100–300 ms 级缓冲 | **50 ms** 防重放加密反馈窗口（交付速率 + FEC 前丢包 + OWD + 在途量），BBR/GCC 混合自适应，收紧排队预算（普通视频 **85 ms** / 可丢增强帧 **30 ms**） |
| **信令与配对** | HTTP SDP offer/answer + ICE 交换 + 手输 PIN | 轻量 HTTP/JSON 信令（默认 `:7788`）；**局域网强制配对 A**（6 位 SAS 确认或 8 位一次性配对码），**Tailscale 同账号设备自动校验免配对**（直读 `tailscale status --json` 比对 `UserID`） |
| **构建与依赖** | 通常需要引入大型第三方 WebRTC 库或 C++ 工具链及封装层 | **纯 Swift 6.2**，仅依赖苹果系统框架（`CryptoKit`、`Network`、`VideoToolbox`、`Metal`、`AudioToolbox`） |

### TailLink 流量分层示意

```mermaid
flowchart LR
    A[鼠标移动] --> B["motion 通道（最新位置覆盖，不重传）"]
    C[点击与键盘] --> D["input / control（可靠有序）"]
    E[控制指令] --> D
    F[长文本与 PNG 截图] --> G["bulk 通道（平滑限速，可靠）"]
    H[文件传输] --> G
    I[HEVC 与 AAC-ELD 媒体] --> J["实时媒体通道（RS FEC + Fast NACK）"]

    B --> K[单一 UDP Socket · AES-256-GCM]
    D --> K
    J --> K
    G --> K
```

因为鼠标移动不会重传过时坐标，而大截图和文件传输被完全隔离在后台平滑通道，**复制大截图的同时继续打字、移动或拖动窗口**不再出现队头阻塞卡顿。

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
> 以上数据为本机网络模拟器的**传输层**实测结果，不包含物理双机的采集、硬件编解码与屏幕扫描延迟。含启动阶段的视频 P99 上升是因为新版保留了更多等待有效参考帧的画面而非提前丢弃，启动尾延迟仍在持续优化中。

### WebRTC 依然擅长的场景（客观取舍）

TailLink 并不是 WebRTC 的通用替代品：
- **不支持浏览器端：** TailLink 基于原生 UDP，无法直接在网页中运行。
- **不内置 STUN/TURN 中继：** 跨公网连接依赖局域网或 Tailscale 组网，而非 ICE 打洞与公网 TURN 服务器。
- **聚焦 Apple 生态：** TailDesk 专注于 macOS ↔ macOS 原生体验，用更窄的平台边界换取更低的延迟、更简化的代码与零外部依赖。

## 核心特性

| 模块 | 能力 |
| :--- | :--- |
| **视频与色彩** | `ScreenCaptureKit` → `VideoToolbox` HEVC（严格 `4:2:0`）→ `Metal`（`CAMetalLayer`，关闭 `displaySyncEnabled` 以压低桌面窗口呈现等待）。支持 **8-bit（BT.709）** 与 **10-bit Main10（自动对齐 BT.601 矩阵）**、HiDPI / 1x 缩放及 **30 / 60 / 90 / 120 FPS**。 |
| **传输协议（TailLink）** | 纯 Swift UDP，16 字节帧头，默认 X25519 + AES-256-GCM 加密，GF(2⁸) Cauchy RS FEC + Fast NACK，键鼠/控制/媒体/后台四类流量隔离，50 ms 反馈自适应码率，Wi-Fi 突发平滑与断线自动重连。 |
| **安全与配对** | 钥匙串持久化 Ed25519 设备身份。局域网连接强制走 **Pairing A**（6 位 SAS 验证码当面允许/拒绝，或 8 位一次性 Crockford Base32 配对码）；直读 `tailscale status --json` 校验同 `UserID` 的 Tailscale 设备自动无感配对。 |
| **键鼠与光标** | `CGEvent` 事件注入，含修饰键清洗、左/右/中键拖动、触控板精确滚动校准、系统快捷键透传、失焦/断开防卡键全释放、点击与移动顺序保护，以及本地零延迟原生光标渲染。 |
| **音频** | 基于 `ScreenCaptureKit` + `AudioToolbox` 的硬件 **AAC-ELD**（48 kHz 立体声、10 ms 帧、~128 kbps、每包约 80–180 B），支持被控端静音运行。 |
| **剪贴板与文件** | 双向文本与 PNG 图片剪贴板同步（SHA-256 防回环去重、后台线程重组、大截图走后台通道不抢占键鼠）；支持拖拽或 **`⌘C / ⌘V`** 直传文件与文件夹（`ditto` 自动打包），48 KB 分片 + SHA-256 校验，支持取消与失败重试。 |
| **无人值守与隐私** | 被控服务启动后默认监听 `:7788`，`MenuBarExtra` 常驻后台，被控期间持有 IOKit 防休眠断言，支持断开自动锁屏及**防窥黑屏**（`sharingType = .none`，**双击 `Esc` 退出**）。 |

## 架构概览

```text
TailDesk.app (纯 Swift 6.2 / SwiftUI Liquid Glass, macOS 26+)
 ├── 传输层 (TailLink)
 │    ├── TailDeskTransport       TailLink 统一传输门面
 │    ├── TailLinkEngine          16B 帧头 UDP 引擎、通道调度、Fast NACK、ABR 与 Pacing
 │    ├── TailLinkRS              GF(2^8) Cauchy Reed-Solomon FEC（NEON SIMD16 快路径）
 │    ├── TailLinkCrypto          X25519 + HKDF-SHA256 + AES-256-GCM + SipHash-2-4 控制 MAC
 │    ├── TailLinkSecurity        Ed25519 钥匙串身份、Pairing A 与 Tailscale status 校验器
 │    └── TailLinkSignaling       内置 HTTP/JSON 信令与配对服务（默认 :7788）
 │
 ├── 媒体与输入
 │    ├── ScreenCaptureEngine     多显示器零拷贝采集（HiDPI / 1x）+ 立体声音频
 │    ├── HEVCCodec               VideoToolbox 硬件 H.265（8-bit BT.709 / 10-bit BT.601）
 │    ├── MetalVideoView          CVMetalTextureCache NV12 / P010 着色器渲染
 │    ├── AudioEngine             硬件 AAC-ELD 48 kHz 立体声 10 ms 编解码 + 被控静音
 │    ├── InputInjector           CGEvent 键鼠、拖动、滚轮注入与防卡键释放
 │    ├── CursorMonitor           远端光标形状推送 + 本地原生零延迟渲染
 │    └── ClipboardSync           双向文本 / PNG 同步（后台通道 + SHA-256 去重）
 │
 └── 应用与可靠性
      ├── HostEnvironment         纯 Swift 本机信息、设备列表存储、Tailscale 发现与探测
      ├── RemoteSession           独立多会话窗口与每设备尺寸记忆
      ├── LANDiscovery            Bonjour（_taildesk._tcp）局域网发现（仅显示 macOS）
      ├── PrivacyShield           防窥黑屏遮罩（双击 Esc 退出）
      ├── PowerAssertionManager   IOKit 防系统/显示器休眠断言
      └── PreferencesStore        偏好设置与开机自启持久化
```

## 环境要求

- **macOS 26.0+**（推荐 Apple Silicon）
- **Xcode / Swift 6.2** 命令行工具
- **Tailscale** *（可选）*，用于跨网络直连

## 快速开始

### 1. 编译与打包

```bash
git clone https://github.com/tyuan511/TailDesk.git
cd TailDesk
./scripts/build.sh
```

脚本会直接以 Release 模式构建纯 Swift 应用、嵌入应用图标、打包并签名生成 `TailDesk.app`。

> [!TIP]
> `scripts/build.sh` 会自动从钥匙串选取 `Developer ID Application` 或 `Apple Development` 证书签名，确保重新编译后 macOS 的**屏幕录制**与**辅助功能**权限不会失效；无证书时自动回退 ad-hoc 签名，也可通过 `TAILDESK_CODESIGN_IDENTITY="..."` 手动指定。

### 2. 运行协议测试与基准工具

```bash
# 安全配对、AAC-ELD 编解码往返、防重放保护与核心回归测试
swiftc -O -parse-as-library \
  TailDeskApp/Sources/TailDeskApp/Media/AudioEngine.swift \
  TailDeskApp/Sources/TailDeskApp/Media/ClipboardSync.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkRS.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkSecurity.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkCrypto.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkSignaling.swift \
  TailDeskApp/Sources/TailDeskApp/Transport/TailLinkEngine.swift \
  benchmarks/realworld_v2/phase1_tests.swift \
  -o /tmp/phase1_tests && /tmp/phase1_tests
```

### 流畅度、带宽和资源负载

```bash
./scripts/build.sh
TAILDESK_BENCH_FPS=60 ./scripts/local_bench.sh code wifi 15 /tmp/td-code.json
./scripts/bench_v2.sh --scenario 7_pause --runs 5 --fps 60
```

请保持 Mac 解锁且测试窗口可见。排查抖动时可设置 `TAILDESK_BENCH_STAGES=/tmp/td-stages.csv`，采样结束后按实际上屏顺序写出每帧的源画面时间、编码完成、进入传输、首包、收齐、解码完成和 Metal 上屏时间（单调时钟，单位纳秒），不含图像数据。单机端到端测试预热 2 秒后，按 Metal 实际上屏时间统计。保留原有 JSON 字段，新增：

| 字段 | 含义 |
|---|---|
| `fps_1pct_low` | 1000 除以最慢 1% 帧间隔的平均毫秒数（样本数向上取整），越高越好 |
| `interframe_p99_ms` | 相邻上屏时间间隔的第 99 百分位（最近秩），越低越好；不同于端到端延迟 `g2g_p99_ms` |
| `rx_mbps` / `tx_mbps` / `bandwidth_mbps` | 主控端实收、实发及双向合计平均 Mbps，含 TailLink 头、纠错和重传，不含 IP/UDP 头；不是带宽上限 |
| `client_cpu_pct` / `host_cpu_pct` | 主控端 / 被控端进程平均 CPU 占用，单核满载为 100%，可超过 100% |
| `client_rss_mib` / `host_rss_mib` | 两端进程的时间加权平均驻留内存，约每 250 ms 采样；`client_peak_rss_mib` / `host_peak_rss_mib` 为采样峰值 |

数据不可用时新字段为 `null`。短测试的 1% low 容易受单次卡顿影响，建议多跑几轮。传输层回放使用真实帧大小轨迹（`benchmarks/realworld_v2/traces/`），按完整帧到达而非上屏计算帧间隔，CPU / RSS 是两端和模拟器所在进程的合计；多轮报告中位数。

### 3. 双机连接

1. 在**被控端** Mac 打开 `TailDesk.app`，被控服务会默认自动启动并监听 TCP `:7788`。
2. 进入「设置」授予**屏幕录制**与**辅助功能**权限。
3. 在**主控端** Mac 打开 `TailDesk.app`，「设备」列表会自动通过 Bonjour 或 Tailscale 发现对方（也可点 **+** 手动添加 `<IP>:7788`）。
4. 点击「连接」：
   - **同账号 Tailscale 设备**经 `tailscale status --json` 校验后自动无感配对。
   - **局域网设备**首次连接需完成 **Pairing A**（被控端确认 6 位验证码，或输入「设置」中生成的 8 位一次性配对码）。

### 单机回环测试

没有第二台 Mac 时，可在同机另起一个使用独立临时身份的辅助被控实例进行调试：

```bash
open -n ./TailDesk.app --args --dev-host 7799 --allow-input
```

主窗口（`:7788`）会通过 Bonjour 自动发现 `:7799` 实例，方便直接测试配对与串流。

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

- **公网中继：** 未内置 STUN/TURN 中继，连接依赖于局域网或 Tailscale 组网。
- **文件传输：** 支持多文件/文件夹自动打包、取消与重试，暂不支持断点续传。
- **编码范围：** 仅启用硬件 HEVC `4:2:0`；已禁用 `4:4:4` 与软件 AV1 以避免色度花屏与高 CPU 占用。
- **平台范围：** 仅支持 macOS 26+ 原生应用（推荐 Apple Silicon）。

## 许可证

[MIT](LICENSE)
