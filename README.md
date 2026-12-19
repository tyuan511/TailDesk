# TailDesk

原生 macOS **液态玻璃 (Liquid Glass)** 远程桌面客户端/服务端，面向 Apple Silicon（M 系列芯片）与 Tailscale 组网深度优化。

## 架构

```text
TailDesk.app (Swift 6 / SwiftUI Liquid Glass, macOS 26/27)
 ├── Media & Control (零拷贝 GPU 管线)
 │    ├── ScreenCaptureKit        多显示器零拷贝采集 + 动态切换显示器
 │    ├── VideoToolbox HEVC       硬件 H.265 编码/解码（运行时探测 10-bit / 4:4:4，动态码率）
 │    ├── Metal (CAMetalLayer)    CVMetalTextureCache 零拷贝渲染
 │    └── CGEvent InputInjector   辅助功能权限检查 + 精确多屏坐标映射键鼠控制
 │
 └── CTailDeskCore (C ABI FFI)
      └── taildesk-core (Rust, staticlib)
           ├── str0m 0.26.0       纯 Rust WebRTC (apple-crypto DTLS-SRTP, ICE, SCTP)
           ├── RFC 7798 H.265 RTP MTU 1140–1200 分片保护（适配 Tailscale MTU 1280）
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

## 双机联调步骤（`home-macmini` ↔ `company-mbp`）

1. 将 `TailDesk.app` 拷到另一台 Mac（或同步源码运行 `./scripts/build.sh`）。
2. **被控端**：打开 TailDesk → 切到「被控服务」→ 授权「屏幕录制」与「辅助功能」→ 可选设置 PIN → 点击「启动服务」（默认监听 `:7788`）。
3. **主控端**：打开 TailDesk → 在「远程机器」中会自动通过 Tailscale 发现对方（或手动添加 `100.86.165.54:7788`）→ 点击「连接」。
4. 远程画面顶部的液态玻璃工具栏支持：
   - 多显示器切换
   - 画质与自适应预设切换（自动自适应 / 极致锐利 / 均衡流畅 / 超低延迟）
   - 键鼠控制开关、请求关键帧、全屏、断开
   - 拖拽文件到画面窗口（或点击发送按钮）直传文件
   - 底部实时性能 HUD（FPS / 码率 / TWCC BWE / RTT / 丢包 / 解码耗时 / 编码规格）

## 已知边界（MVP v0.1）

- **音频转发**与**剪贴板双向同步**尚未纳入 MVP v0.1，可在后续版本通过 Opus 音轨与 `control` DataChannel 扩展。
- Apple Silicon（M2/M4）硬件编解码优先走 **HEVC (H.265)**；AV1 在 M2 无硬解、M2/M4 均无硬编，因此暂不走软件 AV1。
- **跨公网非 Tailscale 环境**暂未内置 STUN/TURN 中继；当前直连覆盖 Tailscale (`100.64.0.0/10`) 与局域网。
- Ad-hoc 签名应用每次重新编译后，macOS 可能需要重新确认「屏幕录制 / 辅助功能」权限。
