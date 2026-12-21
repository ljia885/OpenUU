import AVFoundation
import AppKit
import CNanoWire
import CoreMedia
import Foundation
import VideoToolbox

// MARK: - Hardware Annex-B Video View + Native Input Surface

final class NanoVideoSurfaceView: NSView, @unchecked Sendable {
    let windowID: UInt32
    private let displayLayer = AVSampleBufferDisplayLayer()
    private let decodeQueue = DispatchQueue(label: "ren.1kb.openuu.nano.decode", qos: .userInteractive)
    private var trackingArea: NSTrackingArea?

    private var formatDesc: CMVideoFormatDescription?
    private var lastVPS: Data?
    private var lastSPS: Data?
    private var lastPPS: Data?
    private var lastCodec: UInt8 = 0
    private var awaitingKeyframe: Bool = true
    private var lastKeyframeReqTime: CFAbsoluteTime = 0

    // Telemetry counters (updated on decodeQueue)
    private var statsWindowStart: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var statsFrames: Int = 0
    private var statsBytes: Int = 0

    var onRequestKeyframe: (@Sendable () -> Void)?
    var onTelemetry: (@Sendable (_ codec: String, _ fps: Int, _ mbps: Double) -> Void)?
    var onMouseInput: ((_ kind: nw_mouse_kind_t, _ button: UInt8, _ clicks: UInt8, _ normX: UInt16, _ normY: UInt16, _ sdx: Int16, _ sdy: Int16, _ mods: UInt32) -> Void)?
    var onKeyInput: ((_ kind: nw_key_kind_t, _ keycode: UInt16, _ mods: UInt32, _ chars: String?) -> Void)?
    var onBeforePasteShortcut: (() -> Void)?
    var onTopHoverChanged: ((Bool) -> Void)?
    private var isTopEdgeHovered: Bool = false

    init(windowID: UInt32, frame: NSRect) {
        self.windowID = windowID
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 1.0).cgColor
        layer?.cornerRadius = 10
        layer?.masksToBounds = true

        displayLayer.videoGravity = .resize
        displayLayer.frame = bounds
        displayLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(displayLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea {
            removeTrackingArea(ta)
        }
        // Use .activeAlways so non-key floating context menus & popovers also receive smooth hover highlights!
        let opts: NSTrackingArea.Options = [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect]
        let ta = NSTrackingArea(rect: bounds, options: opts, owner: self, userInfo: nil)
        addTrackingArea(ta)
        trackingArea = ta
    }

    // MARK: - Hardware Decode Pipeline

    func enqueueFrame(codec: UInt8, flags: UInt8, annexB: Data) {
        decodeQueue.async { [weak self] in
            self?.decodeAnnexB(codec: codec, flags: flags, data: annexB)
        }
    }

    private func requestKeyframeThrottled() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastKeyframeReqTime >= 0.35 else { return }
        lastKeyframeReqTime = now
        onRequestKeyframe?()
    }

    private func decodeAnnexB(codec: UInt8, flags: UInt8, data: Data) {
        let ranges = Self.splitAnnexB(data)
        guard !ranges.isEmpty else { return }

        let isHEVC = (codec == UInt8(NW_CODEC_HEVC))
        var vps: Data?
        var sps: Data?
        var pps: Data?
        var sliceRanges: [Range<Int>] = []
        var totalAVCCBytes = 0
        var hasIDR = ((flags & UInt8(NW_FRAME_FLAG_KEYFRAME)) != 0)

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            for r in ranges where r.count > 0 {
                let b0 = base[r.lowerBound]
                if isHEVC {
                    let ntype = (b0 >> 1) & 0x3F
                    switch ntype {
                    case 32: vps = Data(bytes: base.advanced(by: r.lowerBound), count: r.count)
                    case 33: sps = Data(bytes: base.advanced(by: r.lowerBound), count: r.count)
                    case 34: pps = Data(bytes: base.advanced(by: r.lowerBound), count: r.count)
                    case 0...9, 16...21:
                        if (16...21).contains(ntype) { hasIDR = true }
                        sliceRanges.append(r)
                        totalAVCCBytes += 4 + r.count
                    default: break
                    }
                } else {
                    let ntype = b0 & 0x1F
                    switch ntype {
                    case 7: sps = Data(bytes: base.advanced(by: r.lowerBound), count: r.count)
                    case 8: pps = Data(bytes: base.advanced(by: r.lowerBound), count: r.count)
                    case 1, 5:
                        if ntype == 5 { hasIDR = true }
                        sliceRanges.append(r)
                        totalAVCCBytes += 4 + r.count
                    default: break
                    }
                }
            }
        }

        if isHEVC {
            if let vps, let sps, let pps,
               (vps != lastVPS || sps != lastSPS || pps != lastPPS || lastCodec != codec || formatDesc == nil) {
                lastVPS = vps
                lastSPS = sps
                lastPPS = pps
                lastCodec = codec
                formatDesc = Self.makeHEVCFormat(vps: vps, sps: sps, pps: pps)
            }
        } else if let sps, let pps,
                  (sps != lastSPS || pps != lastPPS || lastCodec != codec || formatDesc == nil) {
            lastVPS = nil
            lastSPS = sps
            lastPPS = pps
            lastCodec = codec
            formatDesc = Self.makeH264Format(sps: sps, pps: pps)
        }

        guard !sliceRanges.isEmpty, totalAVCCBytes > 0 else { return }

        if displayLayer.status == .failed {
            displayLayer.flush()
            awaitingKeyframe = true
        }

        if awaitingKeyframe {
            guard hasIDR, formatDesc != nil else {
                requestKeyframeThrottled()
                return
            }
            awaitingKeyframe = false
        }

        guard let fmt = formatDesc else {
            requestKeyframeThrottled()
            return
        }

        var blockBuf: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalAVCCBytes,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalAVCCBytes,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuf
        ) == kCMBlockBufferNoErr, let blockBuf else { return }

        var dstPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(blockBuf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &dstPtr) == kCMBlockBufferNoErr,
              let dstPtr else { return }

        data.withUnsafeBytes { rawBuf in
            guard let src = rawBuf.baseAddress else { return }
            var woff = 0
            for r in sliceRanges {
                var lenBE = UInt32(r.count).bigEndian
                memcpy(dstPtr.advanced(by: woff), &lenBE, 4)
                woff += 4
                memcpy(dstPtr.advanced(by: woff), src.advanced(by: r.lowerBound), r.count)
                woff += r.count
            }
        }

        var sampleBuf: CMSampleBuffer?
        var sampleSize = totalAVCCBytes
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuf,
            formatDescription: fmt,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuf
        ) == noErr, let sampleBuf else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuf, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        displayLayer.enqueue(sampleBuf)

        // Update 1-second rolling telemetry
        statsFrames += 1
        statsBytes += data.count
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - statsWindowStart
        if elapsed >= 1.0 {
            let fps = Int((Double(statsFrames) / elapsed).rounded())
            let mbps = (Double(statsBytes) * 8.0) / (elapsed * 1_000_000.0)
            let cname = isHEVC ? "HEVC" : "H.264"
            statsWindowStart = now
            statsFrames = 0
            statsBytes = 0
            onTelemetry?(cname, fps, mbps)
        }
    }

    private static func splitAnnexB(_ data: Data) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let n = data.count
            var i = 0
            var naluStart = -1
            while i + 3 <= n {
                if ptr[i] == 0 && ptr[i + 1] == 0 {
                    if ptr[i + 2] == 1 {
                        if naluStart >= 0 && i > naluStart {
                            ranges.append(naluStart..<i)
                        }
                        naluStart = i + 3
                        i += 3
                        continue
                    } else if i + 4 <= n && ptr[i + 2] == 0 && ptr[i + 3] == 1 {
                        if naluStart >= 0 && i > naluStart {
                            ranges.append(naluStart..<i)
                        }
                        naluStart = i + 4
                        i += 4
                        continue
                    }
                }
                i += 1
            }
            if naluStart >= 0 && naluStart < n {
                ranges.append(naluStart..<n)
            }
        }
        return ranges
    }

    private static func makeHEVCFormat(vps: Data, sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var fmt: CMVideoFormatDescription?
        let sizes = [vps.count, sps.count, pps.count]
        vps.withUnsafeBytes { vBuf in
            sps.withUnsafeBytes { sBuf in
                pps.withUnsafeBytes { pBuf in
                    guard let vp = vBuf.bindMemory(to: UInt8.self).baseAddress,
                          let sp = sBuf.bindMemory(to: UInt8.self).baseAddress,
                          let pp = pBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                    let ptrs: [UnsafePointer<UInt8>] = [vp, sp, pp]
                    ptrs.withUnsafeBufferPointer { pArr in
                        sizes.withUnsafeBufferPointer { sArr in
                            _ = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: 3,
                                parameterSetPointers: pArr.baseAddress!,
                                parameterSetSizes: sArr.baseAddress!,
                                nalUnitHeaderLength: 4,
                                extensions: nil,
                                formatDescriptionOut: &fmt
                            )
                        }
                    }
                }
            }
        }
        return fmt
    }

    private static func makeH264Format(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var fmt: CMVideoFormatDescription?
        let sizes = [sps.count, pps.count]
        sps.withUnsafeBytes { sBuf in
            pps.withUnsafeBytes { pBuf in
                guard let sp = sBuf.bindMemory(to: UInt8.self).baseAddress,
                      let pp = pBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                let ptrs: [UnsafePointer<UInt8>] = [sp, pp]
                ptrs.withUnsafeBufferPointer { pArr in
                    sizes.withUnsafeBufferPointer { sArr in
                        _ = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: pArr.baseAddress!,
                            parameterSetSizes: sArr.baseAddress!,
                            nalUnitHeaderLength: 4,
                             formatDescriptionOut: &fmt
                        )
                    }
                }
            }
        }
        return fmt
    }

    // MARK: - Mouse & Keyboard Event Capture

    private func normalizedPoint(for event: NSEvent) -> (UInt16, UInt16) {
        let local = convert(event.locationInWindow, from: nil)
        let w = max(1.0, bounds.width)
        let h = max(1.0, bounds.height)
        let nx = min(max(local.x / w, 0.0), 1.0)
        let ny = min(max(local.y / h, 0.0), 1.0)
        return (UInt16((nx * 65535.0).rounded()), UInt16((ny * 65535.0).rounded()))
    }

    private func cgModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var out: CGEventFlags = []
        if flags.contains(.shift) { out.insert(.maskShift) }
        if flags.contains(.control) { out.insert(.maskControl) }
        if flags.contains(.option) { out.insert(.maskAlternate) }
        if flags.contains(.command) { out.insert(.maskCommand) }
        return UInt32(truncatingIfNeeded: out.rawValue)
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let threshold: CGFloat = isTopEdgeHovered ? 46.0 : 34.0
        let topNow = local.y >= 0 && local.y <= threshold
        if topNow != isTopEdgeHovered {
            isTopEdgeHovered = topNow
            onTopHoverChanged?(topNow)
        }
        guard NSApp.isActive else { return }
        let (nx, ny) = normalizedPoint(for: event)
        onMouseInput?(NW_MOUSE_MOVE, 0, 0, nx, ny, 0, 0, cgModifiers(from: event.modifierFlags))
    }

    override func mouseExited(with event: NSEvent) {
        if isTopEdgeHovered {
            isTopEdgeHovered = false
            onTopHoverChanged?(false)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let (nx, ny) = normalizedPoint(for: event)
        onMouseInput?(NW_MOUSE_DOWN, 0, UInt8(clamping: event.clickCount), nx, ny, 0, 0, cgModifiers(from: event.modifierFlags))
    }

    override func mouseDragged(with event: NSEvent) {
        let (nx, ny) = normalizedPoint(for: event)
        onMouseInput?(NW_MOUSE_DRAG, 0, 1, nx, ny, 0, 0, cgModifiers(from: event.modifierFlags))
    }

    override func mouseUp(with event: NSEvent) {
        let (nx, ny) = normalizedPoint(for: event)
        onMouseInput?(NW_MOUSE_UP, 0, UInt8(clamping: event.clickCount), nx, ny, 0, 0, cgModifiers(from: event.modifierFlags))
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let (nx, ny) = normalizedPoint(for: event)
        onMouseInput?(NW_MOUSE_DOWN, 1, UInt8(clamping: event.clickCount), nx, ny, 0, 0, cgModifiers(from: event.modifierFlags))
    }

    override func rightMouseDragged(with event: NSEvent) {
        let (nx, ny) = normalizedPoint(for: event)
        onMouseInput?(NW_MOUSE_DRAG, 1, 1, nx, ny, 0, 0, cgModifiers(from: event.modifierFlags))
    }

    override func rightMouseUp(with event: NSEvent) {
        let (nx, ny) = normalizedPoint(for: event)
        onMouseInput?(NW_MOUSE_UP, 1, UInt8(clamping: event.clickCount), nx, ny, 0, 0, cgModifiers(from: event.modifierFlags))
    }

    override func otherMouseDown(with event: NSEvent) {
        let (nx, ny) = normalizedPoint(for: event)
        onMouseInput?(NW_MOUSE_DOWN, 2, UInt8(clamping: event.clickCount), nx, ny, 0, 0, cgModifiers(from: event.modifierFlags))
    }

    override func otherMouseDragged(with event: NSEvent) {
        let (nx, ny) = normalizedPoint(for: event)
        onMouseInput?(NW_MOUSE_DRAG, 2, 1, nx, ny, 0, 0, cgModifiers(from: event.modifierFlags))
    }

    override func otherMouseUp(with event: NSEvent) {
        let (nx, ny) = normalizedPoint(for: event)
        onMouseInput?(NW_MOUSE_UP, 2, UInt8(clamping: event.clickCount), nx, ny, 0, 0, cgModifiers(from: event.modifierFlags))
    }

    override func scrollWheel(with event: NSEvent) {
        let (nx, ny) = normalizedPoint(for: event)
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 4.0 : 40.0
        let dx = Int16(clamping: Int((event.scrollingDeltaX * scale).rounded()))
        let dy = Int16(clamping: Int((event.scrollingDeltaY * scale).rounded()))
        if dx != 0 || dy != 0 {
            onMouseInput?(NW_MOUSE_SCROLL, 0, 0, nx, ny, dx, dy, cgModifiers(from: event.modifierFlags))
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            // Keep Cmd+Q (12 = Quit app), Cmd+W (13 = Close local seamless window), Cmd+M (46 = Minimize), Cmd+H (4 = Hide) local!
            let localKeys: Set<UInt16> = [12, 13, 46, 4]
            if localKeys.contains(event.keyCode) {
                return super.performKeyEquivalent(with: event)
            }
            // Forward all other Cmd shortcuts (Cmd+C, Cmd+V, Cmd+X, Cmd+A, Cmd+Z, Cmd+F, Cmd+S, etc.) without macOS menu beep!
            if event.keyCode == 9 {
                onBeforePasteShortcut?()
            }
            onKeyInput?(NW_KEY_DOWN, event.keyCode, cgModifiers(from: flags), event.charactersIgnoringModifiers)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        // Intercept Command+V to push local clipboard text right before pasting into remote window
        if event.modifierFlags.contains(.command), event.keyCode == 9 {
            onBeforePasteShortcut?()
        }
        onKeyInput?(NW_KEY_DOWN, event.keyCode, cgModifiers(from: event.modifierFlags), event.characters)
    }

    override func keyUp(with event: NSEvent) {
        onKeyInput?(NW_KEY_UP, event.keyCode, cgModifiers(from: event.modifierFlags), nil)
    }

    override func flagsChanged(with event: NSEvent) {
        onKeyInput?(NW_KEY_FLAGS, event.keyCode, cgModifiers(from: event.modifierFlags), nil)
    }
}

// MARK: - Seamless Borderless Remote Window + Floating Capsule Bar + Auto-Followed Child/Popover Windows

private final class NanoSeamlessNSWindow: NSWindow {
    var isFloatingPopover: Bool = false

    override var canBecomeKey: Bool { !isFloatingPopover }
    override var canBecomeMain: Bool { !isFloatingPopover }
}

@MainActor
private final class NanoFloatingBarView: NSVisualEffectView {
    private let closeRemoteBtn = NSButton()
    private let titleLabel = NSTextField(labelWithString: "")
    private let pinBtn = NSButton()
    private let dockModeBtn = NSButton()
    private let closeLocalBtn = NSButton()
    private var trackingArea: NSTrackingArea?

    weak var dragTargetWindow: NSWindow?
    var onCloseRemote: (() -> Void)?
    var onTogglePin: (() -> Void)?
    var onToggleDockMode: (() -> Void)?
    var onCloseLocal: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    private var baseTitle: String = ""
    private var telemetryText: String = ""
    private var isPinned: Bool = false
    private var isDetachedAbove: Bool = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor(calibratedRed: 0.73, green: 0.90, blue: 0.99, alpha: 0.28).cgColor

        styleChipButton(closeRemoteBtn, tint: .systemRed, action: #selector(handleCloseRemote))
        addSubview(closeRemoteBtn)

        titleLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.alignment = .center
        addSubview(titleLabel)

        styleChipButton(pinBtn, tint: .secondaryLabelColor, action: #selector(handleTogglePin))
        addSubview(pinBtn)

        styleChipButton(dockModeBtn, tint: .secondaryLabelColor, action: #selector(handleToggleDock))
        addSubview(dockModeBtn)

        styleChipButton(closeLocalBtn, tint: .secondaryLabelColor, action: #selector(handleCloseLocal))
        addSubview(closeLocalBtn)

        refreshStrings()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    private func styleChipButton(_ btn: NSButton, tint: NSColor, action: Selector) {
        btn.bezelStyle = .inline
        btn.isBordered = false
        btn.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        btn.contentTintColor = tint
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 7
        btn.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        btn.refusesFirstResponder = true
        btn.target = self
        btn.action = action
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea {
            removeTrackingArea(ta)
        }
        let ta = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(ta)
        trackingArea = ta
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    func setTitle(_ title: String) {
        baseTitle = title
        updateCombinedLabel()
    }

    func setTelemetry(_ text: String) {
        telemetryText = text
        updateCombinedLabel()
    }

    func setPinned(_ pinned: Bool) {
        isPinned = pinned
        let sky = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1.0)
        pinBtn.contentTintColor = pinned ? sky : .secondaryLabelColor
        pinBtn.layer?.backgroundColor = pinned
            ? sky.withAlphaComponent(0.20).cgColor
            : NSColor.white.withAlphaComponent(0.08).cgColor
        refreshStrings()
    }

    func setDetachedAbove(_ detached: Bool) {
        isDetachedAbove = detached
        refreshStrings()
    }

    func refreshStrings() {
        closeRemoteBtn.title = NanoLang.s("✕ 关远端", "✕ Remote")
        closeRemoteBtn.toolTip = NanoLang.s("关闭远端窗口 (⌘W)", "Close remote window (⌘W)")

        pinBtn.title = isPinned ? NanoLang.s("📌 已置顶", "📌 Pinned") : NanoLang.s("置顶", "Pin")
        pinBtn.toolTip = NanoLang.s("保持此窗口始终置顶", "Keep seamless window always on top")

        dockModeBtn.title = isDetachedAbove ? NanoLang.s("⬇ 内嵌", "⬇ Dock") : NanoLang.s("⬆ 外置", "⬆ Float")
        dockModeBtn.toolTip = isDetachedAbove
            ? NanoLang.s("切换为窗口顶部悬停时自动显示", "Auto-hide inside top edge until hovered")
            : NanoLang.s("将浮动栏移到窗口上方外部（不遮挡远端标题栏）", "Float toolbar outside above window")

        closeLocalBtn.title = NanoLang.s("关投屏", "Close")
        closeLocalBtn.toolTip = NanoLang.s("仅关闭本地投屏窗口（不关闭远端应用）", "Close local stream window only")
        updateCombinedLabel()
        needsLayout = true
    }

    private func updateCombinedLabel() {
        if telemetryText.isEmpty {
            titleLabel.stringValue = baseTitle
        } else {
            titleLabel.stringValue = "\(baseTitle)  ·  \(telemetryText)"
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let btnH: CGFloat = 19
        let y = (h - btnH) / 2

        let leftW = max(56, ceil(closeRemoteBtn.fittingSize.width) + 12)
        closeRemoteBtn.frame = NSRect(x: 7, y: y, width: leftW, height: btnH)

        let closeW = max(46, ceil(closeLocalBtn.fittingSize.width) + 12)
        closeLocalBtn.frame = NSRect(x: bounds.width - closeW - 7, y: y, width: closeW, height: btnH)

        let dockW = max(48, ceil(dockModeBtn.fittingSize.width) + 12)
        dockModeBtn.frame = NSRect(x: closeLocalBtn.frame.minX - dockW - 5, y: y, width: dockW, height: btnH)

        let pinW = max(44, ceil(pinBtn.fittingSize.width) + 12)
        pinBtn.frame = NSRect(x: dockModeBtn.frame.minX - pinW - 5, y: y, width: pinW, height: btnH)

        let titleX = closeRemoteBtn.frame.maxX + 8
        let titleEndX = pinBtn.frame.minX - 8
        titleLabel.frame = NSRect(x: titleX, y: (h - 15) / 2, width: max(40, titleEndX - titleX), height: 15)
    }

    override func mouseDown(with event: NSEvent) {
        guard let targetWin = dragTargetWindow else {
            window?.performDrag(with: event)
            return
        }
        let startMouse = NSEvent.mouseLocation
        let startOrigin = targetWin.frame.origin
        self.window?.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: 60.0, mode: .eventTracking) { trackEvent, stop in
            guard let trackEvent else {
                stop.pointee = true
                return
            }
            if trackEvent.type == .leftMouseUp {
                stop.pointee = true
                return
            }
            let cur = NSEvent.mouseLocation
            targetWin.setFrameOrigin(NSPoint(
                x: startOrigin.x + (cur.x - startMouse.x),
                y: startOrigin.y + (cur.y - startMouse.y)
            ))
        }
    }

    @objc private func handleCloseRemote() { onCloseRemote?() }
    @objc private func handleTogglePin() { onTogglePin?() }
    @objc private func handleToggleDock() { onToggleDockMode?() }
    @objc private func handleCloseLocal() { onCloseLocal?() }
}

@MainActor
final class NanoSeamlessWindowController: NSObject, NSWindowDelegate {
    private static let prefStore = UserDefaults(suiteName: "ren.1kb.openuu.nano") ?? .standard
    private static let detachedPrefKey = "floating_bar_detached"

    let windowID: UInt32
    let kind: NanoWindowKind
    var parentWindowID: UInt32
    let window: NSWindow
    let videoView: NanoVideoSurfaceView
    private(set) var remoteLogicalSize: NSSize

    private var floatingBarPanel: NSPanel?
    private var floatingBarView: NanoFloatingBarView?
    private var isBarDetached: Bool
    private var isPinnedOnTop: Bool = false
    private var isTopHovered: Bool = false
    private var isBarHovered: Bool = false
    private var hideHoverTask: Task<Void, Never>?
    private var langObserver: NSObjectProtocol?
    private var popoverAnchorSpec: (relX: Int16, relY: Int16, fallbackW: UInt16, fallbackH: UInt16)?

    var isFloatingPopover: Bool {
        kind == .floatingPopover || kind == .overlayPreview
    }

    var onClosed: ((UInt32) -> Void)?
    var onCloseRemoteRequested: ((UInt32) -> Void)?
    var onGeometryChanged: ((UInt32) -> Void)?

    init(
        windowID: UInt32,
        parentWindowID: UInt32 = 0,
        kind: NanoWindowKind = .primaryNormal,
        width: UInt16,
        height: UInt16,
        appName: String,
        title: String,
        initialOrigin: NSPoint? = nil,
        rttProvider: @escaping @Sendable () -> Double
    ) {
        self.windowID = windowID
        self.parentWindowID = parentWindowID
        self.kind = kind
        let isPopover = (kind == .floatingPopover || kind == .overlayPreview)
        let minW: CGFloat = isPopover ? 32 : 150
        let minH: CGFloat = isPopover ? 20 : 100
        let initialRemote = NSSize(width: max(minW, CGFloat(width)), height: max(minH, CGFloat(height)))
        self.remoteLogicalSize = initialRemote

        if Self.prefStore.object(forKey: Self.detachedPrefKey) != nil {
            self.isBarDetached = Self.prefStore.bool(forKey: Self.detachedPrefKey)
        } else {
            self.isBarDetached = true
        }

        let fitted = isPopover ? initialRemote : Self.fitSizeToVisibleScreen(initialRemote)
        let style: NSWindow.StyleMask = isPopover
            ? [.borderless]
            : [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]

        let win = NanoSeamlessNSWindow(
            contentRect: NSRect(origin: initialOrigin ?? .zero, size: fitted),
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        win.isFloatingPopover = isPopover
        let displayTitle = title.isEmpty || title == appName ? appName : "\(appName) — \(title)"
        win.title = displayTitle
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.isReleasedWhenClosed = false
        win.acceptsMouseMovedEvents = true
        win.isMovableByWindowBackground = false

        if isPopover {
            win.hidesOnDeactivate = true
            win.level = (kind == .overlayPreview) ? .popUpMenu : .floating
            win.ignoresMouseEvents = (kind == .overlayPreview)
            win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        } else {
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.standardWindowButton(.closeButton)?.isHidden = true
            win.standardWindowButton(.miniaturizeButton)?.isHidden = true
            win.standardWindowButton(.zoomButton)?.isHidden = true
            win.contentAspectRatio = initialRemote
            win.collectionBehavior = [.managed, .fullScreenPrimary]
            if let origin = initialOrigin {
                win.setFrameOrigin(origin)
            } else {
                win.center()
            }
        }

        let surface = NanoVideoSurfaceView(windowID: windowID, frame: NSRect(origin: .zero, size: fitted))
        surface.layer?.cornerRadius = isPopover ? 8 : 10
        surface.autoresizingMask = [.width, .height]
        win.contentView = surface

        self.window = win
        self.videoView = surface
        super.init()
        win.delegate = self

        if !isPopover {
            setupFloatingBar(initialTitle: displayTitle)
            surface.onTopHoverChanged = { [weak self] hovered in
                Task { @MainActor [weak self] in
                    self?.handleTopHoverChanged(hovered)
                }
            }
            surface.onTelemetry = { [weak self] codec, fps, mbps in
                let rttMs = rttProvider()
                DispatchQueue.main.async {
                    guard let self else { return }
                    let rttText = rttMs > 0 ? String(format: " · %.1fms", rttMs) : ""
                    self.floatingBarView?.setTelemetry(String(format: "%@ %dfps · %.1fM%@", codec, fps, mbps, rttText))
                }
            }
            langObserver = NotificationCenter.default.addObserver(
                forName: NanoLang.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.floatingBarView?.refreshStrings()
                }
            }
        }
    }

    deinit {
        if let obs = langObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func updateDisplayTitle(appName: String, title: String) {
        let displayTitle = title.isEmpty || title == appName ? appName : "\(appName) — \(title)"
        guard window.title != displayTitle else { return }
        window.title = displayTitle
        floatingBarView?.setTitle(displayTitle)
    }

    private func setupFloatingBar(initialTitle: String) {
        guard !isFloatingPopover else { return }
        let bar = NanoFloatingBarView(frame: NSRect(x: 0, y: 0, width: 420, height: 28))
        bar.dragTargetWindow = window
        bar.setTitle(initialTitle)
        bar.setTelemetry(NanoLang.s("连接视频流…", "Streaming…"))
        bar.setDetachedAbove(isBarDetached)
        bar.setPinned(isPinnedOnTop)

        bar.onCloseRemote = { [weak self] in
            guard let self else { return }
            self.onCloseRemoteRequested?(self.windowID)
        }
        bar.onTogglePin = { [weak self] in
            self?.togglePinOnTop()
        }
        bar.onToggleDockMode = { [weak self] in
            self?.toggleBarDetachedMode()
        }
        bar.onCloseLocal = { [weak self] in
            self?.window.close()
        }
        bar.onHoverChanged = { [weak self] hovered in
            self?.isBarHovered = hovered
            self?.updateFloatingBarVisibility()
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 28),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentView = bar

        self.floatingBarView = bar
        self.floatingBarPanel = panel
    }

    private func attachAndPositionFloatingBar() {
        guard !isFloatingPopover, let panel = floatingBarPanel, window.isVisible else { return }
        if panel.parent !== window {
            window.addChildWindow(panel, ordered: .above)
        }
        repositionFloatingBar()
        updateFloatingBarVisibility()
        panel.orderFront(nil)
    }

    private func teardownFloatingBar() {
        hideHoverTask?.cancel()
        hideHoverTask = nil
        if let panel = floatingBarPanel {
            if let p = panel.parent {
                p.removeChildWindow(panel)
            }
            panel.orderOut(nil)
            panel.close()
        }
        floatingBarPanel = nil
        floatingBarView = nil
    }

    private func togglePinOnTop() {
        guard !isFloatingPopover else { return }
        isPinnedOnTop.toggle()
        window.level = isPinnedOnTop ? .floating : .normal
        floatingBarPanel?.level = isPinnedOnTop ? .floating : .normal
        floatingBarView?.setPinned(isPinnedOnTop)
        if let panel = floatingBarPanel, window.isVisible {
            panel.orderFront(nil)
        }
    }

    private func toggleBarDetachedMode() {
        guard !isFloatingPopover else { return }
        isBarDetached.toggle()
        Self.prefStore.set(isBarDetached, forKey: Self.detachedPrefKey)
        floatingBarView?.setDetachedAbove(isBarDetached)
        repositionFloatingBar()
        updateFloatingBarVisibility()
    }

    private func handleTopHoverChanged(_ hovered: Bool) {
        isTopHovered = hovered
        updateFloatingBarVisibility()
    }

    private func updateFloatingBarVisibility() {
        guard !isFloatingPopover, let panel = floatingBarPanel else { return }
        hideHoverTask?.cancel()
        hideHoverTask = nil

        if isBarDetached {
            panel.ignoresMouseEvents = false
            panel.alphaValue = 1.0
            return
        }

        if isTopHovered || isBarHovered {
            panel.ignoresMouseEvents = false
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                panel.animator().alphaValue = 1.0
            }
        } else {
            hideHoverTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(260))
                guard let self, !Task.isCancelled, !self.isBarDetached, !self.isTopHovered, !self.isBarHovered,
                      let p = self.floatingBarPanel else { return }
                p.ignoresMouseEvents = true
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.16
                    p.animator().alphaValue = 0.0
                }, completionHandler: nil)
            }
        }
    }

    func repositionFloatingBar() {
        guard !isFloatingPopover, let panel = floatingBarPanel else { return }
        let barW = min(max(360, round(window.frame.width * 0.72)), 520)
        let barH: CGFloat = 28
        let gap: CGFloat = 6

        var x = round(window.frame.midX - barW / 2)
        var y: CGFloat
        if isBarDetached {
            y = round(window.frame.maxY + gap)
            if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
                x = min(max(x, visible.minX + 6), max(visible.minX + 6, visible.maxX - barW - 6))
                if window.styleMask.contains(.fullScreen) || (y + barH > visible.maxY - 2) {
                    let belowY = round(window.frame.minY - barH - gap)
                    y = (!window.styleMask.contains(.fullScreen) && belowY >= visible.minY + 2)
                        ? belowY
                        : round(window.frame.maxY - barH - 8)
                }
            }
        } else {
            y = round(window.frame.maxY - barH - 8)
            if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
                x = min(max(x, visible.minX + 6), max(visible.minX + 6, visible.maxX - barW - 6))
            }
        }

        let target = NSRect(x: x, y: y, width: barW, height: barH)
        if abs(panel.frame.minX - target.minX) > 0.5 ||
            abs(panel.frame.minY - target.minY) > 0.5 ||
            abs(panel.frame.width - target.width) > 0.5 {
            panel.setFrame(target, display: true)
        }
    }

    func show(activate: Bool = true) {
        if isFloatingPopover {
            window.orderFront(nil)
            return
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(videoView)
        attachAndPositionFloatingBar()
        if activate {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func closeProgrammatically() {
        onClosed = nil
        if let parent = window.parent {
            parent.removeChildWindow(window)
        }
        teardownFloatingBar()
        window.orderOut(nil)
        window.close()
    }

    func updatePopoverPlacement(
        parentController: NanoSeamlessWindowController?,
        relX: Int16,
        relY: Int16,
        fallbackW: UInt16,
        fallbackH: UInt16
    ) {
        popoverAnchorSpec = (relX, relY, fallbackW, fallbackH)
        guard isFloatingPopover, let parentWC = parentController else { return }
        let parentWin = parentWC.window
        if window.parent !== parentWin && parentWin.isVisible {
            if let oldP = window.parent {
                oldP.removeChildWindow(window)
            }
            parentWin.addChildWindow(window, ordered: .above)
        }

        let scaleX = parentWin.frame.width / max(1.0, parentWC.remoteLogicalSize.width)
        let scaleY = parentWin.frame.height / max(1.0, parentWC.remoteLogicalSize.height)
        let targetW = max(32, round(remoteLogicalSize.width * scaleX))
        let targetH = max(20, round(remoteLogicalSize.height * scaleY))

        let rawX = parentWin.frame.minX + CGFloat(relX) * scaleX
        let rawY = parentWin.frame.maxY - CGFloat(relY) * scaleY - targetH
        let clamped = Self.clampFrameToScreen(
            NSRect(x: round(rawX), y: round(rawY), width: targetW, height: targetH),
            referenceFrame: parentWin.frame,
            fallbackScreen: parentWin.screen
        )
        if abs(window.frame.minX - clamped.minX) > 0.5 ||
            abs(window.frame.minY - clamped.minY) > 0.5 ||
            abs(window.frame.width - clamped.width) > 0.5 ||
            abs(window.frame.height - clamped.height) > 0.5 {
            window.setFrame(clamped, display: true)
        }
        if parentWin.isVisible && !parentWin.isMiniaturized {
            window.orderFront(nil)
        }
    }

    func reapplyPopoverPlacement(parentController: NanoSeamlessWindowController?) {
        guard let spec = popoverAnchorSpec else { return }
        updatePopoverPlacement(
            parentController: parentController,
            relX: spec.relX,
            relY: spec.relY,
            fallbackW: spec.fallbackW,
            fallbackH: spec.fallbackH
        )
    }

    func syncRemoteGeometry(width: UInt16, height: UInt16, parentLookup: ((UInt32) -> NanoSeamlessWindowController?)? = nil) {
        let minW: CGFloat = isFloatingPopover ? 32 : 120
        let minH: CGFloat = isFloatingPopover ? 20 : 80
        let newSize = NSSize(width: max(minW, CGFloat(width)), height: max(minH, CGFloat(height)))
        guard abs(newSize.width - remoteLogicalSize.width) > 2 || abs(newSize.height - remoteLogicalSize.height) > 2 else {
            return
        }
        remoteLogicalSize = newSize

        if isFloatingPopover {
            reapplyPopoverPlacement(parentController: parentLookup?(parentWindowID))
            return
        }

        window.contentAspectRatio = newSize
        let fitted = Self.fitSizeToVisibleScreen(newSize)
        var frame = window.frame
        frame.origin.y += frame.height - fitted.height
        frame.size = fitted
        window.setFrame(frame, display: true, animate: false)
        repositionFloatingBar()
        onGeometryChanged?(windowID)
    }

    func windowDidMove(_ notification: Notification) {
        if !isFloatingPopover {
            repositionFloatingBar()
            onGeometryChanged?(windowID)
        }
    }

    func windowDidResize(_ notification: Notification) {
        if !isFloatingPopover {
            repositionFloatingBar()
            onGeometryChanged?(windowID)
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        floatingBarPanel?.orderOut(nil)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        attachAndPositionFloatingBar()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        repositionFloatingBar()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        repositionFloatingBar()
    }

    func windowWillClose(_ notification: Notification) {
        teardownFloatingBar()
        if let parent = window.parent {
            parent.removeChildWindow(window)
        }
        onClosed?(windowID)
    }

    static func computeChildNormalOrigin(
        parentController: NanoSeamlessWindowController?,
        relX: Int16,
        relY: Int16,
        childSize: NSSize
    ) -> NSPoint? {
        guard let parentWC = parentController else { return nil }
        let pFrame = parentWC.window.frame
        let scaleX = pFrame.width / max(1.0, parentWC.remoteLogicalSize.width)
        let scaleY = pFrame.height / max(1.0, parentWC.remoteLogicalSize.height)
        var rawX = pFrame.minX + CGFloat(relX) * scaleX
        var rawY = pFrame.maxY - CGFloat(relY) * scaleY - childSize.height
        // Avoid completely overlapping exact top-left if the app spawned at identical origin
        if abs(rawX - pFrame.minX) < 8 && abs(rawY - (pFrame.maxY - childSize.height)) < 8 {
            rawX += 26
            rawY -= 26
        }
        let clamped = clampFrameToScreen(
            NSRect(x: round(rawX), y: round(rawY), width: childSize.width, height: childSize.height),
            referenceFrame: pFrame,
            fallbackScreen: parentWC.window.screen
        )
        return clamped.origin
    }

    static func clampFrameToScreen(_ rect: NSRect, referenceFrame: NSRect, fallbackScreen: NSScreen?) -> NSRect {
        let center = NSPoint(x: referenceFrame.midX, y: referenceFrame.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? fallbackScreen
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return rect }
        let w = min(rect.width, max(32, visible.width - 12))
        let h = min(rect.height, max(20, visible.height - 40))
        let cx = min(max(rect.minX, visible.minX + 6), max(visible.minX + 6, visible.maxX - w - 6))
        let cy = min(max(rect.minY, visible.minY + 6), max(visible.minY + 6, visible.maxY - h - 36))
        return NSRect(x: cx, y: cy, width: w, height: h)
    }

    static func fitSizeToVisibleScreen(_ desired: NSSize) -> NSSize {
        guard let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else {
            return desired
        }
        let maxW = max(320, visible.width * 0.88)
        let maxH = max(240, (visible.height - 38) * 0.86)
        if desired.width <= maxW && desired.height <= maxH {
            return desired
        }
        let scale = min(maxW / desired.width, maxH / desired.height)
        return NSSize(width: (desired.width * scale).rounded(), height: (desired.height * scale).rounded())
    }
}

// MARK: - Client Connection & Stream Router

final class NanoClientController: @unchecked Sendable {
    private var rawClient: OpaquePointer?
    private let lock = NSLock()
    private var connectGen: UInt64 = 0
    private var isConnectingFlag: Bool = false
    private var videoTargets: [UInt32: (view: NanoVideoSurfaceView, lastW: UInt16, lastH: UInt16)] = [:]
    private var seamlessWindows: [UInt32: NanoSeamlessWindowController] = [:]
    private var autoSpawnedIDs: Set<UInt32> = []

    var onWindowsUpdated: (@Sendable ([NanoRemoteWindow]) -> Void)?
    var onConnectionState: (@Sendable (Bool, String) -> Void)?

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return rawClient != nil
    }

    var isConnectingOrConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isConnectingFlag || rawClient != nil
    }

    func connect(host: String, port: UInt16, pin: String) -> Result<Void, NSError> {
        disconnect(notify: false)

        let myGen: UInt64 = lock.withLock {
            connectGen &+= 1
            isConnectingFlag = true
            return connectGen
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let ctrlCB: nw_client_ctrl_cb = { ctx, mtype, payload, plen in
            guard let ctx else { return }
            let ctl = Unmanaged<NanoClientController>.fromOpaque(ctx).takeUnretainedValue()
            ctl.handleControl(msgType: mtype, payload: payload, len: Int(plen))
        }
        let videoCB: nw_client_video_cb = { ctx, wid, _, codec, flags, lw, lh, data, dlen in
            guard let ctx, let data, dlen > 0 else { return }
            let ctl = Unmanaged<NanoClientController>.fromOpaque(ctx).takeUnretainedValue()
            let frameData = Data(bytes: data, count: Int(dlen))
            ctl.handleVideoFrame(windowID: wid, codec: codec, flags: flags, logicalW: lw, logicalH: lh, data: frameData)
        }
        let stateCB: nw_client_state_cb = { ctx, connected, reasonPtr in
            guard let ctx else { return }
            let ctl = Unmanaged<NanoClientController>.fromOpaque(ctx).takeUnretainedValue()
            let reason = reasonPtr.map { String(cString: $0) } ?? ""
            ctl.handleState(connected: connected, reason: reason)
        }

        var errBuf = [CChar](repeating: 0, count: 160)
        // Note: pass nil for stateCB during synchronous connect so we only fire connected=true AFTER rawClient is stored & verified not cancelled!
        let created = host.withCString { hCStr in
            pin.withCString { pCStr in
                nw_client_connect(hCStr, port, pCStr, ctrlCB, videoCB, stateCB, selfPtr, &errBuf, errBuf.count)
            }
        }

        guard let created else {
            let stillCurrent = lock.withLock { () -> Bool in
                if connectGen == myGen {
                    isConnectingFlag = false
                    return true
                }
                return false
            }
            if !stillCurrent {
                return .failure(NSError(domain: "NanoClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Cancelled"]))
            }
            let msg = String(cString: errBuf)
            return .failure(NSError(domain: "NanoClient", code: -1, userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? "Connection failed" : msg]))
        }

        let accepted: Bool = lock.withLock {
            if connectGen == myGen {
                isConnectingFlag = false
                rawClient = created
                return true
            }
            return false
        }

        if !accepted {
            // User clicked Cancel / Disconnect while connect() was in flight!
            nw_client_destroy(created)
            onConnectionState?(false, "")
            return .failure(NSError(domain: "NanoClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Cancelled"]))
        }

        onConnectionState?(true, "Connected")
        requestWindowList()
        return .success(())
    }

    func disconnect(notify: Bool = true) {
        lock.lock()
        connectGen &+= 1
        let wasActive = isConnectingFlag || (rawClient != nil)
        isConnectingFlag = false
        let c = rawClient
        rawClient = nil
        videoTargets.removeAll()
        autoSpawnedIDs.removeAll()
        let openWins = Array(seamlessWindows.values)
        seamlessWindows.removeAll()
        lock.unlock()

        if let c {
            nw_client_destroy(c)
        }
        if !openWins.isEmpty {
            let closeWindows: @MainActor @Sendable () -> Void = {
                for wc in openWins {
                    wc.closeProgrammatically()
                }
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { closeWindows() }
            } else {
                DispatchQueue.main.async(execute: closeWindows)
            }
        }
        if notify && wasActive {
            onConnectionState?(false, "")
        }
    }

    func requestWindowList() {
        lock.lock()
        let c = rawClient
        lock.unlock()
        guard let c else { return }
        _ = nw_client_send_ctrl(c, UInt8(NW_MSG_LIST_WINDOWS.rawValue), nil, 0)
    }

    func currentRTTMilliseconds() -> Double {
        lock.lock()
        let c = rawClient
        lock.unlock()
        guard let c else { return 0 }
        let us = nw_client_rtt_us(c)
        return Double(us) / 1000.0
    }

    @MainActor
    private func createAndWireWindowController(
        windowID: UInt32,
        parentWindowID: UInt32,
        kind: NanoWindowKind,
        width: UInt16,
        height: UInt16,
        appName: String,
        title: String,
        initialOrigin: NSPoint? = nil
    ) -> NanoSeamlessWindowController {
        let wc = NanoSeamlessWindowController(
            windowID: windowID,
            parentWindowID: parentWindowID,
            kind: kind,
            width: width,
            height: height,
            appName: appName,
            title: title,
            initialOrigin: initialOrigin
        ) { [weak self] in
            self?.currentRTTMilliseconds() ?? 0
        }

        wc.videoView.onRequestKeyframe = { [weak self] in
            self?.requestKeyframe(windowID: windowID)
        }
        wc.videoView.onBeforePasteShortcut = { [weak self] in
            self?.pushLocalClipboard()
        }
        wc.videoView.onMouseInput = { [weak self] mkind, button, clicks, nx, ny, sdx, sdy, mods in
            self?.sendMouse(windowID: windowID, kind: mkind, button: button, clicks: clicks, normX: nx, normY: ny, sdx: sdx, sdy: sdy, mods: mods)
        }
        wc.videoView.onKeyInput = { [weak self] kkind, keycode, mods, chars in
            self?.sendKey(windowID: windowID, kind: kkind, keycode: keycode, mods: mods, chars: chars)
        }
        wc.onCloseRemoteRequested = { [weak self] wid in
            self?.sendCloseRemoteWindow(windowID: wid)
        }
        wc.onGeometryChanged = { [weak self] parentWID in
            self?.repositionDependentPopovers(forParentID: parentWID)
        }
        wc.onClosed = { [weak self] wid in
            self?.closeSeamlessWindow(windowID: wid)
        }
        return wc
    }

    @MainActor
    private func repositionDependentPopovers(forParentID parentID: UInt32) {
        let snapshot: [(popover: NanoSeamlessWindowController, parent: NanoSeamlessWindowController?)] = lock.withLock {
            let parentWC = seamlessWindows[parentID]
            return seamlessWindows.values
                .filter { $0.isFloatingPopover && $0.parentWindowID == parentID }
                .map { ($0, parentWC) }
        }
        for pair in snapshot {
            pair.popover.reapplyPopoverPlacement(parentController: pair.parent)
        }
    }

    @MainActor
    func openSeamlessWindow(_ info: NanoRemoteWindow, preferHEVC: Bool = true, maxFPS: UInt16 = 60, maxKbps: UInt16 = 12000) {
        let existing: NanoSeamlessWindowController? = lock.withLock { seamlessWindows[info.windowID] }
        if let existing {
            existing.show()
            requestKeyframe(windowID: info.windowID)
            return
        }

        let wc = createAndWireWindowController(
            windowID: info.windowID,
            parentWindowID: 0,
            kind: .primaryNormal,
            width: info.width,
            height: info.height,
            appName: info.appName,
            title: info.title
        )

        lock.lock()
        seamlessWindows[info.windowID] = wc
        videoTargets[info.windowID] = (wc.videoView, info.width, info.height)
        autoSpawnedIDs.remove(info.windowID)
        let c = rawClient
        lock.unlock()

        wc.show()

        guard let c else { return }
        var req = nw_subscribe_req_t(
            window_id: info.windowID.bigEndian,
            max_fps: maxFPS.bigEndian,
            max_kbps: maxKbps.bigEndian,
            prefer_hevc: preferHEVC ? 1 : 0,
            reserved: (0, 0, 0)
        )
        withUnsafeBytes(of: &req) { rawBuf in
            _ = nw_client_send_ctrl(c, UInt8(NW_MSG_SUBSCRIBE_WIN.rawValue), rawBuf.bindMemory(to: UInt8.self).baseAddress, UInt32(rawBuf.count))
        }
    }

    @MainActor
    private func applyTopology(_ items: [NanoTopologyWindow]) {
        let stillConnected = lock.withLock { rawClient != nil }
        guard stillConnected else { return }

        let incomingIDs = Set(items.map(\.windowID))
        var toClose: [NanoSeamlessWindowController] = []

        lock.lock()
        let staleAutoIDs = autoSpawnedIDs.subtracting(incomingIDs)
        for swid in staleAutoIDs {
            autoSpawnedIDs.remove(swid)
            videoTargets.removeValue(forKey: swid)
            if let wc = seamlessWindows.removeValue(forKey: swid) {
                toClose.append(wc)
            }
        }
        lock.unlock()

        for wc in toClose {
            wc.closeProgrammatically()
        }

        // First process normal child windows so any popovers anchored to a newly opened child window find their parent immediately!
        let ordered = items.sorted { a, b in
            let aPop = (a.kind == .floatingPopover || a.kind == .overlayPreview)
            let bPop = (b.kind == .floatingPopover || b.kind == .overlayPreview)
            if aPop != bPop { return !aPop }
            return a.windowID < b.windowID
        }

        for item in ordered {
            let (existing, parentWC): (NanoSeamlessWindowController?, NanoSeamlessWindowController?) = lock.withLock {
                (seamlessWindows[item.windowID], seamlessWindows[item.parentWindowID])
            }

            if let existing {
                existing.parentWindowID = item.parentWindowID
                if existing.isFloatingPopover {
                    existing.updatePopoverPlacement(
                        parentController: parentWC,
                        relX: item.relX,
                        relY: item.relY,
                        fallbackW: item.width,
                        fallbackH: item.height
                    )
                } else {
                    existing.updateDisplayTitle(appName: item.appName, title: item.title)
                }
                continue
            }

            // Ignore orphan floating popovers whose parent normal window was already closed locally
            if (item.kind == .floatingPopover || item.kind == .overlayPreview) && parentWC == nil {
                continue
            }

            let fittedChildSize = NanoSeamlessWindowController.fitSizeToVisibleScreen(
                NSSize(width: max(150, CGFloat(item.width)), height: max(100, CGFloat(item.height)))
            )
            let childOrigin: NSPoint? = (item.kind == .childNormal)
                ? NanoSeamlessWindowController.computeChildNormalOrigin(
                    parentController: parentWC,
                    relX: item.relX,
                    relY: item.relY,
                    childSize: fittedChildSize
                )
                : nil

            let wc = createAndWireWindowController(
                windowID: item.windowID,
                parentWindowID: item.parentWindowID,
                kind: item.kind,
                width: item.width,
                height: item.height,
                appName: item.appName,
                title: item.title,
                initialOrigin: childOrigin
            )

            lock.lock()
            seamlessWindows[item.windowID] = wc
            videoTargets[item.windowID] = (wc.videoView, item.width, item.height)
            autoSpawnedIDs.insert(item.windowID)
            lock.unlock()

            if wc.isFloatingPopover {
                wc.updatePopoverPlacement(
                    parentController: parentWC,
                    relX: item.relX,
                    relY: item.relY,
                    fallbackW: item.width,
                    fallbackH: item.height
                )
            } else {
                // Newly opened normal/dialog window: show with its own floating capsule bar!
                wc.show(activate: NSApp.isActive)
            }
            requestKeyframe(windowID: item.windowID)
        }
    }

    @MainActor
    private func closeSeamlessWindow(windowID: UInt32) {
        var dependentChildren: [NanoSeamlessWindowController] = []
        lock.lock()
        seamlessWindows.removeValue(forKey: windowID)
        videoTargets.removeValue(forKey: windowID)
        let wasPrimary = !autoSpawnedIDs.remove(windowID).nbBool
        if wasPrimary {
            // Also close any floating popovers or auto-spawned child windows anchored to this primary window
            let depIDs = seamlessWindows.values
                .filter { autoSpawnedIDs.contains($0.windowID) && $0.parentWindowID == windowID }
                .map(\.windowID)
            for did in depIDs {
                autoSpawnedIDs.remove(did)
                videoTargets.removeValue(forKey: did)
                if let dwc = seamlessWindows.removeValue(forKey: did) {
                    dependentChildren.append(dwc)
                }
            }
        }
        let c = rawClient
        lock.unlock()

        for dwc in dependentChildren {
            dwc.closeProgrammatically()
        }

        guard let c else { return }
        let bytes = NanoWireCodec.encodeUInt32(windowID)
        bytes.withUnsafeBufferPointer { buf in
            _ = nw_client_send_ctrl(c, UInt8(NW_MSG_UNSUBSCRIBE_WIN.rawValue), buf.baseAddress, 4)
        }
    }

    private func sendCloseRemoteWindow(windowID: UInt32) {
        let cmdAndCloseFlag = UInt32(truncatingIfNeeded: CGEventFlags.maskCommand.rawValue) | 0x0100_0000
        sendKey(windowID: windowID, kind: NW_KEY_DOWN, keycode: 13 /* W */, mods: cmdAndCloseFlag, chars: "w")
        sendKey(windowID: windowID, kind: NW_KEY_UP, keycode: 13 /* W */, mods: cmdAndCloseFlag, chars: nil)
    }

    func requestKeyframe(windowID: UInt32) {
        lock.lock()
        let c = rawClient
        lock.unlock()
        guard let c else { return }
        let bytes = NanoWireCodec.encodeUInt32(windowID)
        bytes.withUnsafeBufferPointer { buf in
            _ = nw_client_send_ctrl(c, UInt8(NW_MSG_REQ_KEYFRAME.rawValue), buf.baseAddress, 4)
        }
    }

    func pushLocalClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        let bytes = Array(text.utf8.prefix(65536))
        lock.lock()
        let c = rawClient
        lock.unlock()
        guard let c else { return }
        bytes.withUnsafeBufferPointer { buf in
            _ = nw_client_send_ctrl(c, UInt8(NW_MSG_CLIPBOARD_UTF8.rawValue), buf.baseAddress, UInt32(bytes.count))
        }
    }

    private func sendMouse(
        windowID: UInt32,
        kind: nw_mouse_kind_t,
        button: UInt8,
        clicks: UInt8,
        normX: UInt16,
        normY: UInt16,
        sdx: Int16,
        sdy: Int16,
        mods: UInt32
    ) {
        lock.lock()
        let c = rawClient
        lock.unlock()
        guard let c else { return }

        var msg = nw_mouse_msg_t(
            window_id: windowID.bigEndian,
            kind: UInt8(kind.rawValue),
            button: button,
            click_count: clicks,
            reserved: 0,
            norm_x: normX.bigEndian,
            norm_y: normY.bigEndian,
            scroll_dx: sdx.bigEndian,
            scroll_dy: sdy.bigEndian,
            modifiers: mods.bigEndian
        )
        withUnsafeBytes(of: &msg) { rawBuf in
            _ = nw_client_send_ctrl(c, UInt8(NW_MSG_INPUT_MOUSE.rawValue), rawBuf.bindMemory(to: UInt8.self).baseAddress, UInt32(rawBuf.count))
        }
    }

    private func sendKey(windowID: UInt32, kind: nw_key_kind_t, keycode: UInt16, mods: UInt32, chars: String?) {
        lock.lock()
        let c = rawClient
        lock.unlock()
        guard let c else { return }

        var msg = nw_key_msg_t()
        msg.window_id = windowID.bigEndian
        msg.kind = UInt8(kind.rawValue)
        msg.keycode = keycode.bigEndian
        msg.modifiers = mods.bigEndian

        if let chars, !chars.isEmpty {
            let utf8 = Array(chars.utf8.prefix(32))
            msg.utf8_len = UInt8(utf8.count)
            withUnsafeMutablePointer(to: &msg.utf8) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: 32) { dst in
                    for (i, b) in utf8.enumerated() {
                        dst[i] = b
                    }
                }
            }
        }

        withUnsafeBytes(of: &msg) { rawBuf in
            _ = nw_client_send_ctrl(c, UInt8(NW_MSG_INPUT_KEY.rawValue), rawBuf.bindMemory(to: UInt8.self).baseAddress, UInt32(rawBuf.count))
        }
    }

    private func handleVideoFrame(windowID: UInt32, codec: UInt8, flags: UInt8, logicalW: UInt16, logicalH: UInt16, data: Data) {
        lock.lock()
        guard var target = videoTargets[windowID] else {
            lock.unlock()
            return
        }
        let sizeChanged = (target.lastW != logicalW || target.lastH != logicalH)
        if sizeChanged {
            target.lastW = logicalW
            target.lastH = logicalH
            videoTargets[windowID] = target
        }
        let wc = sizeChanged ? seamlessWindows[windowID] : nil
        lock.unlock()

        target.view.enqueueFrame(codec: codec, flags: flags, annexB: data)

        if let wc {
            DispatchQueue.main.async { [weak self] in
                wc.syncRemoteGeometry(width: logicalW, height: logicalH) { [weak self] pid in
                    guard let self else { return nil }
                    return self.lock.withLock { self.seamlessWindows[pid] }
                }
            }
        }
    }

    private func handleControl(msgType: UInt8, payload: UnsafePointer<UInt8>?, len: Int) {
        switch UInt32(msgType) {
        case NW_MSG_WINDOW_LIST.rawValue:
            guard let payload else { return }
            let list = NanoWireCodec.decodeWindowList(payload, len: len)
            onWindowsUpdated?(list)

        case NW_MSG_WIN_TOPOLOGY.rawValue:
            let items: [NanoTopologyWindow] = {
                guard let payload, len >= 2 else { return [] }
                return NanoWireCodec.decodeTopology(payload, len: len)
            }()
            DispatchQueue.main.async { [weak self] in
                self?.applyTopology(items)
            }

        case NW_MSG_WIN_CLOSED.rawValue:
            guard let payload, let wid = NanoWireCodec.decodeUInt32(payload, len: len) else { return }
            lock.lock()
            let wc = seamlessWindows.removeValue(forKey: wid)
            videoTargets.removeValue(forKey: wid)
            autoSpawnedIDs.remove(wid)
            lock.unlock()
            if let wc {
                DispatchQueue.main.async {
                    wc.closeProgrammatically()
                }
            }

        case NW_MSG_CLIPBOARD_UTF8.rawValue:
            guard let payload, len > 0 else { return }
            let text = String(decoding: UnsafeBufferPointer(start: payload, count: len), as: UTF8.self)
            DispatchQueue.main.async {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }

        default:
            break
        }
    }

    private func handleState(connected: Bool, reason: String) {
        if connected {
            // Initial connected notification is emitted cleanly at the end of connect() once rawClient is stored!
            return
        }
        var openWins: [NanoSeamlessWindowController] = []
        lock.lock()
        let droppedPtr = rawClient
        rawClient = nil
        isConnectingFlag = false
        videoTargets.removeAll()
        autoSpawnedIDs.removeAll()
        openWins = Array(seamlessWindows.values)
        seamlessWindows.removeAll()
        lock.unlock()

        // Reclaim C client allocation on unexpected server/network drop (run off tcp_thread so pthread_join doesn't self-join!)
        if let droppedPtr {
            DispatchQueue.global(qos: .utility).async {
                nw_client_destroy(droppedPtr)
            }
        }
        if !openWins.isEmpty {
            DispatchQueue.main.async {
                for wc in openWins {
                    wc.closeProgrammatically()
                }
            }
        }
        onConnectionState?(false, reason)
    }
}

private extension Optional {
    var nbBool: Bool { self != nil }
}
