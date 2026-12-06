//
//  RemotePathsTests.swift
//  TTBaseUIKitTests/DebugBridge — B9: facade start (EC-15), legacy cleanup (AC-37),
//  LAN gating + QR-only pairing (AC-7, AC-8), relay link (AC-9).
//

import CryptoKit
import Foundation
import XCTest
@testable import TTBaseUIKit

// MARK: - Fake relay (PROTOCOL.md §8)

/// Pairs one `role: device` socket with one `role: mac` socket of the same room, then
/// forwards bytes both ways. Device sockets wait; a Mac socket takes the oldest waiting one.
final class FakeRelay {
    let queue = DispatchQueue(label: "test.relay")
    let listener: DebugListener
    private var waitingDevices: [(conn: DebugConnection, room: String)] = [] // on queue
    private var partner: [UUID: DebugConnection] = [:] // on queue
    private var helloSeen: Set<UUID> = [] // on queue
    private var connections: [UUID: DebugConnection] = [:] // on queue
    private(set) var deviceHellos: [Wire.RelayHello] = [] // on queue
    private(set) var badFrames = 0 // on queue

    init(base: UInt16) {
        listener = DebugListener(ports: base ... base + 7, queue: queue)
        listener.onConnection = { [unowned self] conn in self.adopt(conn) }
        listener.start()
    }

    var port: UInt16? { queue.sync { listener.port } }
    var waitingDeviceCount: Int { queue.sync { waitingDevices.count } }
    var helloCount: Int { queue.sync { deviceHellos.count } }
    var url: URL { URL(string: "ws://127.0.0.1:\(port ?? 0)/")! }

    func waitPort() -> UInt16? {
        let deadline = Date().addingTimeInterval(5)
        while port == nil, deadline.timeIntervalSinceNow > 0 { Thread.sleep(forTimeInterval: 0.02) }
        return port
    }

    func shutdown() {
        queue.sync {
            listener.cancel()
            for conn in connections.values { conn.cancel() }
            connections = [:]
        }
    }

    private func adopt(_ conn: DebugConnection) {
        connections[conn.id] = conn
        conn.onEvent = { [unowned self, unowned conn] event in
            switch event {
            case .ready: break
            case .message(let data): self.received(data, on: conn)
            case .closed:
                self.connections[conn.id] = nil
                self.waitingDevices.removeAll { $0.conn === conn }
                if let other = self.partner.removeValue(forKey: conn.id) {
                    self.partner[other.id] = nil
                    other.close()
                }
            }
        }
        conn.start()
    }

    private func received(_ data: Data, on conn: DebugConnection) {
        if let other = partner[conn.id] { return other.send(data) }
        guard !helloSeen.contains(conn.id),
              let frame = try? WireCodec.parse(data), frame.type == .relayHello,
              let hello = try? Wire.decode(Wire.RelayHello.self, from: frame.payload) else {
            badFrames += 1
            return
        }
        helloSeen.insert(conn.id)
        switch hello.role {
        case .device:
            deviceHellos.append(hello)
            waitingDevices.append((conn, hello.room))
        case .mac:
            guard let index = waitingDevices.firstIndex(where: { $0.room == hello.room }) else {
                badFrames += 1
                return conn.close()
            }
            let device = waitingDevices.remove(at: index).conn
            partner[conn.id] = device
            partner[device.id] = conn
        }
    }
}

// MARK: - Tests

final class RemotePathsTests: XCTestCase {
    private func makeRuntime() -> BridgeRuntime {
        let runtime = BridgeRuntime(opensListener: true, store: PairingStore(backend: MemoryKeychain()),
                                    ringDirectory: .testRingDirectory(), rendezvousEnvironment: nil,
                                    advertisesLAN: false)
        runtime.toastPresenter = nil
        return runtime
    }

    private func config(lan: Bool = true, relay: URL? = nil) -> TTDebugBridge.Config {
        let base = UInt16.random(in: 52000 ... 60000)
        return TTDebugBridge.Config(lan: lan, relay: relay, portRange: base ... base + 7)
    }

    private func qr(macId: UUID = UUID(), name: String = "QR Mac", secret: Data, relay: URL? = nil) -> String {
        PairingURI(macId: macId, macName: name, secret: secret,
                   expiresAt: Int64(Date().timeIntervalSince1970) + 120, relay: relay).uri
    }

    /// Polls `body` on the session queue until it returns non-nil.
    private func eventually<T>(_ seconds: Double = 5, _ body: () -> T?) -> T? {
        let deadline = Date().addingTimeInterval(seconds)
        while deadline.timeIntervalSinceNow > 0 {
            if let value = body() { return value }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return body()
    }

    private func lanPort(_ runtime: BridgeRuntime) -> UInt16? {
        DebugTransport.sessionQueue.sync { runtime.remote?.lanPort }
    }

    private func lanOpen(_ runtime: BridgeRuntime) -> Bool {
        DebugTransport.sessionQueue.sync { runtime.remote?.isLANOpen ?? false }
    }

    private func waitLive(_ runtime: BridgeRuntime, path: TTDebugBridge.Path) -> TTDebugBridge.Peer? {
        eventually { runtime.peers.first { $0.path == path } }
    }

    // MARK: AC-37

    func testLegacyCleanupRemovesTwoXKeysOnce() throws {
        let suite = "test.legacy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("x", forKey: "TTDebugBridge.deviceId")
        defaults.set(true, forKey: "TTDebugBridge.hasEverConnected")
        defaults.set(Data([1, 2]), forKey: "TTDebugBridge.relayPairingInfo")
        defaults.set("keep", forKey: "App.setting")

        XCTAssertEqual(LegacyCleanup.run(defaults: defaults),
                       ["TTDebugBridge.deviceId", "TTDebugBridge.hasEverConnected", "TTDebugBridge.relayPairingInfo"])
        XCTAssertNil(defaults.object(forKey: "TTDebugBridge.relayPairingInfo"))
        XCTAssertEqual(defaults.string(forKey: "App.setting"), "keep")
        XCTAssertTrue(defaults.bool(forKey: LegacyCleanup.markerKey))

        defaults.set("late", forKey: "TTDebugBridge.deviceId")
        XCTAssertEqual(LegacyCleanup.run(defaults: defaults), [], "runs once")
    }

    // MARK: Store

    func testUSBRePairKeepsQRMarkAndRelay() {
        let store = PairingStore(backend: MemoryKeychain())
        let macId = UUID()
        let relay = URL(string: "wss://relay.example/ws")!
        XCTAssertFalse(store.save(secret: Data(repeating: 1, count: 32), macId: macId, macName: "M").isQRPaired)
        let qrEntry = store.save(secret: Data(repeating: 2, count: 32), macId: macId, macName: "M", viaQR: true, relay: relay)
        XCTAssertTrue(qrEntry.isQRPaired)
        let usb = store.save(secret: Data(repeating: 3, count: 32), macId: macId, macName: "M")
        XCTAssertTrue(usb.isQRPaired, "a USB re-pair keeps LAN")
        XCTAssertEqual(usb.relay, relay)
        let again = store.save(secret: Data(repeating: 4, count: 32), macId: macId, macName: "M", viaQR: true, relay: nil)
        XCTAssertNil(again.relay, "a new QR without r= clears the relay")
        XCTAssertEqual(store.entry(for: macId), again)
    }

    // MARK: Plan

    func testPlanGatesLANOnQRAndConfig() {
        let usb = PairingStore.Entry(macId: UUID(), macName: "U", secret: Data(repeating: 1, count: 32), pairedAtMs: 0)
        var qrEntry = PairingStore.Entry(macId: UUID(), macName: "Q", secret: Data(repeating: 2, count: 32), pairedAtMs: 0)
        qrEntry.viaQR = true
        qrEntry.relay = URL(string: "wss://relay.example/ws")
        let on = TTDebugBridge.Config()

        XCTAssertEqual(RemotePaths.plan(active: false, config: on, entries: [usb, qrEntry]), .none)
        XCTAssertFalse(RemotePaths.plan(active: true, config: on, entries: [usb]).lan, "USB pairing alone never opens LAN")
        XCTAssertTrue(RemotePaths.plan(active: true, config: on, entries: [usb, qrEntry]).lan)
        XCTAssertFalse(RemotePaths.plan(active: true, config: .init(lan: false), entries: [qrEntry]).lan)

        let relays = RemotePaths.plan(active: true, config: on, entries: [usb, qrEntry]).relays
        XCTAssertEqual(relays, [.init(macId: qrEntry.macId, url: qrEntry.relay!,
                                      room: SessionCrypto.relayRoom(pairingSecret: qrEntry.secret))])
        let forced = URL(string: "ws://10.0.0.2:9000/")!
        XCTAssertEqual(RemotePaths.plan(active: true, config: .init(relay: forced), entries: [usb, qrEntry]).relays.map(\.url),
                       [forced, forced], "Config.relay applies to every paired Mac")
        XCTAssertTrue(RemotePaths.plan(active: true, config: .init(relay: URL(string: "https://x")!), entries: [qrEntry])
            .relays.isEmpty, "only ws / wss")
    }

    // MARK: EC-15

    func testConcurrentStartsOpenOneListenerAndSameConfigIsNoOp() throws {
        let runtime = makeRuntime()
        defer { runtime.resetForTesting() }
        let cfg = config()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in runtime.start(cfg) }
        let port = try XCTUnwrap(eventually { runtime.listeningPort })

        let secret = SessionCrypto.makePairingSecret()
        let macId = UUID()
        runtime.store.save(secret: secret, macId: macId, macName: "Mac")
        let mac = FakeMac(port: port, queue: DebugTransport.sessionQueue, macId: macId).ignoresPerf()
        XCTAssertTrue(mac.waitReady())
        try mac.hello(key: SymmetricKey(data: secret))
        XCTAssertNotNil(mac.expectHelloAck(k0: SymmetricKey(data: secret)))
        XCTAssertNotNil(waitLive(runtime, path: .simulator))

        DispatchQueue.concurrentPerform(iterations: 4) { _ in runtime.start(cfg) }
        XCTAssertNil(mac.nextFrame(0.4), "same config: no restart, no bye")
        XCTAssertEqual(runtime.listeningPort, port)
        XCTAssertEqual(runtime.peers.count, 1)

        var other = cfg
        other.deviceName = "Renamed"
        runtime.start(other)
        mac.expectBye(.stopped, key: mac.sessionKey)
    }

    // MARK: AC-7 / AC-8 — LAN

    func testLANOpensOnlyAfterQRPairingAndClosesOnUnpair() throws {
        let runtime = makeRuntime()
        defer { runtime.resetForTesting() }
        runtime.start(config())
        _ = try XCTUnwrap(eventually { runtime.listeningPort })
        let usbSecret = SessionCrypto.makePairingSecret()
        runtime.store.save(secret: usbSecret, macId: UUID(), macName: "USB Mac")
        runtime.refreshRemote()
        XCTAssertFalse(lanOpen(runtime), "no QR pairing → no LAN socket (no Local Network prompt)")

        let secret = SessionCrypto.makePairingSecret()
        let macId = UUID()
        _ = try runtime.pair(fromQR: qr(macId: macId, secret: secret))
        let port = try XCTUnwrap(eventually { lanPort(runtime) })
        XCTAssertNotEqual(port, runtime.listeningPort)

        let mac = FakeMac(port: port, queue: DebugTransport.sessionQueue, macId: macId, macName: "QR Mac", link: .lan)
            .ignoresPerf()
        XCTAssertTrue(mac.waitReady())
        try mac.hello(key: SymmetricKey(data: secret))
        XCTAssertNotNil(mac.expectHelloAck(k0: SymmetricKey(data: secret)))
        let peer = try XCTUnwrap(waitLive(runtime, path: .lan))
        XCTAssertEqual(peer.macId, macId)
        XCTAssertNotNil(mac.nextLiveness(), "heartbeat on LAN carries a valid HMAC")

        runtime.unpair(macId: macId)
        XCTAssertNotNil(eventually { lanOpen(runtime) ? nil : true }, "last QR Mac gone → LAN closes")
        runtime.stop()
        mac.expectBye(.stopped, key: mac.sessionKey)
    }

    func testLANRefusesUnpairedMac() throws {
        let runtime = makeRuntime()
        defer { runtime.resetForTesting() }
        runtime.start(config())
        _ = try runtime.pair(fromQR: qr(secret: SessionCrypto.makePairingSecret()))
        let port = try XCTUnwrap(eventually { lanPort(runtime) })

        let stranger = FakeMac(port: port, queue: DebugTransport.sessionQueue, macName: "Stranger", link: .lan)
        XCTAssertTrue(stranger.waitReady())
        try stranger.hello(key: SessionCrypto.unpairedKey)
        stranger.expectBye(.pairRequired, key: SessionCrypto.unpairedKey)
        XCTAssertTrue(runtime.peers.isEmpty)
    }

    func testLANStaysClosedWhenConfigTurnsItOff() throws {
        let runtime = makeRuntime()
        defer { runtime.resetForTesting() }
        runtime.start(config(lan: false))
        _ = try runtime.pair(fromQR: qr(secret: SessionCrypto.makePairingSecret()))
        _ = try XCTUnwrap(eventually { runtime.listeningPort })
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertFalse(lanOpen(runtime))
    }

    // MARK: AC-9 — relay

    func testRelayLinkGoesLiveThroughRelayAndKeepsOneWaitingSocket() throws {
        let relay = FakeRelay(base: UInt16.random(in: 40000 ... 51000))
        defer { relay.shutdown() }
        let relayPort = try XCTUnwrap(relay.waitPort())
        let relayURL = URL(string: "ws://127.0.0.1:\(relayPort)/")!

        let runtime = makeRuntime()
        defer { runtime.resetForTesting() }
        runtime.start(config(lan: false))
        let secret = SessionCrypto.makePairingSecret()
        let macId = UUID()
        _ = try runtime.pair(fromQR: qr(macId: macId, name: "Relay Mac", secret: secret, relay: relayURL))
        let room = SessionCrypto.relayRoom(pairingSecret: secret)
        XCTAssertNotNil(eventually { relay.waitingDeviceCount == 1 ? true : nil }, "device dialled the relay")
        XCTAssertEqual(relay.queue.sync { relay.deviceHellos.first }, Wire.RelayHello(role: .device, room: room))

        let mac = FakeMac(port: relayPort, queue: DebugTransport.sessionQueue, macId: macId, macName: "Relay Mac",
                          link: .relay).ignoresPerf()
        XCTAssertTrue(mac.waitReady())
        mac.send(try WireCodec.seal(type: .relayHello, seq: 0,
                                    payload: Wire.encode(Wire.RelayHello(role: .mac, room: room)),
                                    link: .relay, key: nil, sign: false))
        try mac.hello(key: SymmetricKey(data: secret))
        XCTAssertNotNil(mac.expectHelloAck(k0: SymmetricKey(data: secret)))
        let peer = try XCTUnwrap(waitLive(runtime, path: .relay))
        XCTAssertEqual(peer.macName, "Relay Mac")
        XCTAssertNotNil(mac.nextLiveness(), "heartbeat over relay carries a valid HMAC")

        // The engaged socket's first message opened the next waiting one (media / reconnect).
        XCTAssertNotNil(eventually { relay.helloCount == 2 && relay.waitingDeviceCount == 1 ? true : nil })
        let target = RelayLink.Target(macId: macId, url: relayURL, room: room)
        XCTAssertEqual(DebugTransport.sessionQueue.sync { runtime.remote?.relay(for: target)?.engagedSockets }, 1)
        XCTAssertEqual(relay.queue.sync { relay.badFrames }, 0)

        runtime.stop()
        mac.expectBye(.stopped, key: mac.sessionKey)
        XCTAssertNotNil(eventually { relay.waitingDeviceCount == 0 ? true : nil }, "waiting socket closed on stop")
        XCTAssertTrue(DebugTransport.sessionQueue.sync { runtime.remote?.relayTargets.isEmpty ?? false })
    }

    func testRelayLinkBacksOffWhenRelayIsDown() {
        let queue = DispatchQueue(label: "test.relaylink")
        let closedPort = UInt16.random(in: 30000 ... 39000)
        let target = RelayLink.Target(macId: UUID(), url: URL(string: "ws://127.0.0.1:\(closedPort)/")!, room: "r")
        let link = RelayLink(target: target, queue: queue, backoff: [0.01, 0.02, 0.04],
                             dial: { DebugConnection(connectingTo: $0, queue: queue) },
                             attach: { conn in
                                 conn.onEvent = { _ in }
                                 conn.start()
                                 return true
                             })
        let lock = NSLock()
        var delays: [TimeInterval] = []
        let fourth = expectation(description: "4 retries")
        link.onRetryScheduled = { delay in
            let count: Int = lock.locked { delays.append(delay); return delays.count }
            if count == 4 { fourth.fulfill() }
        }
        queue.async { link.start() }
        wait(for: [fourth], timeout: 10)
        queue.sync { link.cancel() }
        XCTAssertEqual(Array(lock.locked { delays }.prefix(4)), [0.01, 0.02, 0.04, 0.04])
        XCTAssertEqual(queue.sync { link.openSockets }, 0)
    }

    func testRelayHelloIsClearAndExemptFromHMAC() throws {
        let frame = try WireCodec.parse(RelayLink.helloFrame(room: "abc"))
        XCTAssertEqual(frame.type, .relayHello)
        XCTAssertEqual(frame.seq, 0)
        XCTAssertFalse(WireType.relayHello.requiresHMAC(on: .relay))
        XCTAssertEqual(try Wire.decode(Wire.RelayHello.self, from: frame.payload), .init(role: .device, room: "abc"))
    }
}
