# OpenUU Nano

**English** · [简体中文](README.zh-CN.md)

**Direct native single-window streaming over Tailscale & LAN for macOS.**

Unlike browser-only full-desktop streamers, **OpenUU Nano** packs **both Host and Native Seamless-Window Client** into a single ultra-compact macOS executable (`~200 KB` compressed `.dmg`), outsourcing NAT traversal and overlay networking to your existing Tailscale (`100.64.0.0/10`), WireGuard, or physical LAN.

## Highlights

- **Zero External Network Bloat**: Connects directly over Tailscale (`utun*`) or LAN (`en*`) with one-click UDP peer discovery — zero cloud relays, zero `libwebrtc`, and zero embedded browser runtime.
- **Pure C11 `CNanoWire` Transport**:
  - Dual-stack TCP (`TCP_NODELAY`) control stream with `HMAC-SHA256` 6-digit PIN challenge-response authentication (`CommonCrypto`).
  - Tailscale-MTU-safe (`<= 1166 B`) UDP video fragmentation, zero-copy single-fragment fast path, 512-slot TX ring buffer, NACK packet-loss retransmission, and live RTT telemetry.
- **Native Seamless Windows + Floating Capsule Toolbar**:
  - **Host**: `ScreenCaptureKit` single-window Retina capture + `VideoToolbox` low-latency hardware HEVC / H.264 encoding (no B-frames) + background-safe `AXUIElement` / `CGEvent` window activation, mouse, smooth scroll, keyboard, and bidirectional clipboard sync.
  - **Client**: Renders each remote window as a borderless rounded macOS window on GPU via `AVSampleBufferDisplayLayer`, paired with a frosted-glass floating control capsule (`Pin Always-on-Top`, `Float Above / Dock Top-Hover`, `Close Remote Window`, `Close Local Stream`).
  - **Automatic Child & Floating Popover Follow**: Newly opened child/dialog windows and right-click menus, dropdowns, or emoji popovers (`windowLayer > 0`) automatically follow onto the client desktop.
- **Bilingual Live Switching**: Built-in `简体中文 / English` UI with instant `⌘L` hot-switching.
- **Isolated from Main OpenUU**:
  - Bundle ID: `ren.1kb.openuu.nano`
  - Default Port: `TCP/UDP 19844`
  - Preferences Suite: `ren.1kb.openuu.nano`

## Requirements & Installation

- **macOS 14.0 (Sonoma) or later** (Apple Silicon `arm64` & Intel `x86_64`).
- Download `OpenUU-Nano-v0.1.0-nano.1-macOS-arm64.dmg` (Apple Silicon) or `OpenUU-Nano-v0.1.0-nano.1-macOS-x86_64.dmg` (Intel) from GitHub Releases and drag **OpenUU Nano.app** to `/Applications`.
- On the Host Mac, grant **Screen Recording** (to capture selected windows) and **Accessibility** (to inject mouse/keyboard input).

## Build from Source

```bash
cd experiments/openuu-nano
chmod +x scripts/build-macos.sh
VERSION=0.1.0-nano.1 ./scripts/build-macos.sh

# Automated CLI loopback self-test
"./dist/OpenUU Nano.app/Contents/MacOS/OpenUUNano" --selftest

# Unit tests
swift test
```
