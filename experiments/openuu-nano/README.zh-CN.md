# OpenUU Nano

[English](README.md) · **简体中文**

**基于 Tailscale 与局域网直连的 macOS 原生单窗口无缝远程工具。**

不同于仅提供网页端全屏观看的远控方案，**OpenUU Nano** 在单个超轻量原生 macOS 程序（安装包仅约 `200 KB`）中同时集成了 **被控共享端（Host）与原生无缝多窗口主控端（Client）**，将组网与内网穿透完全交由现有的 Tailscale（`100.64.0.0/10`）、WireGuard 或局域网完成。

## 核心特性

- **网络层外包、零运行时膨胀**：直接复用物理局域网（`en*`）与 Tailscale（`utun*`），支持一键扫描在线节点；无云端中继依赖、无 `libwebrtc`、无内嵌浏览器运行时。
- **纯 C11 `CNanoWire` 低延迟传输引擎**：
  - 双栈 TCP（`TCP_NODELAY`）控制通道 + 基于系统 `CommonCrypto` 的 `HMAC-SHA256` 6 位 PIN 挑战应答鉴权。
  - Tailscale MTU 安全（`<= 1166 B`）UDP 视频分片、单包零拷贝快速路径、512 槽发送环形缓冲、NACK 丢包重传与实时 RTT 测算。
- **原生无边框无缝窗口 + 顶部悬浮胶囊控制栏**：
  - **被控端（Host）**：`ScreenCaptureKit` 单窗口 Retina 采集 + `VideoToolbox` 硬件低延迟 HEVC / H.264 编码（零 B 帧）+ 后台安全的 `AXUIElement` / `CGEvent` 精确置顶激活、键鼠、平滑滚轮与双向剪贴板同步。
  - **主控端（Client）**：基于 `AVSampleBufferDisplayLayer` GPU 硬件直解渲染为本地无边框圆角窗口，自带毛玻璃悬浮胶囊控制栏（支持 **置顶**、**外置常驻 / 顶部悬停内嵌切换**、**关远端窗口**、**关本地投屏** 与实时帧率/延迟显示）。
  - **新开子窗口与弹出浮动窗自动跟随**：远端应用新打开的子窗口/对话框会自动弹出独立投屏窗口（同样附带悬浮控制栏）；右键菜单、下拉框、表情面板等浮动层（`windowLayer > 0`）自动作为无边框子浮动窗吸附在父窗口上方。
- **中英双语热切换**：内置简体中文与英文界面，支持按钮或 `⌘L` 实时无感切换。
- **与主项目 OpenUU 完全隔离**：
  - Bundle ID：`ren.1kb.openuu.nano`
  - 默认端口：`TCP/UDP 19844`
  - 独立配置域：`ren.1kb.openuu.nano`

## 系统要求与安装

- **macOS 14.0 (Sonoma) 及以上**（同时提供 Apple Silicon `arm64` 与 Intel `x86_64` 原生安装包）。
- 从 GitHub Releases 下载 `OpenUU-Nano-v0.1.0-nano.1-macOS-arm64.dmg`（Apple 芯片）或 `OpenUU-Nano-v0.1.0-nano.1-macOS-x86_64.dmg`（Intel 芯片），将 **OpenUU Nano.app** 拖入 `/Applications`。
- 作为被控端共享窗口时，按界面提示授予 **屏幕录制** 与 **辅助功能（键鼠控制）** 权限即可。

## 源码编译与验证

```bash
cd experiments/openuu-nano
chmod +x scripts/build-macos.sh
VERSION=0.1.0-nano.1 ./scripts/build-macos.sh

# 命令行端到端回环自检
"./dist/OpenUU Nano.app/Contents/MacOS/OpenUUNano" --selftest

# 运行单元测试
swift test
```
