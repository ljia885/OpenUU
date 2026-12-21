import AppKit
import CNanoWire
import Foundation
import Network

// MARK: - CLI Self-Test Mode (Zero-GUI automated verification of CNanoWire TCP+UDP+HMAC+Fragmentation)

private func runNanoSelfTest() -> Int32 {
    print("[OpenUU Nano] Running end-to-end CNanoWire loopback self-test...")
    let ips = NanoWireCodec.discoverLocalIPs()
    for ep in ips {
        if ep.ifname.hasPrefix("bridge") || ep.ifname.hasPrefix("vmnet") {
            fputs("FAIL: virtual bridge interface \(ep.ifname) leaked into local IP list\n", stderr)
            return 1
        }
        print("  Detected \(ep.isTailscale ? "Tailscale" : "LAN") interface \(ep.ifname): \(ep.ip)")
    }

    final class TestBox: @unchecked Sendable {
        let sem = DispatchSemaphore(value: 0)
        var receivedCtrl = false
        var receivedVideoBytes = 0
        var receivedCodec: UInt8 = 0
    }
    let box = TestBox()
    let boxPtr = Unmanaged.passUnretained(box).toOpaque()

    let pin = "842916"
    let hostCtrl: nw_host_ctrl_cb = { ctx, sid, mtype, _, _ in
        guard let ctx else { return }
        if mtype == UInt8(NW_MSG_LIST_WINDOWS.rawValue) {
            let sample = [
                NanoRemoteWindow(windowID: 101, width: 1280, height: 800, appName: "WeChat", title: "OpenUU Nano Test"),
                NanoRemoteWindow(windowID: 202, width: 1440, height: 900, appName: "Terminal", title: "zsh")
            ]
            let data = NanoWireCodec.encodeWindowList(sample)
            // Echo handled outside via host pointer if needed; mark received
            let b = Unmanaged<TestBox>.fromOpaque(ctx).takeUnretainedValue()
            b.receivedCtrl = (sid > 0 && !data.isEmpty)
        }
    }

    guard let host = pin.withCString({ nw_host_create(0, $0, hostCtrl, nil, boxPtr) }) else {
        fputs("FAIL: nw_host_create failed\n", stderr)
        return 1
    }
    defer { nw_host_destroy(host) }
    let port = nw_host_port(host)

    // Verify wrong PIN is rejected
    var errBuf = [CChar](repeating: 0, count: 128)
    let bad = "127.0.0.1".withCString { h in
        "000000".withCString { badPin in
            nw_client_connect(h, port, badPin, nil, nil, nil, nil, &errBuf, errBuf.count)
        }
    }
    if bad != nil {
        fputs("FAIL: wrong PIN should have been rejected\n", stderr)
        nw_client_destroy(bad)
        return 1
    }

    let clientVideo: nw_client_video_cb = { ctx, wid, _, codec, flags, lw, lh, data, dlen in
        guard let ctx, wid == 777, lw == 1280, lh == 800, flags == UInt8(NW_FRAME_FLAG_KEYFRAME), data != nil else { return }
        let b = Unmanaged<TestBox>.fromOpaque(ctx).takeUnretainedValue()
        b.receivedCodec = codec
        b.receivedVideoBytes = Int(dlen)
        b.sem.signal()
    }

    guard let client = "127.0.0.1".withCString({ h in
        pin.withCString { p in
            nw_client_connect(h, port, p, nil, clientVideo, nil, boxPtr, &errBuf, errBuf.count)
        }
    }) else {
        fputs("FAIL: nw_client_connect failed: \(String(cString: errBuf))\n", stderr)
        return 1
    }
    defer { nw_client_destroy(client) }

    _ = nw_client_send_ctrl(client, UInt8(NW_MSG_LIST_WINDOWS.rawValue), nil, 0)
    // Allow UDP bind packet to settle
    usleep(30_000)

    // Send a 96 KB multi-fragment simulated HEVC keyframe (~87 UDP fragments)
    let syntheticFrame = [UInt8](repeating: 0xA5, count: 96 * 1024)
    let frags = syntheticFrame.withUnsafeBufferPointer { buf in
        nw_host_send_video(
            host,
            0,
            777,
            UInt8(NW_CODEC_HEVC),
            UInt8(NW_FRAME_FLAG_KEYFRAME),
            1280,
            800,
            buf.baseAddress,
            UInt32(buf.count)
        )
    }

    guard frags > 80, box.sem.wait(timeout: .now() + .seconds(2)) == .success else {
        fputs("FAIL: multi-fragment UDP video frame timed out (frags=\(frags))\n", stderr)
        return 1
    }
    guard box.receivedCtrl, box.receivedVideoBytes == syntheticFrame.count, box.receivedCodec == UInt8(NW_CODEC_HEVC) else {
        fputs("FAIL: frame mismatch\n", stderr)
        return 1
    }

    let rttUs = nw_client_rtt_us(client)
    print("[OpenUU Nano] PASS [1/3]: CNanoWire port=\(port), HMAC auth OK, \(frags) UDP fragments (96 KB) reassembled, RTT=\(rttUs) us")

    // Test 1b: Window Topology binary codec roundtrip (child normal window + floating popover + negative offsets + Chinese titles)
    let sampleTopo = [
        NanoTopologyWindow(windowID: 9001, parentWindowID: 101, kind: .childNormal, relX: 48, relY: 36, width: 820, height: 620, appName: "微信", title: "图片查看器"),
        NanoTopologyWindow(windowID: 9002, parentWindowID: 9001, kind: .floatingPopover, relX: -24, relY: 180, width: 210, height: 260, appName: "微信", title: "右键菜单"),
        NanoTopologyWindow(windowID: 9003, parentWindowID: 9002, kind: .overlayPreview, relX: 12, relY: -40, width: 120, height: 120, appName: "微信", title: "")
    ]
    let encodedTopo = NanoWireCodec.encodeTopology(sampleTopo)
    let decodedTopo: [NanoTopologyWindow] = encodedTopo.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return [] }
        return NanoWireCodec.decodeTopology(base, len: encodedTopo.count)
    }
    guard decodedTopo == sampleTopo else {
        fputs("FAIL: NanoWireCodec topology roundtrip mismatch\n", stderr)
        return 1
    }
    print("[OpenUU Nano] PASS [2/3]: Window Topology codec roundtrip (\(encodedTopo.count) B for 3 child/popover items) OK")

    // Test 2: Full NanoHostService + NanoClientController Connect -> User Disconnect -> Reconnect -> Host Stop lifecycle
    let hostSvc = NanoHostService()
    guard hostSvc.start(port: 0, pin: "135790") else {
        fputs("FAIL: NanoHostService.start failed\n", stderr)
        return 1
    }
    let svcPort = hostSvc.listeningPort
    let clientCtl = NanoClientController()

    final class StateTracker: @unchecked Sendable {
        let lock = NSLock()
        var events: [Bool] = []
        let disconnectSem = DispatchSemaphore(value: 0)
        func record(_ c: Bool) {
            lock.lock()
            events.append(c)
            lock.unlock()
            if !c { disconnectSem.signal() }
        }
    }
    let tracker = StateTracker()
    clientCtl.onConnectionState = { connected, _ in
        tracker.record(connected)
    }

    // 2a. Connect
    if case .failure(let err) = clientCtl.connect(host: "127.0.0.1", port: svcPort, pin: "135790") {
        fputs("FAIL: clientCtl.connect failed: \(err.localizedDescription)\n", stderr)
        hostSvc.stop()
        return 1
    }
    guard clientCtl.isConnected, clientCtl.isConnectingOrConnected else {
        fputs("FAIL: clientCtl should be connected\n", stderr)
        hostSvc.stop()
        return 1
    }

    // 2b. User clicks Disconnect -> must synchronously clear isConnected AND fire onConnectionState(false)
    clientCtl.disconnect()
    guard !clientCtl.isConnected, !clientCtl.isConnectingOrConnected else {
        fputs("FAIL: clientCtl still marked connected after user disconnect\n", stderr)
        hostSvc.stop()
        return 1
    }
    guard tracker.disconnectSem.wait(timeout: .now() + .seconds(1)) == .success else {
        fputs("FAIL: user disconnect did not fire onConnectionState(false) -> UI button would stay on Disconnect!\n", stderr)
        hostSvc.stop()
        return 1
    }

    // 2c. Verify UDP peer discovery finds our active NanoHostService!
    var rawDisc = [nw_discovered_peer_t](repeating: nw_discovered_peer_t(), count: 8)
    let discCount = nw_discover_peers(svcPort, nil, 0, 140, &rawDisc, 8)
    guard discCount >= 1 else {
        fputs("FAIL: nw_discover_peers did not discover active local host on port \(svcPort)\n", stderr)
        hostSvc.stop()
        return 1
    }

    // 2d. Reconnect after user disconnect -> must succeed cleanly
    if case .failure(let err) = clientCtl.connect(host: "127.0.0.1", port: svcPort, pin: "135790") {
        fputs("FAIL: reconnect after disconnect failed: \(err.localizedDescription)\n", stderr)
        hostSvc.stop()
        return 1
    }
    guard clientCtl.isConnected else {
        fputs("FAIL: clientCtl should be connected after reconnect\n", stderr)
        hostSvc.stop()
        return 1
    }

    // 2d. Host stops -> client must detect remote drop, clear isConnected, and fire onConnectionState(false)
    hostSvc.stop()
    guard tracker.disconnectSem.wait(timeout: .now() + .seconds(2)) == .success else {
        fputs("FAIL: clientCtl did not detect host stop\n", stderr)
        return 1
    }
    usleep(20_000)
    guard !clientCtl.isConnected, !clientCtl.isConnectingOrConnected else {
        fputs("FAIL: clientCtl left zombie isConnected=true after host stop\n", stderr)
        return 1
    }

    print("[OpenUU Nano] PASS [2/2]: UDP Peer Discovery (\(discCount) found) + Connect -> Disconnect -> Reconnect -> Host Drop verified")
    return 0
}

// MARK: - Inline Vector Chameleon Brand Mark (1.4 KB SVG — zero external PNG bloat)

private enum NanoBrandLogo {
    static let markSVG = ##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100" fill="none" stroke="#000" stroke-linecap="round" stroke-linejoin="round"><path stroke-width="5.2" d="M61.8 12C78.8 14.4 90.4 25.6 92.4 38.8H70.6C64.8 38.8 61.8 35.6 61.8 29.8Z"/><circle cx="75.5" cy="28.8" r="4.8" stroke-width="4"/><path stroke-width="5.2" d="M55.2 38.2C54 35.8 53.5 33 53.5 29.8V19.2C27.6 17.4 9.2 34.4 9.2 56.8C9.2 77.6 22.4 91.2 39.2 91.2C52.5 91.2 60.4 82.6 60.4 72.2C60.4 62.4 52.6 56.6 42.8 56.6C33.8 56.6 27.6 62.5 27.6 70.5C27.6 77.4 33 82 39.9 82C45.4 82 49.1 78.3 49.1 73.5C49.1 69.3 45.7 66.6 41.6 66.6C38.3 66.6 36.2 68.7 36.2 71.4C36.2 73.5 37.9 74.8 40 74.8"/><path stroke-width="5.2" d="M90.2 46.8C86.2 48.2 81 48.6 73.5 48.6H42.6C30.4 48.6 21.4 55 19.2 65.4"/><path stroke-width="3.6" stroke-opacity=".75" d="M18.2 51.2C20.6 36.6 32 27.4 45.8 27.4"/></svg>"##

    static func appBadgeImage(size: CGFloat) -> NSImage? {
        guard let icon = NSApp.applicationIconImage?.copy() as? NSImage else { return nil }
        icon.size = NSSize(width: size, height: size)
        return icon
    }

    static func menuBarTemplateImage(size: CGFloat = 18) -> NSImage? {
        guard let src = NSImage(data: Data(markSVG.utf8)) else { return nil }
        src.size = NSSize(width: size, height: size)
        src.isTemplate = true
        return src
    }
}

// MARK: - Pure AppKit Native Control Hub

@MainActor
final class NanoAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let defaults = UserDefaults(suiteName: "ren.1kb.openuu.nano") ?? .standard
    private let hostService = NanoHostService()
    private let clientController = NanoClientController()
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "ren.1kb.openuu.nano.netpath", qos: .utility)

    private var statusItem: NSStatusItem?
    private var hubWindow: NSWindow!
    private var permWatchTimer: Timer?
    private var liveScreenGranted: Bool = CGPreflightScreenCaptureAccess()
    private var liveAXGranted: Bool = AXIsProcessTrusted()

    // Header & Boxes
    private var subtitleLabel: NSTextField!
    private var langBtn: NSButton!
    private var hostBox: NSBox!
    private var clientBox: NSBox!

    // Host UI controls
    private var hostToggleBtn: NSButton!
    private var hostStatusLabel: NSTextField!
    private var hostPinLabel: NSTextField!
    private var hostPinField: NSTextField!
    private var applyPinBtn: NSButton!
    private var copyBtn: NSButton!
    private var endpointPopup: NSPopUpButton!
    private var localEndpointValues: [String] = []
    private var permLabel: NSTextField!
    private var screenPermBtn: NSButton!
    private var axPermBtn: NSButton!
    private var refreshIPBtn: NSButton!
    private var primaryCopyEndpoint: String = ""
    private var lastPeerCount: Int = 0
    private var lastPeerSummary: String = ""

    // Client UI controls
    private var discoveredLabel: NSTextField!
    private var peerPopup: NSPopUpButton!
    private var scanPeersBtn: NSButton!
    private var discoveredPeers: [NanoPeerCandidate] = []
    private var isScanningPeers: Bool = false

    private var peerHostLabel: NSTextField!
    private var peerHostField: NSTextField!
    private var peerPinLabel: NSTextField!
    private var peerPinField: NSTextField!
    private var connectBtn: NSButton!
    private var refreshWinsBtn: NSButton!
    private var openWinBtn: NSButton!
    private var clientStatusLabel: NSTextField!
    private var tableView: NSTableView!

    private enum UIClientPhase {
        case idle
        case connecting
        case connected
    }

    private var remoteWindows: [NanoRemoteWindow] = []
    private var clientPhase: UIClientPhase = .idle

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        setupStatusItem()
        buildHubWindow()
        wireCallbacks()

        startHostDefault()
        startNetworkPathMonitor()
        loadPassivePeers()
        applyLocalization()

        hubWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func loadPassivePeers() {
        let localPort = hostService.isRunning ? hostService.listeningPort : UInt16(NW_DEFAULT_PORT)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let list = NanoPeerScanner.passiveList(defaultPort: UInt16(NW_DEFAULT_PORT), localHostPort: localPort)
            DispatchQueue.main.async {
                guard let self, self.discoveredPeers.isEmpty else { return }
                self.discoveredPeers = list
                self.rebuildPeerPopupMenu()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Refresh permissions & interfaces every time user switches back from System Settings!
        refreshPermissionsStatus()
        refreshEndpoints()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refreshPermissionsStatus()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        refreshPermissionsStatus()
        refreshEndpoints()
        hubWindow.makeKeyAndOrderFront(nil)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        permWatchTimer?.invalidate()
        pathMonitor.cancel()
        clientController.disconnect(notify: false)
        hostService.stop()
    }

    private func startNetworkPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async {
                self?.refreshEndpoints()
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    // MARK: - Menus & Status Bar

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: NanoLang.s("打开 OpenUU Nano 面板", "Show OpenUU Nano"), action: #selector(showHubAction), keyEquivalent: "0")
        appMenu.addItem(withTitle: NanoLang.s("切换语言 (中文 / EN)", "Switch Language (中文 / EN)"), action: #selector(toggleLanguageAction), keyEquivalent: "l")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: NanoLang.s("退出 OpenUU Nano", "Quit OpenUU Nano"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: NanoLang.s("编辑", "Edit"))
        editMenu.addItem(withTitle: NanoLang.s("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: NanoLang.s("复制", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: NanoLang.s("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: NanoLang.s("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    private func setupStatusItem() {
        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = item.button {
            if let img = NanoBrandLogo.menuBarTemplateImage(size: 18) {
                btn.image = img
                btn.toolTip = "OpenUU Nano"
            } else {
                btn.title = "UU"
            }
        }
        let menu = NSMenu()
        menu.addItem(withTitle: NanoLang.s("打开主面板", "Open OpenUU Nano"), action: #selector(showHubAction), keyEquivalent: "")
        menu.addItem(withTitle: NanoLang.s("复制本机连接地址", "Copy Host Address"), action: #selector(copyEndpointAction), keyEquivalent: "")
        menu.addItem(withTitle: NanoLang.s("Switch to English", "切换到简体中文"), action: #selector(toggleLanguageAction), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: NanoLang.s("退出 OpenUU Nano", "Quit OpenUU Nano"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    // MARK: - Compact Pure AppKit UI

    private func buildHubWindow() {
        let rect = NSRect(x: 0, y: 0, width: 500, height: 644)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "OpenUU Nano"
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()

        let root = NSView(frame: rect)

        // --- Brand Header ---
        if let brandImg = NanoBrandLogo.appBadgeImage(size: 40) {
            let iv = NSImageView(frame: NSRect(x: 18, y: 594, width: 40, height: 40))
            iv.image = brandImg
            root.addSubview(iv)
        }
        let titleLbl = makeLabel("OpenUU Nano", frame: NSRect(x: 66, y: 612, width: 220, height: 20), bold: true)
        titleLbl.font = .boldSystemFont(ofSize: 15)
        root.addSubview(titleLbl)

        subtitleLabel = makeLabel("", frame: NSRect(x: 66, y: 594, width: 340, height: 16), secondary: true)
        root.addSubview(subtitleLabel)

        langBtn = NSButton(title: "EN", target: self, action: #selector(toggleLanguageAction))
        langBtn.frame = NSRect(x: 420, y: 600, width: 64, height: 26)
        langBtn.bezelStyle = .rounded
        root.addSubview(langBtn)

        // --- Host Box ---
        hostBox = NSBox(frame: NSRect(x: 16, y: 382, width: 468, height: 200))
        hostBox.titleFont = .boldSystemFont(ofSize: 12)
        root.addSubview(hostBox)

        let hContent = hostBox.contentView!

        hostStatusLabel = makeLabel("", frame: NSRect(x: 12, y: 144, width: 326, height: 20), bold: true)
        hContent.addSubview(hostStatusLabel)

        hostToggleBtn = NSButton(title: "", target: self, action: #selector(toggleHostAction))
        hostToggleBtn.frame = NSRect(x: 350, y: 140, width: 100, height: 28)
        hostToggleBtn.bezelStyle = .rounded
        hContent.addSubview(hostToggleBtn)

        endpointPopup = NSPopUpButton(frame: NSRect(x: 10, y: 108, width: 334, height: 26), pullsDown: false)
        endpointPopup.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        endpointPopup.target = self
        endpointPopup.action = #selector(localEndpointSelectionChanged)
        hContent.addSubview(endpointPopup)

        copyBtn = NSButton(title: "", target: self, action: #selector(copyEndpointAction))
        copyBtn.frame = NSRect(x: 350, y: 108, width: 100, height: 26)
        copyBtn.bezelStyle = .rounded
        hContent.addSubview(copyBtn)

        hostPinLabel = makeLabel("", frame: NSRect(x: 12, y: 76, width: 80, height: 20))
        hContent.addSubview(hostPinLabel)

        let savedPin = defaults.string(forKey: "host_pin") ?? String(format: "%06d", arc4random_uniform(900000) + 100000)
        defaults.set(savedPin, forKey: "host_pin")

        hostPinField = NSTextField(string: savedPin)
        hostPinField.frame = NSRect(x: 96, y: 74, width: 110, height: 24)
        hostPinField.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        hContent.addSubview(hostPinField)

        applyPinBtn = NSButton(title: "", target: self, action: #selector(applyPinAction))
        applyPinBtn.frame = NSRect(x: 214, y: 72, width: 96, height: 26)
        applyPinBtn.bezelStyle = .rounded
        hContent.addSubview(applyPinBtn)

        permLabel = makeLabel("", frame: NSRect(x: 12, y: 40, width: 438, height: 18), secondary: true)
        hContent.addSubview(permLabel)

        screenPermBtn = NSButton(title: "", target: self, action: #selector(grantScreenAction))
        screenPermBtn.frame = NSRect(x: 10, y: 8, width: 175, height: 26)
        screenPermBtn.bezelStyle = .rounded
        hContent.addSubview(screenPermBtn)

        axPermBtn = NSButton(title: "", target: self, action: #selector(grantAXAction))
        axPermBtn.frame = NSRect(x: 192, y: 8, width: 155, height: 26)
        axPermBtn.bezelStyle = .rounded
        hContent.addSubview(axPermBtn)

        refreshIPBtn = NSButton(title: "", target: self, action: #selector(refreshAllNetworkAction))
        refreshIPBtn.frame = NSRect(x: 354, y: 8, width: 96, height: 26)
        refreshIPBtn.bezelStyle = .rounded
        hContent.addSubview(refreshIPBtn)

        // --- Client Box ---
        clientBox = NSBox(frame: NSRect(x: 16, y: 16, width: 468, height: 356))
        clientBox.titleFont = .boldSystemFont(ofSize: 12)
        root.addSubview(clientBox)

        let cContent = clientBox.contentView!

        discoveredLabel = makeLabel("", frame: NSRect(x: 12, y: 300, width: 82, height: 20))
        cContent.addSubview(discoveredLabel)

        peerPopup = NSPopUpButton(frame: NSRect(x: 92, y: 296, width: 290, height: 26), pullsDown: false)
        peerPopup.font = .systemFont(ofSize: 12)
        peerPopup.target = self
        peerPopup.action = #selector(discoveredPeerSelected)
        cContent.addSubview(peerPopup)

        scanPeersBtn = NSButton(title: "", target: self, action: #selector(scanNearbyPeersAction))
        scanPeersBtn.frame = NSRect(x: 388, y: 296, width: 68, height: 26)
        scanPeersBtn.bezelStyle = .rounded
        cContent.addSubview(scanPeersBtn)

        peerHostLabel = makeLabel("", frame: NSRect(x: 12, y: 262, width: 82, height: 20))
        cContent.addSubview(peerHostLabel)

        peerHostField = NSTextField(string: defaults.string(forKey: "last_peer") ?? "127.0.0.1:\(NW_DEFAULT_PORT)")
        peerHostField.placeholderString = "100.x.y.z:19844 / 192.168.x.y:19844"
        peerHostField.frame = NSRect(x: 94, y: 260, width: 184, height: 24)
        peerHostField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        cContent.addSubview(peerHostField)

        peerPinLabel = makeLabel("PIN", frame: NSRect(x: 286, y: 262, width: 28, height: 20))
        cContent.addSubview(peerPinLabel)

        peerPinField = NSTextField(string: defaults.string(forKey: "last_pin") ?? savedPin)
        peerPinField.frame = NSRect(x: 316, y: 260, width: 68, height: 24)
        peerPinField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        cContent.addSubview(peerPinField)

        connectBtn = NSButton(title: "", target: self, action: #selector(connectToggleAction))
        connectBtn.frame = NSRect(x: 388, y: 258, width: 68, height: 28)
        connectBtn.bezelStyle = .rounded
        connectBtn.keyEquivalent = "\r"
        cContent.addSubview(connectBtn)

        clientStatusLabel = makeLabel("", frame: NSRect(x: 12, y: 234, width: 438, height: 18), secondary: true)
        cContent.addSubview(clientStatusLabel)

        let scroll = NSScrollView(frame: NSRect(x: 12, y: 44, width: 438, height: 184))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let tv = NSTableView(frame: scroll.bounds)
        tv.usesAlternatingRowBackgroundColors = true
        tv.rowHeight = 24
        tv.target = self
        tv.doubleAction = #selector(openSelectedWindowAction)

        let appCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        appCol.width = 120
        tv.addTableColumn(appCol)

        let titleCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("title"))
        titleCol.width = 220
        tv.addTableColumn(titleCol)

        let sizeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("size"))
        sizeCol.width = 82
        tv.addTableColumn(sizeCol)

        tv.dataSource = self
        tv.delegate = self
        scroll.documentView = tv
        cContent.addSubview(scroll)
        self.tableView = tv

        refreshWinsBtn = NSButton(title: "", target: self, action: #selector(refreshRemoteWindowsAction))
        refreshWinsBtn.frame = NSRect(x: 12, y: 10, width: 135, height: 28)
        refreshWinsBtn.bezelStyle = .rounded
        refreshWinsBtn.isEnabled = false
        cContent.addSubview(refreshWinsBtn)

        openWinBtn = NSButton(title: "", target: self, action: #selector(openSelectedWindowAction))
        openWinBtn.frame = NSRect(x: 270, y: 10, width: 180, height: 28)
        openWinBtn.bezelStyle = .rounded
        openWinBtn.isEnabled = false
        cContent.addSubview(openWinBtn)

        win.contentView = root
        self.hubWindow = win
    }

    private func applyLocalization() {
        setupMainMenu()
        setupStatusItem()

        langBtn.title = NanoLang.s("EN", "中文")
        subtitleLabel.stringValue = NanoLang.s("单窗口无缝直连 · Tailscale 与局域网", "Seamless Single-Window Streaming · Tailscale & LAN")
        hostBox.title = NanoLang.s("本机（被控共享端）", "This Mac (Host)")
        clientBox.title = NanoLang.s("远程窗口（控制端）", "Remote Windows (Client)")

        copyBtn.title = NanoLang.s("复制地址", "Copy IP")
        hostPinLabel.stringValue = NanoLang.s("连接 PIN：", "Access PIN:")
        applyPinBtn.title = NanoLang.s("更新 PIN", "Update PIN")
        refreshIPBtn.title = NanoLang.s("刷新网卡", "Refresh IP")

        discoveredLabel.stringValue = NanoLang.s("附近设备：", "Nearby:")
        scanPeersBtn.title = isScanningPeers ? NanoLang.s("扫描中…", "Scanning…") : NanoLang.s("扫描", "Scan")
        peerHostLabel.stringValue = NanoLang.s("对方地址：", "Peer IP:Port")
        refreshWinsBtn.title = NanoLang.s("刷新窗口列表", "Refresh Windows")
        openWinBtn.title = NanoLang.s("打开无缝独立窗口", "Open Seamless Window")

        tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("app"))?.title = NanoLang.s("应用", "Application")
        tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("title"))?.title = NanoLang.s("窗口标题", "Window Title")
        tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("size"))?.title = NanoLang.s("尺寸", "Size")
        tableView.headerView?.needsDisplay = true

        rebuildPeerPopupMenu()
        syncClientControlsForPhase()
        refreshHostStatusText()
        refreshEndpoints()
        refreshPermissionsStatus()
        refreshClientIdleOrWindowStatus()
    }

    private func syncClientControlsForPhase() {
        switch clientPhase {
        case .idle:
            connectBtn.title = NanoLang.s("连接", "Connect")
            connectBtn.keyEquivalent = "\r"
            peerPopup.isEnabled = true
            scanPeersBtn.isEnabled = !isScanningPeers
            peerHostField.isEnabled = true
            peerPinField.isEnabled = true
            refreshWinsBtn.isEnabled = false
            openWinBtn.isEnabled = false
        case .connecting:
            connectBtn.title = NanoLang.s("取消", "Cancel")
            connectBtn.keyEquivalent = ""
            peerPopup.isEnabled = false
            scanPeersBtn.isEnabled = false
            peerHostField.isEnabled = false
            peerPinField.isEnabled = false
            refreshWinsBtn.isEnabled = false
            openWinBtn.isEnabled = false
        case .connected:
            connectBtn.title = NanoLang.s("断开", "Disconnect")
            connectBtn.keyEquivalent = ""
            peerPopup.isEnabled = false
            scanPeersBtn.isEnabled = false
            peerHostField.isEnabled = false
            peerPinField.isEnabled = false
            refreshWinsBtn.isEnabled = true
            openWinBtn.isEnabled = (tableView.selectedRow >= 0 && !remoteWindows.isEmpty)
        }
    }

    @objc private func toggleLanguageAction() {
        NanoLang.toggle()
        applyLocalization()
    }

    private func refreshHostStatusText() {
        if hostService.isRunning {
            hostToggleBtn.title = NanoLang.s("停止共享", "Stop Host")
            let port = hostService.listeningPort
            if lastPeerCount == 0 {
                hostStatusLabel.stringValue = NanoLang.s(
                    "共享已开启（端口 \(port)）· 等待连接",
                    "Host Active on port \(port) · Waiting for peers"
                )
            } else {
                hostStatusLabel.stringValue = NanoLang.s(
                    "共享中（\(port)）· 已连接 \(lastPeerCount) 台（\(lastPeerSummary)）",
                    "Host Active (\(port)) · \(lastPeerCount) connected (\(lastPeerSummary))"
                )
            }
        } else {
            hostToggleBtn.title = NanoLang.s("开启共享", "Start Host")
            hostStatusLabel.stringValue = NanoLang.s("被控共享已停止", "Host Stopped")
        }
    }

    private func refreshClientIdleOrWindowStatus() {
        switch clientPhase {
        case .connected:
            if remoteWindows.isEmpty {
                clientStatusLabel.stringValue = NanoLang.s(
                    "已连接，暂未发现可共享窗口（请检查被控端屏幕录制权限）",
                    "Connected, 0 shareable windows (check Host Screen Recording permission)."
                )
            } else {
                clientStatusLabel.stringValue = NanoLang.s(
                    "已连接 · 共 \(remoteWindows.count) 个窗口（双击即可投射为本地窗口）",
                    "Connected · \(remoteWindows.count) windows ready (double-click to open)"
                )
            }
        case .connecting:
            break
        case .idle:
            clientStatusLabel.stringValue = NanoLang.s(
                "未连接。可从上方「附近设备」点选局域网 / Tailscale 设备，或直接输入 IP",
                "Not connected. Pick a discovered LAN/Tailscale Mac above or enter IP:Port."
            )
        }
    }

    private func makeLabel(_ text: String, frame: NSRect, bold: Bool = false, mono: Bool = false, secondary: Bool = false) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.frame = frame
        lbl.lineBreakMode = .byTruncatingTail
        if mono {
            lbl.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        } else if bold {
            lbl.font = .boldSystemFont(ofSize: 13)
        } else {
            lbl.font = .systemFont(ofSize: 12)
        }
        if secondary {
            lbl.textColor = .secondaryLabelColor
        }
        return lbl
    }

    // MARK: - Wiring & Actions

    private func wireCallbacks() {
        hostService.onPeersChanged = { [weak self] count, peers in
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastPeerCount = count
                self.lastPeerSummary = peers
                self.refreshHostStatusText()
            }
        }

        clientController.onWindowsUpdated = { [weak self] list in
            DispatchQueue.main.async {
                guard let self else { return }
                self.remoteWindows = list
                self.tableView.reloadData()
                if !list.isEmpty && self.tableView.selectedRow < 0 {
                    self.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                }
                self.openWinBtn.isEnabled = (self.tableView.selectedRow >= 0 && !list.isEmpty)
                self.refreshClientIdleOrWindowStatus()
            }
        }

        clientController.onConnectionState = { [weak self] connected, reason in
            DispatchQueue.main.async {
                guard let self else { return }
                if connected {
                    self.clientPhase = .connected
                    self.syncClientControlsForPhase()
                    self.clientStatusLabel.stringValue = NanoLang.s("已连接，正在读取远程窗口列表…", "Connected, loading windows…")
                } else {
                    self.clientPhase = .idle
                    self.remoteWindows.removeAll()
                    self.tableView.reloadData()
                    self.syncClientControlsForPhase()
                    self.clientStatusLabel.stringValue = reason.isEmpty
                        ? NanoLang.s("已断开连接", "Disconnected.")
                        : NanoLang.localizeError(reason)
                }
            }
        }
    }

    private func startHostDefault() {
        let pin = hostPinField.stringValue.trimmingCharacters(in: .whitespaces)
        if hostService.start(port: UInt16(NW_DEFAULT_PORT), pin: pin) || hostService.start(port: 0, pin: pin) {
            lastPeerCount = 0
            lastPeerSummary = ""
            // Keep default loopback port synced if user hasn't customized a remote IP
            let curPeer = peerHostField.stringValue
            if curPeer.hasPrefix("127.0.0.1:") {
                peerHostField.stringValue = "127.0.0.1:\(hostService.listeningPort)"
            }
            refreshHostStatusText()
            refreshEndpoints()
        } else {
            hostStatusLabel.stringValue = NanoLang.s("端口绑定失败", "Failed to bind Host socket")
            hostToggleBtn.title = NanoLang.s("开启共享", "Start Host")
        }
    }

    @objc private func refreshAllNetworkAction() {
        refreshEndpoints()
        scanNearbyPeersAction()
    }

    @objc private func refreshEndpoints() {
        let port = hostService.isRunning ? hostService.listeningPort : UInt16(NW_DEFAULT_PORT)
        let ips = NanoWireCodec.discoverLocalIPs().filter { !$0.isIPv6 }
        let previousValue = primaryCopyEndpoint

        endpointPopup.removeAllItems()
        localEndpointValues.removeAll()

        for ep in ips {
            let val = "\(ep.ip):\(port)"
            localEndpointValues.append(val)
            let label = ep.isTailscale
                ? "Tailscale · \(val)"
                : NanoLang.s("局域网 (\(ep.ifname)) · \(val)", "LAN (\(ep.ifname)) · \(val)")
            endpointPopup.addItem(withTitle: label)
        }

        let loopVal = "127.0.0.1:\(port)"
        localEndpointValues.append(loopVal)
        endpointPopup.addItem(withTitle: NanoLang.s("本机回环 · \(loopVal)", "Loopback · \(loopVal)"))

        if let prevIdx = localEndpointValues.firstIndex(of: previousValue), prevIdx < endpointPopup.numberOfItems {
            endpointPopup.selectItem(at: prevIdx)
            primaryCopyEndpoint = localEndpointValues[prevIdx]
        } else {
            endpointPopup.selectItem(at: 0)
            primaryCopyEndpoint = localEndpointValues[0]
        }
    }

    @objc private func localEndpointSelectionChanged() {
        let idx = endpointPopup.indexOfSelectedItem
        if idx >= 0 && idx < localEndpointValues.count {
            primaryCopyEndpoint = localEndpointValues[idx]
        }
    }

    @objc private func scanNearbyPeersAction() {
        guard !isScanningPeers else { return }
        isScanningPeers = true
        scanPeersBtn.title = NanoLang.s("扫描中…", "Scanning…")
        scanPeersBtn.isEnabled = false

        let localPort = hostService.isRunning ? hostService.listeningPort : UInt16(NW_DEFAULT_PORT)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = NanoPeerScanner.scan(defaultPort: UInt16(NW_DEFAULT_PORT), localHostPort: localPort)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isScanningPeers = false
                self.discoveredPeers = found
                self.scanPeersBtn.title = NanoLang.s("扫描", "Scan")
                self.scanPeersBtn.isEnabled = (self.clientPhase == .idle)
                self.rebuildPeerPopupMenu()
            }
        }
    }

    private func rebuildPeerPopupMenu() {
        peerPopup.removeAllItems()
        if discoveredPeers.isEmpty {
            peerPopup.addItem(withTitle: NanoLang.s("未发现局域网 / Tailscale 设备（点击右侧扫描）", "No LAN / Tailscale peers found (click Scan)"))
            return
        }
        let placeholder = NanoLang.s(
            "发现 \(discoveredPeers.count) 台设备 — 点选自动填入地址…",
            "\(discoveredPeers.count) devices found — select to fill IP…"
        )
        peerPopup.addItem(withTitle: placeholder)
        for p in discoveredPeers {
            peerPopup.addItem(withTitle: p.displayTitle)
        }
        peerPopup.selectItem(at: 0)
    }

    @objc private func discoveredPeerSelected() {
        let idx = peerPopup.indexOfSelectedItem - 1
        guard idx >= 0, idx < discoveredPeers.count else { return }
        let chosen = discoveredPeers[idx]
        peerHostField.stringValue = chosen.endpoint
        defaults.set(chosen.endpoint, forKey: "last_peer")
        if chosen.kind == .loopback {
            let myPin = hostPinField.stringValue.trimmingCharacters(in: .whitespaces)
            peerPinField.stringValue = myPin
            defaults.set(myPin, forKey: "last_pin")
        }
    }

    private func refreshPermissionsStatus() {
        // Strictly silent, passive preflight checks ONLY — never invoke SCShareableContent or prompt=true automatically!
        liveAXGranted = NanoInputInjector.checkAccessibility(prompt: false)
        liveScreenGranted = NanoInputInjector.checkScreenRecording(prompt: false)
        applyPermissionUI()
    }

    private func applyPermissionUI() {
        let sr = liveScreenGranted
        let ax = liveAXGranted
        if NanoLang.isZh {
            permLabel.stringValue = "屏幕录制：\(sr ? "已授权 ✓" : "需授权")   ·   辅助功能（键鼠控制）：\(ax ? "已授权 ✓" : "需授权")"
        } else {
            permLabel.stringValue = "Screen Recording: \(sr ? "Granted ✓" : "Required")   ·   Accessibility (Input): \(ax ? "Granted ✓" : "Required")"
        }

        screenPermBtn.title = sr
            ? NanoLang.s("屏幕录制 ✓", "Screen Rec ✓")
            : NanoLang.s("授权屏幕录制", "Grant Screen Recording")
        screenPermBtn.isEnabled = !sr

        axPermBtn.title = ax
            ? NanoLang.s("辅助功能 ✓", "Accessibility ✓")
            : NanoLang.s("授权辅助功能", "Grant Accessibility")
        axPermBtn.isEnabled = !ax

        // Run a lightweight 1.5s watcher ONLY while any permission is missing; auto-stop once both granted!
        if sr && ax {
            permWatchTimer?.invalidate()
            permWatchTimer = nil
        } else if permWatchTimer == nil {
            permWatchTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.hubWindow.isVisible else { return }
                    self.refreshPermissionsStatus()
                }
            }
        }
    }

    @objc private func showHubAction() {
        refreshPermissionsStatus()
        refreshEndpoints()
        hubWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func toggleHostAction() {
        if hostService.isRunning {
            hostService.stop()
            lastPeerCount = 0
            lastPeerSummary = ""
            refreshHostStatusText()
        } else {
            startHostDefault()
        }
    }

    @objc private func copyEndpointAction() {
        localEndpointSelectionChanged()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(primaryCopyEndpoint, forType: .string)
        copyBtn.title = NanoLang.s("已复制 ✓", "Copied ✓")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.copyBtn.title = NanoLang.s("复制地址", "Copy IP")
        }
    }

    @objc private func applyPinAction() {
        let pin = hostPinField.stringValue.trimmingCharacters(in: .whitespaces)
        defaults.set(pin, forKey: "host_pin")
        hostService.updatePIN(pin)
        applyPinBtn.title = NanoLang.s("已更新 ✓", "Saved ✓")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.applyPinBtn.title = NanoLang.s("更新 PIN", "Update PIN")
        }
    }

    @objc private func grantScreenAction() {
        let granted = NanoInputInjector.checkScreenRecording(prompt: true)
        if !granted {
            // macOS suppresses repeated CGRequestScreenCaptureAccess popups — open System Settings directly so click always works!
            NanoInputInjector.openPrivacySettings(screenRecording: true)
        }
        refreshPermissionsStatus()
    }

    @objc private func grantAXAction() {
        let granted = NanoInputInjector.checkAccessibility(prompt: true)
        if !granted {
            NanoInputInjector.openPrivacySettings(screenRecording: false)
        }
        refreshPermissionsStatus()
    }

    @objc private func connectToggleAction() {
        // Make sure any in-progress NSTextField edit commits first
        hubWindow.makeFirstResponder(nil)

        if clientPhase != .idle || clientController.isConnectingOrConnected {
            clientPhase = .idle
            remoteWindows.removeAll()
            tableView.reloadData()
            syncClientControlsForPhase()
            clientStatusLabel.stringValue = NanoLang.s("已断开连接", "Disconnected.")
            clientController.disconnect(notify: false)
            return
        }

        let rawTarget = peerHostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let pin = peerPinField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let (host, port) = Self.parseHostPort(rawTarget, defaultPort: UInt16(NW_DEFAULT_PORT))

        defaults.set(rawTarget, forKey: "last_peer")
        defaults.set(pin, forKey: "last_pin")

        clientPhase = .connecting
        syncClientControlsForPhase()
        clientStatusLabel.stringValue = NanoLang.s("正在连接 \(host):\(port)…", "Connecting to \(host):\(port)…")

        DispatchQueue.global(qos: .userInitiated).async { [weak self, clientController] in
            let res = clientController.connect(host: host, port: port, pin: pin)
            if case .failure(let err) = res {
                DispatchQueue.main.async {
                    guard let self else { return }
                    // Ignore cancelled connect error when user already clicked Cancel/Disconnect
                    if err.code == -2 { return }
                    self.clientPhase = .idle
                    self.syncClientControlsForPhase()
                    self.clientStatusLabel.stringValue = NanoLang.localizeError(err.localizedDescription)
                }
            }
        }
    }

    @objc private func refreshRemoteWindowsAction() {
        clientController.requestWindowList()
    }

    @objc private func openSelectedWindowAction() {
        let row = tableView.selectedRow
        guard row >= 0, row < remoteWindows.count else { return }
        clientController.openSeamlessWindow(remoteWindows[row])
    }

    private static func parseHostPort(_ input: String, defaultPort: UInt16) -> (String, UInt16) {
        if input.hasPrefix("["), let closeIdx = input.firstIndex(of: "]") {
            let host = String(input[input.index(after: input.startIndex)..<closeIdx])
            let rest = input[input.index(after: closeIdx)...]
            if rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()) {
                return (host, p)
            }
            return (host, defaultPort)
        }
        let parts = input.split(separator: ":")
        if parts.count == 2, let p = UInt16(parts[1]) {
            return (String(parts[0]), p)
        }
        return (input.isEmpty ? "127.0.0.1" : input, defaultPort)
    }

    // MARK: - NSTableView DataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        remoteWindows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < remoteWindows.count else { return nil }
        let item = remoteWindows[row]
        let id = tableColumn?.identifier ?? NSUserInterfaceItemIdentifier("cell")
        let tf: NSTextField
        if let reused = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField {
            tf = reused
        } else {
            tf = NSTextField(labelWithString: "")
            tf.identifier = id
            tf.lineBreakMode = .byTruncatingTail
            tf.font = .systemFont(ofSize: 12)
        }

        switch id.rawValue {
        case "app":
            tf.stringValue = item.appName
            tf.font = .systemFont(ofSize: 12, weight: .medium)
        case "title":
            tf.stringValue = item.title
        default:
            tf.stringValue = "\(item.width)×\(item.height)"
            tf.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            tf.textColor = .secondaryLabelColor
        }
        return tf
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        openWinBtn.isEnabled = (tableView.selectedRow >= 0 && tableView.selectedRow < remoteWindows.count)
    }
}

// MARK: - Entry Point

if CommandLine.arguments.contains("--selftest") {
    exit(runNanoSelfTest())
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = NanoAppDelegate()
    app.delegate = delegate
    app.run()
}
