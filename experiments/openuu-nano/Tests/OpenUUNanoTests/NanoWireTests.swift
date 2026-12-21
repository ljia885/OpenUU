import CNanoWire
import Darwin
import Foundation
import XCTest

final class NanoWireTests: XCTestCase {
    func testLoopbackAuthControlAndLargeVideoFrame() {
        final class Box: @unchecked Sendable {
            let ctrlSem = DispatchSemaphore(value: 0)
            let videoSem = DispatchSemaphore(value: 0)
            var echoedPayload: [UInt8] = []
            var videoData = Data()
            var videoWinID: UInt32 = 0
        }

        let box = Box()
        let ptr = Unmanaged.passUnretained(box).toOpaque()

        let onHostCtrl: nw_host_ctrl_cb = { ctx, _, mtype, payload, plen in
            guard let ctx, mtype == UInt8(NW_MSG_CLIPBOARD_UTF8.rawValue), let payload else { return }
            let b = Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue()
            b.echoedPayload = Array(UnsafeBufferPointer(start: payload, count: Int(plen)))
            b.ctrlSem.signal()
        }

        guard let host = "654321".withCString({ nw_host_create(0, $0, onHostCtrl, nil, ptr) }) else {
            XCTFail("Failed to create host")
            return
        }
        defer { nw_host_destroy(host) }

        let port = nw_host_port(host)
        XCTAssertGreaterThan(port, 0)

        let onVideo: nw_client_video_cb = { ctx, wid, _, codec, flags, lw, lh, data, dlen in
            guard let ctx, let data else { return }
            XCTAssertEqual(codec, UInt8(NW_CODEC_HEVC))
            XCTAssertEqual(flags, UInt8(NW_FRAME_FLAG_KEYFRAME))
            XCTAssertEqual(lw, 1440)
            XCTAssertEqual(lh, 900)
            let b = Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue()
            b.videoWinID = wid
            b.videoData = Data(bytes: data, count: Int(dlen))
            b.videoSem.signal()
        }

        var err = [CChar](repeating: 0, count: 128)
        guard let client = "127.0.0.1".withCString({ h in
            "654321".withCString { p in
                nw_client_connect(h, port, p, nil, onVideo, nil, ptr, &err, err.count)
            }
        }) else {
            XCTFail("Client connect failed: \(String(cString: err))")
            return
        }
        defer { nw_client_destroy(client) }

        let clip = Array("你好 OpenUU Nano 剪贴板测试!".utf8)
        let sentCtrl = clip.withUnsafeBufferPointer { buf in
            nw_client_send_ctrl(client, UInt8(NW_MSG_CLIPBOARD_UTF8.rawValue), buf.baseAddress, UInt32(buf.count))
        }
        XCTAssertTrue(sentCtrl)
        XCTAssertEqual(box.ctrlSem.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertEqual(box.echoedPayload, clip)

        // Wait until first fast UDP ping/pong binds UDP endpoint
        for _ in 0..<20 {
            if nw_client_rtt_us(client) > 0 { break }
            usleep(10_000)
        }
        XCTAssertGreaterThan(nw_client_rtt_us(client), 0)

        // 160 KB synthetic keyframe (~144 UDP fragments)
        var frame = [UInt8](repeating: 0, count: 160 * 1024)
        for i in 0..<frame.count {
            frame[i] = UInt8((i * 31) & 0xFF)
        }
        let frags = frame.withUnsafeBufferPointer { buf in
            nw_host_send_video(host, 0, 4242, UInt8(NW_CODEC_HEVC), UInt8(NW_FRAME_FLAG_KEYFRAME), 1440, 900, buf.baseAddress, UInt32(buf.count))
        }
        XCTAssertGreaterThan(frags, 140)
        XCTAssertEqual(box.videoSem.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertEqual(box.videoWinID, 4242)
        XCTAssertEqual(Array(box.videoData), frame)
    }

    func testRapidConnectDisconnectCyclesAndServerDrop() {
        final class DropBox: @unchecked Sendable {
            let dropSem = DispatchSemaphore(value: 0)
            var connectedEvents = 0
            var disconnectedEvents = 0
            let lock = NSLock()
        }

        let box = DropBox()
        let ptr = Unmanaged.passUnretained(box).toOpaque()

        guard let host = "998877".withCString({ nw_host_create(0, $0, nil, nil, nil) }) else {
            XCTFail("Failed to create host")
            return
        }
        let port = nw_host_port(host)

        let stateCB: nw_client_state_cb = { ctx, connected, _ in
            guard let ctx else { return }
            let b = Unmanaged<DropBox>.fromOpaque(ctx).takeUnretainedValue()
            b.lock.lock()
            if connected {
                b.connectedEvents += 1
            } else {
                b.disconnectedEvents += 1
                b.dropSem.signal()
            }
            b.lock.unlock()
        }

        // 15 rapid user connect -> disconnect cycles
        var err = [CChar](repeating: 0, count: 128)
        for cycle in 0..<15 {
            guard let c = "127.0.0.1".withCString({ h in
                "998877".withCString { p in
                    nw_client_connect(h, port, p, nil, nil, stateCB, ptr, &err, err.count)
                }
            }) else {
                XCTFail("Connect failed on cycle \(cycle): \(String(cString: err))")
                nw_host_destroy(host)
                return
            }
            nw_client_destroy(c)
        }

        // User-initiated nw_client_destroy must NOT fire unexpected remote drop callback
        XCTAssertEqual(box.connectedEvents, 15)
        XCTAssertEqual(box.disconnectedEvents, 0)

        // Now connect one more time and stop the HOST -> must fire disconnected callback within 1s!
        guard let lastClient = "127.0.0.1".withCString({ h in
            "998877".withCString { p in
                nw_client_connect(h, port, p, nil, nil, stateCB, ptr, &err, err.count)
            }
        }) else {
            XCTFail("Final connect failed")
            nw_host_destroy(host)
            return
        }

        nw_host_destroy(host)
        XCTAssertEqual(box.dropSem.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertEqual(box.disconnectedEvents, 1)
        nw_client_destroy(lastClient)
    }

    func testLocalInterfaceFilterAndUDPPeerDiscovery() {
        // 1. Ensure virtual bridge interfaces (bridge100, vmnet*, etc.) are never exposed as LAN IPs
        var localIPs = [nw_local_ip_t](repeating: nw_local_ip_t(), count: 16)
        let ipCount = nw_list_local_ips(&localIPs, 16)
        for i in 0..<Int(ipCount) {
            let item = localIPs[i]
            let ifname = withUnsafePointer(to: item.ifname) {
                $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) }
            }
            XCTAssertFalse(ifname.hasPrefix("bridge"), "Virtual bridge \(ifname) should be filtered out")
            XCTAssertFalse(ifname.hasPrefix("vmnet"), "VM interface \(ifname) should be filtered out")
            XCTAssertFalse(ifname.hasPrefix("awdl"), "AWDL interface \(ifname) should be filtered out")
        }

        // 2. Ensure nw_discover_peers discovers an active host and deduplicates self IPs
        guard let host = "112233".withCString({ nw_host_create(0, $0, nil, nil, nil) }) else {
            XCTFail("Failed to create host for discovery")
            return
        }
        defer { nw_host_destroy(host) }
        let port = nw_host_port(host)

        var peers = [nw_discovered_peer_t](repeating: nw_discovered_peer_t(), count: 16)
        let found = nw_discover_peers(port, nil, 0, 150, &peers, 16)
        XCTAssertGreaterThanOrEqual(found, 1)

        var selfMatches = 0
        for i in 0..<Int(found) {
            if peers[i].is_loopback && peers[i].port == port {
                selfMatches += 1
            }
        }
        XCTAssertEqual(selfMatches, 1, "Self host should be discovered and deduplicated across LAN/Tailscale/loopback IPs")
    }

    func testWindowTopologyControlChannelPush() {
        final class TopoBox: @unchecked Sendable {
            let sem = DispatchSemaphore(value: 0)
            var receivedType: UInt8 = 0
            var receivedBytes: [UInt8] = []
        }
        let box = TopoBox()
        let ptr = Unmanaged.passUnretained(box).toOpaque()

        guard let host = "246810".withCString({ nw_host_create(0, $0, nil, nil, nil) }) else {
            XCTFail("Failed to create host")
            return
        }
        defer { nw_host_destroy(host) }
        let port = nw_host_port(host)

        let onClientCtrl: nw_client_ctrl_cb = { ctx, mtype, payload, plen in
            guard let ctx, let payload else { return }
            let b = Unmanaged<TopoBox>.fromOpaque(ctx).takeUnretainedValue()
            b.receivedType = mtype
            b.receivedBytes = Array(UnsafeBufferPointer(start: payload, count: Int(plen)))
            b.sem.signal()
        }

        var err = [CChar](repeating: 0, count: 128)
        guard let client = "127.0.0.1".withCString({ h in
            "246810".withCString { p in
                nw_client_connect(h, port, p, onClientCtrl, nil, nil, ptr, &err, err.count)
            }
        }) else {
            XCTFail("Client connect failed: \(String(cString: err))")
            return
        }
        defer { nw_client_destroy(client) }

        let payload: [UInt8] = [0x00, 0x01, 0x11, 0x22, 0x33, 0x44]
        let sent = payload.withUnsafeBufferPointer { buf in
            nw_host_send_ctrl(host, 0, UInt8(NW_MSG_WIN_TOPOLOGY.rawValue), buf.baseAddress, UInt32(buf.count))
        }
        XCTAssertTrue(sent)
        XCTAssertEqual(box.sem.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertEqual(box.receivedType, UInt8(NW_MSG_WIN_TOPOLOGY.rawValue))
        XCTAssertEqual(box.receivedBytes, payload)
    }
}
