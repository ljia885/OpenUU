import AppKit
import ApplicationServices
import CNanoWire
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
@preconcurrency import ScreenCaptureKit
import VideoToolbox

// MARK: - Exact AXWindow Lookup & Foreground Activation (macOS 14+ Background-Safe)

private enum NanoWindowRaiser {
    private typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<UInt32>) -> Int32
    private typealias SetFrontProcessWithOptionsFn = @convention(c) (UnsafePointer<UInt32>, UInt32, UInt32) -> Int32

    private static let getWindowFn: GetWindowFn? = {
        guard let h = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY),
              let sym = dlsym(h, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(sym, to: GetWindowFn.self)
    }()

    private static let frontProcessFns: (getPSN: GetProcessForPIDFn, setFront: SetFrontProcessWithOptionsFn)? = {
        guard let appSvc = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY),
              let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let s1 = dlsym(appSvc, "GetProcessForPID"),
              let s2 = dlsym(sl, "_SLPSSetFrontProcessWithOptions") else { return nil }
        return (
            unsafeBitCast(s1, to: GetProcessForPIDFn.self),
            unsafeBitCast(s2, to: SetFrontProcessWithOptionsFn.self)
        )
    }()

    static func axWindowID(of element: AXUIElement) -> CGWindowID? {
        guard let fn = getWindowFn else { return nil }
        var wid: CGWindowID = 0
        return fn(element, &wid) == .success && wid != 0 ? wid : nil
    }

    static func axFrame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &pt)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    static func findAXWindow(pid: pid_t, windowID: CGWindowID, targetFrame: CGRect) -> AXUIElement? {
        let appAX = AXUIElementCreateApplication(pid)
        var list: [AXUIElement] = []
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &ref) == .success,
           let wins = ref as? [AXUIElement] {
            list.append(contentsOf: wins)
        }
        for attr in [kAXFocusedWindowAttribute as CFString, kAXMainWindowAttribute as CFString] {
            var wref: CFTypeRef?
            if AXUIElementCopyAttributeValue(appAX, attr, &wref) == .success,
               let raw = wref, CFGetTypeID(raw) == AXUIElementGetTypeID() {
                let el = raw as! AXUIElement
                if !list.contains(where: { CFEqual($0, el) }) {
                    list.append(el)
                }
            }
        }
        if let exact = list.first(where: { axWindowID(of: $0) == windowID }) {
            return exact
        }
        return list.first { el in
            guard let f = axFrame(of: el) else { return false }
            return abs(f.minX - targetFrame.minX) < 4 &&
                abs(f.minY - targetFrame.minY) < 4 &&
                abs(f.width - targetFrame.width) < 4 &&
                abs(f.height - targetFrame.height) < 4
        }
    }

    static func isStandardOrDialogWindow(pid: pid_t, windowID: CGWindowID, targetFrame: CGRect) -> Bool {
        guard AXIsProcessTrusted(),
              let axWin = findAXWindow(pid: pid, windowID: windowID, targetFrame: targetFrame) else {
            return false
        }
        var subRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axWin, kAXSubroleAttribute as CFString, &subRef) == .success,
           let sub = subRef as? String {
            if sub == (kAXStandardWindowSubrole as String) ||
                sub == (kAXDialogSubrole as String) ||
                sub == (kAXSystemDialogSubrole as String) {
                return true
            }
            if sub == "AXUnknown" || sub == (kAXFloatingWindowSubrole as String) {
                return false
            }
        }
        var closeRef: CFTypeRef?
        return AXUIElementCopyAttributeValue(axWin, kAXCloseButtonAttribute as CFString, &closeRef) == .success && closeRef != nil
    }

    @discardableResult
    static func pressCloseButton(pid: pid_t, windowID: CGWindowID, targetFrame: CGRect) -> Bool {
        guard AXIsProcessTrusted(),
              let axWin = findAXWindow(pid: pid, windowID: windowID, targetFrame: targetFrame) else {
            return false
        }
        var closeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWin, kAXCloseButtonAttribute as CFString, &closeRef) == .success,
              let raw = closeRef,
              CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return false
        }
        return AXUIElementPerformAction(raw as! AXUIElement, kAXPressAction as CFString) == .success
    }

    /// Returns the topmost visible window at `point` in WindowServer front-to-back Z-order.
    static func topmostWindow(at point: CGPoint) -> (windowID: CGWindowID, pid: pid_t, layer: Int)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer >= 0 && layer <= 105 else { continue }
            if layer >= 20, let owner = info[kCGWindowOwnerName as String] as? String {
                if owner == "Notification Center" || owner == "Window Server" || owner == "Control Center" {
                    continue
                }
                if owner == "Dock",
                   let dict = info[kCGWindowBounds as String] as? NSDictionary,
                   let b = CGRect(dictionaryRepresentation: dict),
                   b.width >= 500 && b.height >= 400 {
                    continue
                }
            }
            if let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0.01 {
                continue
            }
            guard let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict),
                  bounds.contains(point) else { continue }
            let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
            let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            if wid != 0 && pid != 0 {
                return (wid, pid_t(pid), layer)
            }
        }
        return nil
    }

    static func forceActivateProcess(_ pid: pid_t, windowID: CGWindowID) {
        let appAX = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appAX, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if let fns = frontProcessFns {
            var psn: [UInt32] = [0, 0]
            let ok = psn.withUnsafeMutableBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return fns.getPSN(pid, base) == 0 && (buf[0] != 0 || buf[1] != 0)
            }
            if ok {
                psn.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        // 0x200 == kCPSUserGenerated: bypasses macOS 14+ cooperative activation block when Host runs in background
                        _ = fns.setFront(base, windowID, 0x200)
                    }
                }
            }
        }
        NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
    }

    /// Raises `windowID` to the very top of WindowServer Z-order and waits up to ~60ms until it is no longer occluded.
    /// For floating popovers/context menus (`layer > 0` without a standard AX window), preserves the open menu without raising a layer-0 parent over it!
    static func ensureFrontAndUnoccluded(pid: pid_t, windowID: CGWindowID, frame: CGRect, layer: Int = 0, clickPoint: CGPoint?) {
        let isActive = NSRunningApplication(processIdentifier: pid)?.isActive ?? false
        if layer > 25 {
            if !isActive {
                forceActivateProcess(pid, windowID: windowID)
                usleep(30_000)
            }
            return
        }
        if let pt = clickPoint, let top = topmostWindow(at: pt) {
            // If a popup menu / popover belonging to the target app is already on top at `pt`, keep it open!
            if top.pid == pid && top.layer > 0 {
                if !isActive {
                    forceActivateProcess(pid, windowID: top.windowID)
                    usleep(35_000)
                }
                return
            }
            // Already active and exact target window is topmost at clickPoint -> 0ms fast path!
            if isActive && top.windowID == windowID {
                return
            }
        }

        if layer > 0 {
            // Floating layer (1..25): only call kAXRaiseAction if it is a genuine AX window (e.g. pinned preview/dialog), never for custom popovers!
            if !isActive {
                forceActivateProcess(pid, windowID: windowID)
            }
            if let axWin = findAXWindow(pid: pid, windowID: windowID, targetFrame: frame),
               isStandardOrDialogWindow(pid: pid, windowID: windowID, targetFrame: frame) {
                AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(axWin, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
                usleep(20_000)
            } else if !isActive {
                usleep(25_000)
            }
            return
        }

        forceActivateProcess(pid, windowID: windowID)
        if let axWin = findAXWindow(pid: pid, windowID: windowID, targetFrame: frame) {
            AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(axWin, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
        }

        // Wait up to 60ms (5 x 12ms) for WindowServer to commit the new Z-order before hit-testing the click!
        if let pt = clickPoint {
            for _ in 0..<5 {
                usleep(12_000)
                if let top = topmostWindow(at: pt), top.pid == pid {
                    break
                }
            }
        } else {
            usleep(25_000)
        }
    }
}

// MARK: - Target-Window Input Injector

final class NanoInputInjector: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ren.1kb.openuu.nano.input", qos: .userInteractive)
    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private var scrollRemX: Double = 0
    private var scrollRemY: Double = 0
    private var lastMousePt: CGPoint?
    private var savedLoopbackCursor: CGPoint?
    var onUserInteracted: (@Sendable (_ windowID: UInt32) -> Void)?

    static func checkAccessibility(prompt: Bool) -> Bool {
        if prompt {
            let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            return AXIsProcessTrustedWithOptions(opts)
        }
        return AXIsProcessTrusted()
    }

    static func checkScreenRecording(prompt: Bool) -> Bool {
        if CGPreflightScreenCaptureAccess() {
            return true
        }
        if prompt {
            return CGRequestScreenCaptureAccess()
        }
        return false
    }

    static func openPrivacySettings(screenRecording: Bool) {
        let anchor = screenRecording ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    func injectMouse(_ msg: nw_mouse_msg_t, isLoopback: Bool) {
        queue.async { [weak self] in
            self?.performMouse(msg, isLoopback: isLoopback)
        }
    }

    func injectKey(_ msg: nw_key_msg_t, isLoopback: Bool) {
        queue.async { [weak self] in
            self?.performKey(msg, isLoopback: isLoopback)
        }
    }

    private func resolveWindow(_ windowID: CGWindowID) -> (pid: pid_t, frame: CGRect, layer: Int)? {
        guard windowID != 0,
              let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let info = list.first,
              let dict = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: dict),
              rect.width > 1, rect.height > 1 else {
            return nil
        }
        let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
        let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
        return (pid_t(pid), rect, layer)
    }

    private func performMouse(_ msg: nw_mouse_msg_t, isLoopback: Bool) {
        guard AXIsProcessTrusted() else { return }
        let wid = CGWindowID(UInt32(bigEndian: msg.window_id))
        guard var target = resolveWindow(wid) else { return }

        let nx = min(max(CGFloat(UInt16(bigEndian: msg.norm_x)) / 65535.0, 0), 1)
        let ny = min(max(CGFloat(UInt16(bigEndian: msg.norm_y)) / 65535.0, 0), 1)
        var pt = CGPoint(
            x: target.frame.origin.x + nx * target.frame.width,
            y: target.frame.origin.y + ny * target.frame.height
        )

        let kind = nw_mouse_kind_t(UInt32(msg.kind))
        let flags = CGEventFlags(rawValue: UInt64(UInt32(bigEndian: msg.modifiers)))

        // On single-Mac 127.0.0.1 loopback, never hijack the user's physical cursor on passive hover!
        if isLoopback && kind == NW_MOUSE_MOVE {
            return
        }

        if kind == NW_MOUSE_SCROLL {
            scrollRemX += Double(Int16(bigEndian: msg.scroll_dx)) / 4.0
            scrollRemY += Double(Int16(bigEndian: msg.scroll_dy)) / 4.0
            let dx = Int32(scrollRemX.rounded(.towardZero))
            let dy = Int32(scrollRemY.rounded(.towardZero))
            guard dx != 0 || dy != 0 else { return }
            scrollRemX -= Double(dx)
            scrollRemY -= Double(dy)

            let savedCursor = isLoopback ? CGEvent(source: nil)?.location : nil
            NanoWindowRaiser.ensureFrontAndUnoccluded(pid: target.pid, windowID: wid, frame: target.frame, layer: target.layer, clickPoint: pt)
            CGWarpMouseCursorPosition(pt)
            CGAssociateMouseAndMouseCursorPosition(1)
            if let ev = CGEvent(
                scrollWheelEvent2Source: eventSource,
                units: .pixel,
                wheelCount: 2,
                wheel1: dy,
                wheel2: dx,
                wheel3: 0
            ) {
                ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                ev.location = pt
                ev.flags = flags
                ev.post(tap: .cghidEventTap)
            }
            if let savedCursor {
                CGWarpMouseCursorPosition(savedCursor)
            }
            return
        }

        let button: CGMouseButton = (msg.button == 1) ? .right : ((msg.button == 2) ? .center : .left)
        let evType: CGEventType
        switch kind {
        case NW_MOUSE_MOVE:
            evType = .mouseMoved
        case NW_MOUSE_DOWN:
            if isLoopback {
                savedLoopbackCursor = CGEvent(source: nil)?.location
            }
            // Raise exact target window to the front & wait until WindowServer commits Z-order!
            NanoWindowRaiser.ensureFrontAndUnoccluded(pid: target.pid, windowID: wid, frame: target.frame, layer: target.layer, clickPoint: pt)
            // Re-read live window bounds in case unminimizing/raising shifted origin
            if let refreshed = resolveWindow(wid) {
                target = refreshed
                pt = CGPoint(
                    x: target.frame.origin.x + nx * target.frame.width,
                    y: target.frame.origin.y + ny * target.frame.height
                )
            }
            CGWarpMouseCursorPosition(pt)
            CGAssociateMouseAndMouseCursorPosition(1)
            if let preMove = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: button) {
                preMove.flags = flags
                preMove.post(tap: .cghidEventTap)
            }
            usleep(6_000)
            evType = (button == .right) ? .rightMouseDown : ((button == .center) ? .otherMouseDown : .leftMouseDown)
        case NW_MOUSE_UP:
            evType = (button == .right) ? .rightMouseUp : ((button == .center) ? .otherMouseUp : .leftMouseUp)
        case NW_MOUSE_DRAG:
            evType = (button == .right) ? .rightMouseDragged : ((button == .center) ? .otherMouseDragged : .leftMouseDragged)
        default:
            return
        }

        CGWarpMouseCursorPosition(pt)
        CGAssociateMouseAndMouseCursorPosition(1)
        guard let ev = CGEvent(mouseEventSource: eventSource, mouseType: evType, mouseCursorPosition: pt, mouseButton: button) else {
            return
        }
        if kind == NW_MOUSE_DRAG, let prev = lastMousePt {
            ev.setIntegerValueField(.mouseEventDeltaX, value: Int64((pt.x - prev.x).rounded()))
            ev.setIntegerValueField(.mouseEventDeltaY, value: Int64((pt.y - prev.y).rounded()))
        }
        lastMousePt = pt
        ev.flags = flags
        let clicks = max(1, Int64(msg.click_count))
        ev.setIntegerValueField(.mouseEventClickState, value: clicks)
        ev.post(tap: .cghidEventTap)

        if kind == NW_MOUSE_DOWN || kind == NW_MOUSE_UP {
            onUserInteracted?(wid)
        }

        if kind == NW_MOUSE_UP, isLoopback {
            let restore = savedLoopbackCursor
            savedLoopbackCursor = nil
            usleep(18_000)
            if let restore {
                CGWarpMouseCursorPosition(restore)
            }
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    private func performKey(_ msg: nw_key_msg_t, isLoopback: Bool) {
        guard AXIsProcessTrusted() else { return }
        let wid = CGWindowID(UInt32(bigEndian: msg.window_id))
        let kind = nw_key_kind_t(UInt32(msg.kind))
        guard let target = resolveWindow(wid) else { return }

        let keycode = CGKeyCode(UInt16(bigEndian: msg.keycode))
        let rawMods = UInt32(bigEndian: msg.modifiers)
        let isExplicitCloseWindow = (rawMods & 0x0100_0000) != 0 && keycode == 13
        let flags = CGEventFlags(rawValue: UInt64(rawMods & ~0x0100_0000))

        if isExplicitCloseWindow {
            if kind == NW_KEY_DOWN {
                if NanoWindowRaiser.pressCloseButton(pid: target.pid, windowID: wid, targetFrame: target.frame) {
                    onUserInteracted?(wid)
                    return
                }
                NanoWindowRaiser.ensureFrontAndUnoccluded(pid: target.pid, windowID: wid, frame: target.frame, layer: target.layer, clickPoint: nil)
            } else if kind == NW_KEY_UP {
                onUserInteracted?(wid)
            }
        } else if !isLoopback && kind == NW_KEY_DOWN {
            NanoWindowRaiser.ensureFrontAndUnoccluded(pid: target.pid, windowID: wid, frame: target.frame, layer: target.layer, clickPoint: nil)
        }

        if kind == NW_KEY_FLAGS {
            if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: keycode, keyDown: true) {
                ev.type = .flagsChanged
                ev.flags = flags
                if isLoopback {
                    ev.postToPid(target.pid)
                } else {
                    ev.post(tap: .cghidEventTap)
                }
            }
            return
        }

        let isDown = (kind == NW_KEY_DOWN)
        guard let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: keycode, keyDown: isDown) else {
            return
        }
        ev.flags = flags

        let ulen = Int(min(msg.utf8_len, 32))
        let hasCmdOrCtrl = flags.contains(.maskCommand) || flags.contains(.maskControl)
        if isDown && ulen > 0 && !hasCmdOrCtrl {
            var utf8Copy = msg.utf8
            let str = withUnsafePointer(to: &utf8Copy) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: 32) { buf in
                    String(decoding: UnsafeBufferPointer(start: buf, count: ulen), as: UTF8.self)
                }
            }
            let utf16 = Array(str.utf16)
            if !utf16.isEmpty {
                ev.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            }
        }
        if isLoopback {
            ev.postToPid(target.pid)
        } else {
            ev.post(tap: .cghidEventTap)
        }
        if isDown {
            onUserInteracted?(wid)
        }
    }
}

// MARK: - Single-Window ScreenCaptureKit + VideoToolbox Streamer

final class NanoWindowStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let windowID: UInt32
    private let scWindow: SCWindow
    private let captureQueue = DispatchQueue(label: "ren.1kb.openuu.nano.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var compressionSession: VTCompressionSession?
    private var subscribers: Set<UInt32> = []
    private let lock = NSLock()

    private var useHEVC: Bool = true
    private var activeCodec: UInt8 = UInt8(NW_CODEC_HEVC)
    private var maxFPS: Int = 60
    private var bitrateBps: Int = 8_000_000
    private var logicalWidth: UInt16
    private var logicalHeight: UInt16
    private var pointScale: CGFloat = 2.0
    private var requestedStreamWidth: Int = 0
    private var requestedStreamHeight: Int = 0
    private var encodeWidth: Int = 0
    private var encodeHeight: Int = 0
    private var forceKeyframe: Bool = true

    private let onEncodedFrame: (_ subscribers: [UInt32], _ windowID: UInt32, _ codec: UInt8, _ flags: UInt8, _ logicalW: UInt16, _ logicalH: UInt16, _ annexB: Data) -> Void
    private let onStreamStopped: (_ windowID: UInt32) -> Void

    init(
        window: SCWindow,
        preferHEVC: Bool,
        maxFPS: Int,
        maxKbps: Int,
        onEncodedFrame: @escaping ([UInt32], UInt32, UInt8, UInt8, UInt16, UInt16, Data) -> Void,
        onStreamStopped: @escaping (UInt32) -> Void
    ) {
        self.windowID = window.windowID
        self.scWindow = window
        self.useHEVC = preferHEVC
        self.maxFPS = max(15, min(120, maxFPS))
        self.bitrateBps = max(1_000, min(40_000, maxKbps)) * 1_000
        self.logicalWidth = UInt16(max(32, min(8192, Int(window.frame.width.rounded()))))
        self.logicalHeight = UInt16(max(32, min(8192, Int(window.frame.height.rounded()))))
        self.onEncodedFrame = onEncodedFrame
        self.onStreamStopped = onStreamStopped
        super.init()
    }

    func addSubscriber(_ sid: UInt32) {
        lock.lock()
        subscribers.insert(sid)
        forceKeyframe = true
        lock.unlock()
    }

    @discardableResult
    func removeSubscriber(_ sid: UInt32) -> Bool {
        lock.lock()
        subscribers.remove(sid)
        let empty = subscribers.isEmpty
        lock.unlock()
        return empty
    }

    func requestKeyframe() {
        lock.lock()
        forceKeyframe = true
        lock.unlock()
    }

    func start() async throws {
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let scale = CGFloat(max(1.0, min(2.0, filter.pointPixelScale)))
        self.pointScale = scale

        let (encW, encH) = Self.computeEncodeSize(frameSize: scWindow.frame.size, scale: scale)
        self.encodeWidth = encW
        self.encodeHeight = encH
        self.requestedStreamWidth = encW
        self.requestedStreamHeight = encH

        try setupEncoder(width: Int32(encW), height: Int32(encH))

        let cfg = makeStreamConfiguration(width: encW, height: encH)
        let scStream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await scStream.startCapture()
        self.stream = scStream
    }

    private func makeStreamConfiguration(width: Int, height: Int) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(maxFPS))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        cfg.showsCursor = false
        cfg.queueDepth = 4
        cfg.scalesToFit = true
        cfg.captureResolution = .best
        cfg.ignoreShadowsSingleWindow = true
        cfg.ignoreGlobalClipSingleWindow = true
        cfg.shouldBeOpaque = true
        if #available(macOS 14.2, *) {
            cfg.includeChildWindows = false
        }
        return cfg
    }

    func stop() {
        let s = stream
        stream = nil
        if let s {
            Task { try? await s.stopCapture() }
        }
        teardownEncoder()
    }

    private static func computeEncodeSize(frameSize: CGSize, scale: CGFloat) -> (Int, Int) {
        var w = max(32.0, frameSize.width * scale)
        var h = max(32.0, frameSize.height * scale)
        let maxEdge: CGFloat = 2560.0
        let longest = max(w, h)
        if longest > maxEdge {
            let r = maxEdge / longest
            w *= r
            h *= r
        }
        return (max(32, Int(w.rounded()) & ~1), max(32, Int(h.rounded()) & ~1))
    }

    private func teardownEncoder() {
        if let cs = compressionSession {
            VTCompressionSessionInvalidate(cs)
            compressionSession = nil
        }
    }

    private func setupEncoder(width: Int32, height: Int32) throws {
        teardownEncoder()

        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]

        var session: VTCompressionSession?
        let wantedCodec: CMVideoCodecType = useHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: wantedCodec,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )

        if (status != noErr || session == nil) && useHEVC {
            useHEVC = false
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &session
            )
        }

        guard status == noErr, let cs = session else {
            throw NSError(domain: "NanoEncoder", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed (\(status))"])
        }

        activeCodec = useHEVC ? UInt8(NW_CODEC_HEVC) : UInt8(NW_CODEC_H264)
        VTSessionSetProperty(cs, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(cs, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        if !useHEVC {
            VTSessionSetProperty(cs, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }
        VTSessionSetProperty(cs, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateBps))
        let byteLimit = Int(Double(bitrateBps) / 8.0 * 1.5)
        VTSessionSetProperty(cs, key: kVTCompressionPropertyKey_DataRateLimits, value: [byteLimit, 1] as CFArray)
        VTSessionSetProperty(cs, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: maxFPS * 2))
        VTSessionSetProperty(cs, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2.0))
        VTCompressionSessionPrepareToEncodeFrames(cs)

        self.compressionSession = cs
        self.forceKeyframe = true
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        onStreamStopped(windowID)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawStatus = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        // Track live window resize cleanly and reconfigure SCStream output dimensions to prevent stretching/letterboxing
        if let rectDict = info[.contentRect] as? NSDictionary,
           let contentRect = CGRect(dictionaryRepresentation: rectDict),
           contentRect.width >= 32, contentRect.height >= 20 {
            let newLW = UInt16(max(32, min(8192, Int(contentRect.width.rounded()))))
            let newLH = UInt16(max(20, min(8192, Int(contentRect.height.rounded()))))
            if abs(Int(newLW) - Int(logicalWidth)) > 2 || abs(Int(newLH) - Int(logicalHeight)) > 2 {
                logicalWidth = newLW
                logicalHeight = newLH
                let (wantW, wantH) = Self.computeEncodeSize(frameSize: contentRect.size, scale: pointScale)
                if (wantW != requestedStreamWidth || wantH != requestedStreamHeight), let activeStream = self.stream {
                    requestedStreamWidth = wantW
                    requestedStreamHeight = wantH
                    let updatedCfg = makeStreamConfiguration(width: wantW, height: wantH)
                    Task { try? await activeStream.updateConfiguration(updatedCfg) }
                }
            }
        }

        let pbW = CVPixelBufferGetWidth(pixelBuffer)
        let pbH = CVPixelBufferGetHeight(pixelBuffer)
        if pbW != encodeWidth || pbH != encodeHeight {
            encodeWidth = pbW
            encodeHeight = pbH
            try? setupEncoder(width: Int32(pbW), height: Int32(pbH))
        }

        guard let cs = compressionSession else { return }

        lock.lock()
        let needIDR = forceKeyframe
        forceKeyframe = false
        let subs = Array(subscribers)
        lock.unlock()

        if subs.isEmpty { return }

        var frameProps: CFDictionary?
        if needIDR {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let codec = activeCodec
        let lw = logicalWidth
        let lh = logicalHeight
        let wid = windowID

        VTCompressionSessionEncodeFrame(
            cs,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] encStatus, _, encodedSB in
            guard let self, encStatus == noErr, let encodedSB else { return }
            guard let (annexB, isKeyframe) = Self.convertToAnnexB(sampleBuffer: encodedSB, isHEVC: codec == UInt8(NW_CODEC_HEVC)) else {
                return
            }
            let flags: UInt8 = isKeyframe ? UInt8(NW_FRAME_FLAG_KEYFRAME) : 0
            self.onEncodedFrame(subs, wid, codec, flags, lw, lh, annexB)
        }
    }

    private static func convertToAnnexB(sampleBuffer: CMSampleBuffer, isHEVC: Bool) -> (Data, Bool)? {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }

        var isKeyframe = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = arr.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var out = Data()

        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            if isHEVC {
                var count: Int = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for idx in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var size: Int = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                       let ptr, size > 0 {
                        out.append(contentsOf: startCode)
                        out.append(ptr, count: size)
                    }
                }
            } else {
                var count: Int = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for idx in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var size: Int = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                       let ptr, size > 0 {
                        out.append(contentsOf: startCode)
                        out.append(ptr, count: size)
                    }
                }
            }
        }

        var totalLen = 0
        var rawPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &rawPtr) == kCMBlockBufferNoErr,
              let rawPtr, totalLen > 4 else {
            return nil
        }

        out.reserveCapacity(out.count + totalLen + 16)
        let bytes = UnsafeRawPointer(rawPtr).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        while offset + 4 <= totalLen {
            let naluLen = (Int(bytes[offset]) << 24)
                | (Int(bytes[offset + 1]) << 16)
                | (Int(bytes[offset + 2]) << 8)
                | Int(bytes[offset + 3])
            offset += 4
            guard naluLen > 0, offset + naluLen <= totalLen else { break }
            out.append(contentsOf: startCode)
            out.append(bytes.advanced(by: offset), count: naluLen)
            offset += naluLen
        }

        return out.isEmpty ? nil : (out, isKeyframe)
    }
}

// MARK: - Host Coordinator

final class NanoHostService: @unchecked Sendable {
    private struct TrackedAppRoot {
        let rootWindowID: UInt32
        let bundleID: String
        let rootPID: pid_t
        let appName: String
        let preferHEVC: Bool
        let maxFPS: Int
        let maxKbps: Int
        var ignoredPreExistingIDs: Set<UInt32>
        var dismissedChildIDs: Set<UInt32>
        var autoManagedIDs: Set<UInt32>
    }

    private var rawHost: OpaquePointer?
    private let lock = NSLock()
    private var streamers: [UInt32: NanoWindowStreamer] = [:]
    private var creatingWindows: Set<UInt32> = []
    private var sessionSubs: [UInt32: Set<UInt32>] = [:]
    private var sessionRoots: [UInt32: [UInt32: TrackedAppRoot]] = [:]
    private var lastSentTopology: [UInt32: [NanoTopologyWindow]] = [:]
    private var lastInteractedWindowID: UInt32 = 0
    private var lastCGSignature: [Int] = []
    private var topologyPollTask: Task<Void, Never>?
    private var fastSyncTask: Task<Void, Never>?
    private var isSyncingTopology: Bool = false
    private var pendingForceSync: Bool = false

    private let injector = NanoInputInjector()
    var onPeersChanged: (@Sendable (Int, String) -> Void)?
    private var connectedPeers: [UInt32: String] = [:]

    init() {
        injector.onUserInteracted = { [weak self] wid in
            self?.noteWindowInteracted(wid)
        }
    }

    private func noteWindowInteracted(_ wid: UInt32) {
        let hasRoots: Bool = lock.withLock {
            if wid != 0 {
                lastInteractedWindowID = wid
            }
            return !sessionRoots.isEmpty
        }
        guard hasRoots else { return }
        scheduleFastPostInteractionSync()
    }

    private func scheduleFastPostInteractionSync() {
        lock.withLock {
            fastSyncTask?.cancel()
            fastSyncTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(45))
                guard !Task.isCancelled, let self else { return }
                await self.syncChildAndPopoverTopology(force: false)
                try? await Task.sleep(for: .milliseconds(135))
                guard !Task.isCancelled else { return }
                await self.syncChildAndPopoverTopology(force: false)
            }
        }
    }

    private func ensureTopologyPolling() {
        lock.withLock {
            guard !sessionRoots.isEmpty else {
                topologyPollTask?.cancel()
                topologyPollTask = nil
                fastSyncTask?.cancel()
                fastSyncTask = nil
                lastCGSignature.removeAll()
                return
            }
            guard topologyPollTask == nil else { return }
            topologyPollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(160))
                    guard !Task.isCancelled, let self else { break }
                    let stillHasRoots = self.lock.withLock { !self.sessionRoots.isEmpty }
                    if !stillHasRoots { break }
                    await self.syncChildAndPopoverTopology(force: false)
                }
            }
        }
    }

    private func isSessionLoopback(_ sessionID: UInt32) -> Bool {
        lock.lock()
        let peer = connectedPeers[sessionID] ?? ""
        lock.unlock()
        return peer == "127.0.0.1" || peer == "::1" || peer.hasPrefix("127.")
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return rawHost != nil
    }

    var listeningPort: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        guard let h = rawHost else { return 0 }
        return nw_host_port(h)
    }

    func start(port: UInt16, pin: String) -> Bool {
        stop()

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let ctrlCB: nw_host_ctrl_cb = { ctx, sid, mtype, payload, plen in
            guard let ctx else { return }
            let svc = Unmanaged<NanoHostService>.fromOpaque(ctx).takeUnretainedValue()
            svc.handleControl(sessionID: sid, msgType: mtype, payload: payload, len: Int(plen))
        }
        let sessCB: nw_host_session_cb = { ctx, sid, connected, peerAddr in
            guard let ctx else { return }
            let svc = Unmanaged<NanoHostService>.fromOpaque(ctx).takeUnretainedValue()
            let peer = peerAddr.map { String(cString: $0) } ?? "peer"
            svc.handleSession(sessionID: sid, connected: connected, peer: peer)
        }

        let created = pin.withCString { pinCStr in
            nw_host_create(port, pinCStr, ctrlCB, sessCB, selfPtr)
        }
        guard let created else { return false }

        lock.lock()
        rawHost = created
        lock.unlock()
        return true
    }

    func updatePIN(_ pin: String) {
        lock.lock()
        let h = rawHost
        lock.unlock()
        guard let h else { return }
        pin.withCString { nw_host_set_pin(h, $0) }
    }

    func stop() {
        lock.lock()
        topologyPollTask?.cancel()
        topologyPollTask = nil
        fastSyncTask?.cancel()
        fastSyncTask = nil
        let h = rawHost
        rawHost = nil
        let activeStreamers = Array(streamers.values)
        streamers.removeAll()
        creatingWindows.removeAll()
        sessionSubs.removeAll()
        sessionRoots.removeAll()
        lastSentTopology.removeAll()
        lastCGSignature.removeAll()
        connectedPeers.removeAll()
        lock.unlock()

        for s in activeStreamers {
            s.stop()
        }
        if let h {
            nw_host_destroy(h)
        }
    }

    private func handleSession(sessionID: UInt32, connected: Bool, peer: String) {
        var toStop: [NanoWindowStreamer] = []
        var peerCount = 0
        var summary = ""

        lock.lock()
        if connected {
            connectedPeers[sessionID] = peer
        } else {
            connectedPeers.removeValue(forKey: sessionID)
            sessionRoots.removeValue(forKey: sessionID)
            lastSentTopology.removeValue(forKey: sessionID)
            if let winIDs = sessionSubs.removeValue(forKey: sessionID) {
                for wid in winIDs {
                    if let st = streamers[wid], st.removeSubscriber(sessionID) {
                        streamers.removeValue(forKey: wid)
                        toStop.append(st)
                    }
                }
            }
        }
        peerCount = connectedPeers.count
        summary = connectedPeers.values.joined(separator: ", ")
        lock.unlock()

        ensureTopologyPolling()
        for st in toStop {
            st.stop()
        }
        onPeersChanged?(peerCount, summary)
    }

    private func handleControl(sessionID: UInt32, msgType: UInt8, payload: UnsafePointer<UInt8>?, len: Int) {
        switch UInt32(msgType) {
        case NW_MSG_LIST_WINDOWS.rawValue:
            Task { [weak self] in
                await self?.sendShareableWindows(to: sessionID)
            }

        case NW_MSG_SUBSCRIBE_WIN.rawValue:
            guard let payload, len >= MemoryLayout<nw_subscribe_req_t>.size else { return }
            var req = nw_subscribe_req_t()
            withUnsafeMutableBytes(of: &req) { dst in
                dst.copyBytes(from: UnsafeRawBufferPointer(start: payload, count: MemoryLayout<nw_subscribe_req_t>.size))
            }
            let wid = UInt32(bigEndian: req.window_id)
            let fps = Int(UInt16(bigEndian: req.max_fps))
            let kbps = Int(UInt16(bigEndian: req.max_kbps))
            let hevc = req.prefer_hevc != 0
            Task { [weak self] in
                await self?.subscribePrimaryWindow(sessionID: sessionID, windowID: wid, preferHEVC: hevc, maxFPS: fps, maxKbps: kbps)
            }

        case NW_MSG_UNSUBSCRIBE_WIN.rawValue:
            guard let payload, let wid = NanoWireCodec.decodeUInt32(payload, len: len) else { return }
            unsubscribeWindow(sessionID: sessionID, windowID: wid)

        case NW_MSG_REQ_KEYFRAME.rawValue:
            guard let payload, let wid = NanoWireCodec.decodeUInt32(payload, len: len) else { return }
            lock.lock()
            let st = streamers[wid]
            lock.unlock()
            st?.requestKeyframe()

        case NW_MSG_INPUT_MOUSE.rawValue:
            guard let payload, len >= MemoryLayout<nw_mouse_msg_t>.size else { return }
            var msg = nw_mouse_msg_t()
            withUnsafeMutableBytes(of: &msg) { dst in
                dst.copyBytes(from: UnsafeRawBufferPointer(start: payload, count: MemoryLayout<nw_mouse_msg_t>.size))
            }
            injector.injectMouse(msg, isLoopback: isSessionLoopback(sessionID))

        case NW_MSG_INPUT_KEY.rawValue:
            guard let payload, len >= MemoryLayout<nw_key_msg_t>.size else { return }
            var msg = nw_key_msg_t()
            withUnsafeMutableBytes(of: &msg) { dst in
                dst.copyBytes(from: UnsafeRawBufferPointer(start: payload, count: MemoryLayout<nw_key_msg_t>.size))
            }
            injector.injectKey(msg, isLoopback: isSessionLoopback(sessionID))
            // Bidirectional clipboard: if remote viewer pressed Cmd+C (8) or Cmd+X (7), push updated pasteboard back!
            let keycode = UInt16(bigEndian: msg.keycode)
            let mods = CGEventFlags(rawValue: UInt64(UInt32(bigEndian: msg.modifiers) & ~0x0100_0000))
            if msg.kind == UInt8(NW_KEY_DOWN.rawValue), mods.contains(.maskCommand), (keycode == 8 || keycode == 7) {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(75)) { [weak self] in
                    guard let self, let copied = NSPasteboard.general.string(forType: .string), !copied.isEmpty else { return }
                    self.sendClipboardBack(text: copied, to: sessionID)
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

    private static let excludedSystemBundles: Set<String> = [
        "com.apple.dock",
        "com.apple.WindowManager",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.apple.Spotlight",
        "com.apple.loginwindow",
        "com.apple.TextInputMenuAgent",
        "com.apple.Wallpaper"
    ]

    private static func matchesTrackedRoot(winPID: pid_t, winBundleID: String, root: TrackedAppRoot) -> Bool {
        if winPID == root.rootPID { return true }
        guard !winBundleID.isEmpty, !root.bundleID.isEmpty else { return false }
        if winBundleID.localizedCaseInsensitiveContains(".inputmethod.") { return false }
        if winBundleID == root.bundleID || winBundleID.hasPrefix(root.bundleID + ".") {
            return true
        }
        if root.bundleID == "com.tencent.xinWeChat" {
            let lower = winBundleID.lowercased()
            return lower.contains("wechatappex") || lower.contains("weixinappex") || lower.contains("wechatplayer") || lower.hasPrefix("com.tencent.weixin")
        }
        return false
    }

    private static func isNormalChildOrDialog(_ win: SCWindow) -> Bool {
        if win.windowLayer == 0 {
            return win.frame.width >= 150 && win.frame.height >= 100
        }
        if win.windowLayer > 0 && win.windowLayer <= 25 && win.frame.width >= 200 && win.frame.height >= 160 {
            if let pid = win.owningApplication?.processID,
               NanoWindowRaiser.isStandardOrDialogWindow(pid: pid, windowID: win.windowID, targetFrame: win.frame) {
                return true
            }
            if win.frame.width >= 500 && win.frame.height >= 420 {
                return true
            }
        }
        return false
    }

    private static func isFloatingPopoverOrMenu(_ win: SCWindow) -> Bool {
        guard win.windowLayer > 0 && win.windowLayer <= 105 else { return false }
        if isNormalChildOrDialog(win) { return false }
        if win.windowLayer >= 100 {
            // Native macOS context/popup menus (layer 101)
            return win.frame.width >= 42 && win.frame.height >= 22 && (win.frame.width >= 50 || win.frame.height >= 36)
        }
        // Custom app popovers / dropdowns / emoji panels (filters out tiny ~50x24 idle helper badges)
        return win.frame.width >= 80 && win.frame.height >= 44
    }

    private func sendClipboardBack(text: String, to sessionID: UInt32) {
        let bytes = Array(text.utf8.prefix(65536))
        lock.lock()
        let h = rawHost
        lock.unlock()
        guard let h else { return }
        bytes.withUnsafeBufferPointer { buf in
            _ = nw_host_send_ctrl(h, sessionID, UInt8(NW_MSG_CLIPBOARD_UTF8.rawValue), buf.baseAddress, UInt32(bytes.count))
        }
    }

    private func sendTopology(_ items: [NanoTopologyWindow], to sessionID: UInt32) {
        let shouldSend: OpaquePointer? = lock.withLock {
            guard connectedPeers[sessionID] != nil, let h = rawHost else { return nil }
            if lastSentTopology[sessionID] == items { return nil }
            lastSentTopology[sessionID] = items
            return h
        }
        guard let h = shouldSend else { return }
        let encoded = NanoWireCodec.encodeTopology(items)
        encoded.withUnsafeBytes { rawBuf in
            _ = nw_host_send_ctrl(h, sessionID, UInt8(NW_MSG_WIN_TOPOLOGY.rawValue), rawBuf.bindMemory(to: UInt8.self).baseAddress, UInt32(encoded.count))
        }
    }

    private func sendShareableWindows(to sessionID: UInt32) async {
        // Never invoke SCShareableContent unless preflight passes, otherwise macOS pops up a permission prompt unexpectedly!
        guard CGPreflightScreenCaptureAccess() else {
            let empty = NanoWireCodec.encodeWindowList([])
            let h = lock.withLock { rawHost }
            if let h {
                empty.withUnsafeBytes { rawBuf in
                    _ = nw_host_send_ctrl(h, sessionID, UInt8(NW_MSG_WINDOW_LIST.rawValue), rawBuf.bindMemory(to: UInt8.self).baseAddress, UInt32(empty.count))
                }
            }
            return
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let myPID = ProcessInfo.processInfo.processIdentifier
            let items: [NanoRemoteWindow] = content.windows.compactMap { win in
                guard let app = win.owningApplication, app.processID != myPID else { return nil }
                guard !Self.excludedSystemBundles.contains(app.bundleIdentifier) else { return nil }
                guard win.windowLayer == 0 else { return nil }
                guard win.frame.width >= 120, win.frame.height >= 80 else { return nil }
                let appName = app.applicationName.isEmpty ? app.bundleIdentifier : app.applicationName
                let title = (win.title?.isEmpty == false) ? win.title! : appName
                return NanoRemoteWindow(
                    windowID: win.windowID,
                    width: UInt16(min(8192, Int(win.frame.width.rounded()))),
                    height: UInt16(min(8192, Int(win.frame.height.rounded()))),
                    appName: appName,
                    title: title
                )
            }.sorted { a, b in
                let aWX = a.appName.localizedCaseInsensitiveContains("WeChat") || a.appName.contains("微信")
                let bWX = b.appName.localizedCaseInsensitiveContains("WeChat") || b.appName.contains("微信")
                if aWX != bWX { return aWX }
                return a.appName.localizedCaseInsensitiveCompare(b.appName) == .orderedAscending
            }

            let encoded = NanoWireCodec.encodeWindowList(items)
            let h = lock.withLock { rawHost }
            guard let h else { return }
            encoded.withUnsafeBytes { rawBuf in
                let base = rawBuf.bindMemory(to: UInt8.self).baseAddress
                _ = nw_host_send_ctrl(h, sessionID, UInt8(NW_MSG_WINDOW_LIST.rawValue), base, UInt32(encoded.count))
            }
        } catch {
            // Permission not granted yet: return empty window list cleanly so client doesn't hang
            let empty = NanoWireCodec.encodeWindowList([])
            let h = lock.withLock { rawHost }
            if let h {
                empty.withUnsafeBytes { rawBuf in
                    _ = nw_host_send_ctrl(h, sessionID, UInt8(NW_MSG_WINDOW_LIST.rawValue), rawBuf.bindMemory(to: UInt8.self).baseAddress, UInt32(empty.count))
                }
            }
        }
    }

    private func ensureStreamer(
        for targetWin: SCWindow,
        sessionID: UInt32,
        preferHEVC: Bool,
        maxFPS: Int,
        maxKbps: Int
    ) async -> Bool {
        let wid = targetWin.windowID
        let shouldCreate: Bool? = lock.withLock {
            guard connectedPeers[sessionID] != nil else { return nil }
            sessionSubs[sessionID, default: []].insert(wid)
            if let existing = streamers[wid] {
                existing.addSubscriber(sessionID)
                return false
            }
            if creatingWindows.contains(wid) {
                return false
            }
            creatingWindows.insert(wid)
            return true
        }
        guard let shouldCreate else { return false }
        if !shouldCreate { return true }

        let streamer = NanoWindowStreamer(
            window: targetWin,
            preferHEVC: preferHEVC,
            maxFPS: maxFPS,
            maxKbps: maxKbps,
            onEncodedFrame: { [weak self] subs, winID, codec, flags, lw, lh, annexB in
                self?.transmitVideo(to: subs, windowID: winID, codec: codec, flags: flags, logicalW: lw, logicalH: lh, annexB: annexB)
            },
            onStreamStopped: { [weak self] winID in
                self?.handleWindowStopped(windowID: winID)
            }
        )

        do {
            try await streamer.start()
            let kept: Bool = lock.withLock {
                creatingWindows.remove(wid)
                guard rawHost != nil else { return false }
                var activeSubCount = 0
                for (sid, wins) in sessionSubs where connectedPeers[sid] != nil && wins.contains(wid) {
                    streamer.addSubscriber(sid)
                    activeSubCount += 1
                }
                guard activeSubCount > 0 else { return false }
                streamers[wid] = streamer
                return true
            }
            if !kept {
                streamer.stop()
                return false
            }
            return true
        } catch {
            lock.withLock { _ = creatingWindows.remove(wid) }
            streamer.stop()
            return false
        }
    }

    private func subscribePrimaryWindow(sessionID: UInt32, windowID: UInt32, preferHEVC: Bool, maxFPS: Int, maxKbps: Int) async {
        guard CGPreflightScreenCaptureAccess(),
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let targetWin = content.windows.first(where: { $0.windowID == windowID }),
              let app = targetWin.owningApplication else {
            notifyWindowClosed(windowID: windowID, sessionID: sessionID)
            return
        }

        let appName = app.applicationName.isEmpty ? app.bundleIdentifier : app.applicationName
        let draftRoot = TrackedAppRoot(
            rootWindowID: windowID,
            bundleID: app.bundleIdentifier,
            rootPID: app.processID,
            appName: appName,
            preferHEVC: preferHEVC,
            maxFPS: maxFPS,
            maxKbps: maxKbps,
            ignoredPreExistingIDs: [],
            dismissedChildIDs: [],
            autoManagedIDs: []
        )

        // Ignore OTHER normal windows of this same app that were already open BEFORE the user picked `windowID`,
        // so only `windowID` + NEWLY opened child/dialog windows + active floating popovers/menus auto-follow!
        var preExisting: Set<UInt32> = []
        for w in content.windows where w.windowID != windowID {
            guard let wApp = w.owningApplication else { continue }
            if Self.matchesTrackedRoot(winPID: wApp.processID, winBundleID: wApp.bundleIdentifier, root: draftRoot),
               Self.isNormalChildOrDialog(w) {
                preExisting.insert(w.windowID)
            }
        }

        let ok = await ensureStreamer(for: targetWin, sessionID: sessionID, preferHEVC: preferHEVC, maxFPS: maxFPS, maxKbps: maxKbps)
        guard ok else {
            notifyWindowClosed(windowID: windowID, sessionID: sessionID)
            return
        }

        lock.withLock {
            guard connectedPeers[sessionID] != nil else { return }
            var entry = draftRoot
            entry.ignoredPreExistingIDs = preExisting
            if let old = sessionRoots[sessionID]?[windowID] {
                entry.autoManagedIDs = old.autoManagedIDs
            }
            sessionRoots[sessionID, default: [:]][windowID] = entry
        }
        ensureTopologyPolling()
        await syncChildAndPopoverTopology(force: true)
    }

    private func removeSubscriptionLocked(sessionID: UInt32, windowID: UInt32, toStop: inout [NanoWindowStreamer]) {
        sessionSubs[sessionID]?.remove(windowID)
        if let st = streamers[windowID], st.removeSubscriber(sessionID) {
            streamers.removeValue(forKey: windowID)
            toStop.append(st)
        }
    }

    private func unsubscribeWindow(sessionID: UInt32, windowID: UInt32) {
        var toStop: [NanoWindowStreamer] = []
        var needsTopologyUpdate = false

        lock.lock()
        removeSubscriptionLocked(sessionID: sessionID, windowID: windowID, toStop: &toStop)
        if let removedRoot = sessionRoots[sessionID]?.removeValue(forKey: windowID) {
            for childID in removedRoot.autoManagedIDs {
                removeSubscriptionLocked(sessionID: sessionID, windowID: childID, toStop: &toStop)
            }
            if sessionRoots[sessionID]?.isEmpty == true {
                sessionRoots.removeValue(forKey: sessionID)
            }
            needsTopologyUpdate = true
        } else if var roots = sessionRoots[sessionID] {
            for (rid, var root) in roots where root.autoManagedIDs.contains(windowID) {
                root.autoManagedIDs.remove(windowID)
                root.dismissedChildIDs.insert(windowID)
                roots[rid] = root
                needsTopologyUpdate = true
            }
            sessionRoots[sessionID] = roots
        }
        lock.unlock()

        for st in toStop {
            st.stop()
        }
        ensureTopologyPolling()
        if needsTopologyUpdate {
            Task { [weak self] in
                await self?.syncChildAndPopoverTopology(force: true)
            }
        }
    }

    private func snapshotInterestingCGSignature() -> (signature: [Int], alphaByID: [UInt32: Double], zOrderRank: [UInt32: Int]) {
        let (trackedPIDs, trackedBundles): (Set<pid_t>, Set<String>) = lock.withLock {
            var pids: Set<pid_t> = []
            var bids: Set<String> = []
            for roots in sessionRoots.values {
                for r in roots.values {
                    pids.insert(r.rootPID)
                    if !r.bundleID.isEmpty { bids.insert(r.bundleID) }
                }
            }
            return (pids, bids)
        }
        guard !trackedPIDs.isEmpty || !trackedBundles.isEmpty,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return ([], [:], [:])
        }

        // Map running helper processes (e.g. WeChatAppEx) once from NSWorkspace
        var matchingPIDs = trackedPIDs
        if !trackedBundles.isEmpty {
            for app in NSWorkspace.shared.runningApplications {
                guard let bid = app.bundleIdentifier, !bid.isEmpty else { continue }
                if trackedBundles.contains(bid) ||
                    trackedBundles.contains(where: { bid.hasPrefix($0 + ".") }) ||
                    (trackedBundles.contains("com.tencent.xinWeChat") && (bid.localizedCaseInsensitiveContains("wechatappex") || bid.localizedCaseInsensitiveContains("weixin"))) {
                    matchingPIDs.insert(app.processIdentifier)
                }
            }
        }

        var sig: [Int] = []
        var alphaByID: [UInt32: Double] = [:]
        var zRank: [UInt32: Int] = [:]

        for (idx, info) in list.enumerated() {
            let pid = pid_t((info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0)
            guard matchingPIDs.contains(pid) else { continue }
            let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
            guard wid != 0 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            alphaByID[wid] = alpha
            guard alpha > 0.01 else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer >= 0 && layer <= 105 else { continue }
            if layer <= 25 {
                zRank[wid] = idx
            }
            guard let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict),
                  rect.width >= 36, rect.height >= 20 else {
                continue
            }
            sig.append(Int(wid))
            sig.append(layer)
            sig.append(Int(rect.origin.x.rounded()))
            sig.append(Int(rect.origin.y.rounded()))
            sig.append(Int(rect.width.rounded()))
            sig.append(Int(rect.height.rounded()))
        }
        return (sig, alphaByID, zRank)
    }

    private func syncChildAndPopoverTopology(force: Bool) async {
        guard CGPreflightScreenCaptureAccess() else { return }

        let shouldRun: Bool = lock.withLock {
            if sessionRoots.isEmpty {
                // Ensure any sessions that just cleared their last root receive an empty topology if needed
                return force
            }
            if isSyncingTopology {
                if force { pendingForceSync = true }
                return false
            }
            isSyncingTopology = true
            return true
        }
        guard shouldRun else { return }
        defer {
            let rerunForce: Bool = lock.withLock {
                isSyncingTopology = false
                let f = pendingForceSync
                pendingForceSync = false
                return f
            }
            if rerunForce {
                Task { [weak self] in
                    await self?.syncChildAndPopoverTopology(force: true)
                }
            }
        }

        let cgSnap = snapshotInterestingCGSignature()
        let unchanged: Bool = lock.withLock {
            if !force && cgSnap.signature == lastCGSignature {
                return true
            }
            lastCGSignature = cgSnap.signature
            return false
        }
        if unchanged { return }

        let rootsSnapshot: [UInt32: [UInt32: TrackedAppRoot]] = lock.withLock { sessionRoots }
        if rootsSnapshot.isEmpty {
            let activeSessions = lock.withLock { Array(connectedPeers.keys) }
            for sid in activeSessions {
                sendTopology([], to: sid)
            }
            return
        }

        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else {
            return
        }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let scWinByID: [UInt32: SCWindow] = Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })
        let recentInteracted = lock.withLock { lastInteractedWindowID }

        struct StreamStartJob {
            let sessionID: UInt32
            let window: SCWindow
            let preferHEVC: Bool
            let maxFPS: Int
            let maxKbps: Int
        }
        var startJobs: [StreamStartJob] = []
        var streamersToStop: [NanoWindowStreamer] = []

        for (sessionID, rootsMap) in rootsSnapshot {
            var sessionTopology: [NanoTopologyWindow] = []
            var claimedForSession: Set<UInt32> = Set(rootsMap.keys)

            for (rootID, var root) in rootsMap.sorted(by: { $0.key < $1.key }) {
                // Prune closed windows from ignoredPreExistingIDs and dismissedChildIDs so reopened singletons work
                root.ignoredPreExistingIDs = root.ignoredPreExistingIDs.filter { scWinByID[$0] != nil }
                root.dismissedChildIDs = root.dismissedChildIDs.filter { scWinByID[$0] != nil }

                let rootFrame = scWinByID[rootID]?.frame ?? .zero
                var normalCandidates: [SCWindow] = []
                if let rw = scWinByID[rootID] {
                    normalCandidates.append(rw)
                }

                var childNormals: [SCWindow] = []
                var popovers: [SCWindow] = []

                for win in content.windows {
                    let wid = win.windowID
                    guard !claimedForSession.contains(wid) else { continue }
                    guard !root.ignoredPreExistingIDs.contains(wid), !root.dismissedChildIDs.contains(wid) else { continue }
                    guard let wApp = win.owningApplication, wApp.processID != myPID else { continue }
                    guard !Self.excludedSystemBundles.contains(wApp.bundleIdentifier) else { continue }
                    if let alpha = cgSnap.alphaByID[wid], alpha <= 0.01 { continue }
                    guard Self.matchesTrackedRoot(winPID: wApp.processID, winBundleID: wApp.bundleIdentifier, root: root) else {
                        continue
                    }

                    if Self.isNormalChildOrDialog(win) {
                        claimedForSession.insert(wid)
                        childNormals.append(win)
                        normalCandidates.append(win)
                    } else if Self.isFloatingPopoverOrMenu(win) {
                        claimedForSession.insert(wid)
                        popovers.append(win)
                    }
                }

                var desiredAutoIDs: Set<UInt32> = []

                for cwin in childNormals {
                    desiredAutoIDs.insert(cwin.windowID)
                    let rx = Self.clampInt16(cwin.frame.minX - rootFrame.minX)
                    let ry = Self.clampInt16(cwin.frame.minY - rootFrame.minY)
                    let appName = (cwin.owningApplication?.applicationName.isEmpty == false)
                        ? cwin.owningApplication!.applicationName
                        : root.appName
                    let rawTitle = (cwin.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
                    let title = rawTitle.isEmpty ? appName : rawTitle
                    sessionTopology.append(
                        NanoTopologyWindow(
                            windowID: cwin.windowID,
                            parentWindowID: rootID,
                            kind: .childNormal,
                            relX: rx,
                            relY: ry,
                            width: UInt16(max(32, min(8192, Int(cwin.frame.width.rounded())))),
                            height: UInt16(max(32, min(8192, Int(cwin.frame.height.rounded())))),
                            appName: appName,
                            title: title
                        )
                    )
                }

                for pwin in popovers {
                    desiredAutoIDs.insert(pwin.windowID)
                    let anchor = Self.resolvePopoverAnchor(
                        popover: pwin,
                        candidates: normalCandidates,
                        fallbackID: rootID,
                        fallbackFrame: rootFrame,
                        recentInteractedID: recentInteracted,
                        zRank: cgSnap.zOrderRank
                    )
                    // Secondary small hover preview above a larger active non-menu popover (e.g. sticker hover preview)
                    let isSecondaryPreview = pwin.windowLayer < 100 &&
                        pwin.frame.width <= 220 && pwin.frame.height <= 220 &&
                        popovers.contains(where: { other in
                            other.windowID != pwin.windowID &&
                            other.windowLayer < 100 &&
                            (other.frame.width * other.frame.height) > (pwin.frame.width * pwin.frame.height) * 1.6 &&
                            other.frame.insetBy(dx: -60, dy: -60).intersects(pwin.frame)
                        })

                    let rx = Self.clampInt16(pwin.frame.minX - anchor.frame.minX)
                    let ry = Self.clampInt16(pwin.frame.minY - anchor.frame.minY)
                    sessionTopology.append(
                        NanoTopologyWindow(
                            windowID: pwin.windowID,
                            parentWindowID: anchor.id,
                            kind: isSecondaryPreview ? .overlayPreview : .floatingPopover,
                            relX: rx,
                            relY: ry,
                            width: UInt16(max(32, min(8192, Int(pwin.frame.width.rounded())))),
                            height: UInt16(max(20, min(8192, Int(pwin.frame.height.rounded())))),
                            appName: root.appName,
                            title: pwin.title ?? ""
                        )
                    )
                }

                let addedIDs = desiredAutoIDs.subtracting(root.autoManagedIDs)
                let removedIDs = root.autoManagedIDs.subtracting(desiredAutoIDs)
                root.autoManagedIDs = desiredAutoIDs

                lock.withLock {
                    if sessionRoots[sessionID]?[rootID] != nil {
                        sessionRoots[sessionID]?[rootID] = root
                    }
                    for rwid in removedIDs {
                        removeSubscriptionLocked(sessionID: sessionID, windowID: rwid, toStop: &streamersToStop)
                    }
                }

                for awid in addedIDs {
                    if let sw = scWinByID[awid] {
                        startJobs.append(
                            StreamStartJob(
                                sessionID: sessionID,
                                window: sw,
                                preferHEVC: root.preferHEVC,
                                maxFPS: root.maxFPS,
                                maxKbps: root.maxKbps
                            )
                        )
                    }
                }
            }

            sessionTopology.sort { $0.windowID < $1.windowID }
            // Send topology over TCP FIRST so Client registers video surface BEFORE first UDP IDR frame arrives!
            sendTopology(sessionTopology, to: sessionID)
        }

        for st in streamersToStop {
            st.stop()
        }
        for job in startJobs {
            _ = await ensureStreamer(
                for: job.window,
                sessionID: job.sessionID,
                preferHEVC: job.preferHEVC,
                maxFPS: job.maxFPS,
                maxKbps: job.maxKbps
            )
        }
    }

    private static func clampInt16(_ val: CGFloat) -> Int16 {
        let r = Int(val.rounded())
        return Int16(max(Int(Int16.min), min(Int(Int16.max), r)))
    }

    private static func resolvePopoverAnchor(
        popover: SCWindow,
        candidates: [SCWindow],
        fallbackID: UInt32,
        fallbackFrame: CGRect,
        recentInteractedID: UInt32,
        zRank: [UInt32: Int]
    ) -> (id: UInt32, frame: CGRect) {
        guard !candidates.isEmpty else { return (fallbackID, fallbackFrame) }
        let popOrigin = popover.frame.origin
        let popCenter = CGPoint(x: popover.frame.midX, y: popover.frame.midY)

        if recentInteractedID != 0,
           let hit = candidates.first(where: { $0.windowID == recentInteractedID }) {
            let expanded = hit.frame.insetBy(dx: -140, dy: -140)
            if expanded.contains(popOrigin) || expanded.contains(popCenter) {
                return (hit.windowID, hit.frame)
            }
        }

        let byZ = candidates.sorted { (zRank[$0.windowID] ?? Int.max) < (zRank[$1.windowID] ?? Int.max) }
        if let containing = byZ.first(where: {
            let expanded = $0.frame.insetBy(dx: -80, dy: -80)
            return expanded.contains(popOrigin) || expanded.contains(popCenter)
        }) {
            return (containing.windowID, containing.frame)
        }

        let first = byZ[0]
        return (first.windowID, first.frame)
    }

    private func handleWindowStopped(windowID: UInt32) {
        var wasRootForAnySession = false
        lock.lock()
        let st = streamers.removeValue(forKey: windowID)
        for (sid, var roots) in sessionRoots {
            if let removedRoot = roots.removeValue(forKey: windowID) {
                wasRootForAnySession = true
                var extraStop: [NanoWindowStreamer] = []
                for cid in removedRoot.autoManagedIDs {
                    removeSubscriptionLocked(sessionID: sid, windowID: cid, toStop: &extraStop)
                }
                for es in extraStop { es.stop() }
                if roots.isEmpty {
                    sessionRoots.removeValue(forKey: sid)
                } else {
                    sessionRoots[sid] = roots
                }
            }
        }
        lock.unlock()
        st?.stop()
        notifyWindowClosed(windowID: windowID, sessionID: 0)
        ensureTopologyPolling()
        if wasRootForAnySession {
            Task { [weak self] in
                await self?.syncChildAndPopoverTopology(force: true)
            }
        } else {
            Task { [weak self] in
                await self?.syncChildAndPopoverTopology(force: false)
            }
        }
    }

    private func notifyWindowClosed(windowID: UInt32, sessionID: UInt32) {
        let bytes = NanoWireCodec.encodeUInt32(windowID)
        lock.lock()
        let h = rawHost
        lock.unlock()
        guard let h else { return }
        bytes.withUnsafeBufferPointer { buf in
            _ = nw_host_send_ctrl(h, sessionID, UInt8(NW_MSG_WIN_CLOSED.rawValue), buf.baseAddress, 4)
        }
    }

    private func transmitVideo(
        to subs: [UInt32],
        windowID: UInt32,
        codec: UInt8,
        flags: UInt8,
        logicalW: UInt16,
        logicalH: UInt16,
        annexB: Data
    ) {
        lock.lock()
        let h = rawHost
        lock.unlock()
        guard let h else { return }

        annexB.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            for sid in subs {
                _ = nw_host_send_video(h, sid, windowID, codec, flags, logicalW, logicalH, ptr, UInt32(annexB.count))
            }
        }
    }
}
