# OpenUU Nano Changelog

## v0.1.0-nano.1 (Beta) — 2026-12-16

### English

First standalone experimental Beta preview of **OpenUU Nano** for macOS (`arm64` & `x86_64`) — an ultra-compact native single-window streamer (Host + Seamless-Window Client all-in-one) built directly on C11 sockets, `ScreenCaptureKit`, `VideoToolbox`, and AppKit for Tailscale and LAN environments.

- **Tailscale & LAN Direct Architecture (`CNanoWire`)**:
  - Pure C11 dual-stack TCP (`TCP_NODELAY`) control channel with `HMAC-SHA256` 6-digit PIN challenge-response authentication.
  - Tailscale-MTU-safe (`<= 1166 B`) UDP video frame fragmentation with 512-slot ring buffer, NACK packet-loss retransmission, and live RTT measurement.
  - One-click LAN UDP subnet discovery + local Tailscale online peer detection, automatically filtering out virtual bridge interfaces (`bridge*`, `vmnet*`, `awdl*`).
- **Seamless Single-Window Streaming & Floating Capsule Toolbar**:
  - Hardware-accelerated 60 FPS Retina HEVC (H.264 fallback) single-window capture and zero-copy `AVSampleBufferDisplayLayer` GPU rendering.
  - Borderless rounded Coherence windows with a frosted-glass floating capsule bar above each window (`Pin Always-on-Top`, `Float Above / Dock Top-Hover`, `Close Remote Window`, `Close Local Stream`, and live `FPS / Mbps / RTT` telemetry).
  - **Automatic Child Window & Floating Popover Follow**: Newly opened child/dialog windows automatically open on the client with their own floating control bar, while context menus, dropdowns, and popovers (`windowLayer > 0`) attach seamlessly as borderless floating child windows.
- **macOS 14+ Background Input & Bilingual UI**:
  - Background-safe window raising and click/scroll/keyboard injection (`AXUIElement` + `CGEvent`), shortcut forwarding (`⌘C`, `⌘V`, `⌘X`, `⌘A`, `⌘Z`, etc.), and bidirectional clipboard sync.
  - Titanium Frost line-art chameleon icon and instant `简体中文 / English` live switching (`⌘L`).
  - Completely isolated from standard OpenUU (`ren.1kb.openuu.nano`, port `19844`).

### 简体中文

**OpenUU Nano** 首个独立实验性 Beta 预览版（同时支持 macOS Apple Silicon `arm64` 与 Intel `x86_64`）——专为 Tailscale 与局域网直连打造的超轻量原生单窗口无缝远控工具（被控端 + 原生无缝多窗口主控端二合一）。

- **Tailscale 与局域网直连传输引擎（`CNanoWire`）**：
  - 纯 C11 双栈 TCP（`TCP_NODELAY`）控制通道 + `HMAC-SHA256` 6 位 PIN 挑战应答鉴权。
  - Tailscale MTU 安全（`<= 1166 B`）UDP 视频分片传输、512 槽发送缓冲、NACK 丢包重传与实时 RTT 延迟统计。
  - 支持局域网 UDP 广播一键发现与本机 Tailscale 在线设备识别，自动过滤虚拟机与系统桥接网卡（`bridge*`、`vmnet*`、`awdl*`）。
- **原生无边框无缝投屏窗口 + 顶部悬浮控制栏**：
  - 基于 `ScreenCaptureKit` + `VideoToolbox` 的 60 FPS Retina 硬件 HEVC（兼容 H.264）单窗口低延迟编码与 `AVSampleBufferDisplayLayer` GPU 直解渲染。
  - 采用无边框圆角窗口并配备外置毛玻璃悬浮胶囊控制栏（支持拖拽移动、一键 **置顶**、**外置常驻 / 顶部悬停内嵌** 切换、**关远端窗口**、**关本地投屏** 及实时帧率/码率/RTT 显示）。
  - **新开子窗口与弹出浮动窗自动跟随**：远端应用新打开的子窗口/弹窗自动在本地弹出独立无缝窗口（同样附带悬浮控制栏）；右键菜单、下拉列表、表情面板等浮动层自动以无边框子浮动窗精准跟随父窗口。
- **macOS 14+ 后台精确操控与中英双语热切换**：
  - 支持后台遮挡窗口自动置顶激活与键鼠/平滑滚轮注入、常用 `⌘` 快捷键直通及双向剪贴板同步。
  - 全新钛银冰川（Titanium Frost）单线条变色龙图标，内置简体中文 / English 双语界面（支持 `⌘L` 实时切换），且无冗余的启动期权限弹窗。
  - 与标准版 OpenUU 完全隔离（独立 Bundle ID `ren.1kb.openuu.nano`，默认端口 `19844`）。
