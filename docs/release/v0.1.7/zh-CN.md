## 简体中文

TailDesk `0.1.7` 是连接稳定性修复版，适用于运行 macOS 26 或更高版本的 Apple 芯片 Mac。本版本彻底修复了被控端处于息屏/锁屏状态时首次连接出现黑屏、10 秒后画面中断以及中文 macOS 下误报「缺少屏幕录制权限」的问题。

### 更新内容

- **修复首次唤醒锁屏后 10 秒自动息屏断流**：`PowerAssertionManager` 改为先持有 `PreventUserIdleDisplaySleep` 再声明 `UserIsActive`，并保持唤醒断言（不再 0ms 立即释放），同时在锁屏连接期间周期轻量续活，避免 macOS `powerd`/`WindowServer` 在亮屏 10 秒后强行熄灭显示器导致 `SCStream` 被系统停止。
- **采集前等待息屏唤醒并支持系统停流自动恢复**：被控端启动采集前会检测显示器是否仍处于休眠（`CGDisplayIsAsleep`），等待其真正亮起后再刷新 `SCShareableContent` 开始采帧；手动点击「重试画面」时也会先唤醒显示器。遇到系统暂停车流（`SCStreamError.systemStoppedStream`）或唤醒瞬态错误时，20 秒内最多自动唤醒并重建采集 3 次。
- **消除中文系统下误报录屏权限**：`ScreenCaptureEngine` 改为向上传递原始 `Error`（保留 `SCStreamErrorDomain` 与错误码）并忽略已过期的旧流回调，严格仅将 `SCStreamError.userDeclined`（`-3801`）或明确拒绝授权的文案识别为录屏 TCC 权限缺失，彻底避免将「找不到任何要捕捉的显示器」「音频/视频捕捉失败」等非权限类中文错误误报为缺少权限。
- **消除主控端首帧到达前的短暂黑屏**：`RemoteSession` 新增 `hasDecodedFirstFrame` 状态，主控端会等到真正解码出首帧视频后再撤下连接浮层，不再因提前收到 `codec_info` 而过早露出黑屏；同时避免锁屏解锁卡片与采集异常卡片重叠显示。
- **更新中英文 README 文档**：补充了远程锁屏解锁、系统级后台服务、更新源自动竞速与权限引导等近期特性的说明。

### 兼容性与注意事项

- 仅支持运行 macOS 26 或更高版本的 Apple 芯片 Mac，建议**两端均升级至 `0.1.7`**，以同时获得被控端唤醒/防误报修复与主控端首帧加载态优化。
- 若此前已安装 **系统级后台服务**，升级后如在「设置 → 被控端」看到 **需要同步** 提示，点击一次 **同步配置** 即可生效。
- 如通过防火墙或 Tailscale 入站代理转发，请放行 TCP `7788` 与 UDP `7789`（或「设置」中自定义的端口）。

### 安装与升级

1. 两台 Mac 均可在「设置 → 软件更新」中自动检查并更新，或在本页下载 `TailDesk-0.1.7-macOS-arm64.zip` 及同名 `.sha256` 校验文件。
2. 手动安装时请先退出 TailDesk，解压 `TailDesk-0.1.7-macOS-arm64.zip` 后将 **TailDesk.app** 拖入「应用程序」并重新打开。
3. 在被控端确认已授予「屏幕录制」「辅助功能」与「本地网络」权限即可正常连接。

如遇问题，欢迎在 [GitHub Issues](https://github.com/tyuan511/TailDesk/issues) 反馈，附上两端机型、macOS 版本、网络类型、显示分辨率与复现步骤，请勿附带配对码或隐私数据。
