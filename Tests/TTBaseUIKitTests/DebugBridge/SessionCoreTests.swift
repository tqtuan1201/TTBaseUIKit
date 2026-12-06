//
//  SessionCoreTests.swift
//  TTBaseUIKitTests/DebugBridge — B4: handshake (§6.2), USB pairing (§6.4), Keychain (AC-26,
//  EC-14), clock skew (EC-4), LAN needs QR (AC-8), HMAC / seq (AC-28), admission (EC-13, §7.4).
//
//  End to end over a loopback WebSocket: a real `DebugListener` + `SessionCore` on one side,
//  a `DebugConnection` acting as the Mac on the other.
//

import CryptoKit
import Foundation
import XCTest
@testable import TTBaseUIKit

// MARK: - Tests

final class SessionCoreTests: XCTestCase {
    private let queue = DispatchQueue(label: "SessionCoreTests")
    private var listener: DebugListener?
    private var core: SessionCore!
    private var keychain: MemoryKeychain!
    private var store: PairingStore!
    private var port: UInt16 = 0
    private var macs: [FakeMac] = []

    // Recorded on `queue`.
    private var warnings: [String] = []
    private var paired: [TTDebugBridge.PairedMac] = []
    private var peerUpdates: [[TTDebugBridge.Peer]] = []
    private var resumes: [Wire.Resume] = []
    private var acks: [UInt64] = []

    override func tearDown() {
        macs.forEach { $0.close() }
        macs = []
        listener?.cancel()
        listener = nil
        super.tearDown()
    }

    private func startCore(link: WireLink = .simulator, keychainAvailable: Bool = true,
                           clockOffset: TimeInterval = 0) throws {
        keychain = MemoryKeychain(available: keychainAvailable)
        store = PairingStore(backend: keychain)
        core = SessionCore(queue: queue, store: store, identity: .current(deviceName: "Test Device"),
                           now: { Date().addingTimeInterval(clockOffset) })
        core.onWarning = { [unowned self] in warnings.append($0) }
        core.onPaired = { [unowned self] in paired.append($0) }
        core.onPeersChanged = { [unowned self] in peerUpdates.append($0) }
        core.onResume = { [unowned self] _, r in resumes.append(r) }
        core.onAck = { [unowned self] _, v in acks.append(v) }

        let base = UInt16.random(in: 52000 ... 60000)
        let made = DebugListener(ports: base ... base + 7, queue: queue)
        made.onConnection = { [core = core!] in core.accept($0, link: link) }
        let ready = expectation(description: "listener ready")
        made.onEvent = { [unowned self] event in
            if case .ready(let p) = event, port == 0 || port != p { port = p; ready.fulfill() }
        }
        port = 0
        made.start()
        listener = made
        wait(for: [ready], timeout: 5)
    }

    private func connect(macId: UUID = UUID(), name: String = "Test Mac", link: WireLink = .simulator) -> FakeMac {
        let mac = FakeMac(port: port, queue: queue, macId: macId, macName: name, link: link)
        macs.append(mac)
        XCTAssertTrue(mac.waitReady(), "WebSocket open")
        return mac
    }

    /// Flushes the session queue so callbacks recorded on it are visible.
    private func settle(_ seconds: Double = 0.2) {
        Thread.sleep(forTimeInterval: seconds)
        queue.sync {}
    }

    /// Mac already holds a secret on both sides; returns a live control.
    private func liveMac(secret: Data = SessionCrypto.makePairingSecret(), name: String = "Test Mac") throws -> FakeMac {
        let macId = UUID()
        store.save(secret: secret, macId: macId, macName: name)
        let mac = connect(macId: macId, name: name)
        let k0 = SymmetricKey(data: secret)
        try mac.hello(key: k0)
        let ack = mac.expectHelloAck(k0: k0)
        XCTAssertNil(ack?.needsPair)
        return mac
    }

    // MARK: AC-26 — USB / Simulator pairs in-band, secret goes to the Keychain

    func testUsbAutoPairStoresKeychain() throws {
        try startCore()
        let mac = connect(name: "Dev MacBook")
        let unpaired = SessionCrypto.unpairedKey

        try mac.hello(key: unpaired)
        let ack = try XCTUnwrap(mac.expectHelloAck(k0: unpaired))
        XCTAssertEqual(ack.needsPair, true)
        XCTAssertEqual(ack.deviceName, "Test Device")
        XCTAssertEqual(ack.sessionId, core.sessionId)
        XCTAssertEqual(ack.deviceId, store.deviceId)
        settle()
        XCTAssertTrue(queue.sync { peerUpdates.isEmpty }, "not live before pairing")

        let secret = SessionCrypto.makePairingSecret()
        let request = Wire.PairRequest(macId: mac.macId, macName: "Dev MacBook", secret: secret)
        let pairKey = try XCTUnwrap(mac.sessionKey)
        mac.send(try WireCodec.seal(type: .pairRequest, seq: 0, payload: Wire.encode(request),
                                    link: mac.link, key: pairKey, sign: true))
        let result = try XCTUnwrap(mac.nextFrame())
        XCTAssertEqual(result.type, .pairResult)
        XCTAssertNoThrow(try WireCodec.verify(result, link: mac.link, key: pairKey))
        XCTAssertEqual(try Wire.decode(Wire.PairResult.self, from: result.payload).ok, true)

        // Keychain holds it, under the Mac's id.
        XCTAssertEqual(store.secret(for: mac.macId), secret)
        XCTAssertEqual(Array(keychain.stored(service: PairingStore.pairingService).keys), [mac.macId.uuidString])
        XCTAssertEqual(store.pendingCount, 0)
        settle()
        XCTAssertEqual(queue.sync { paired.map(\.macName) }, ["Dev MacBook"], "toast hook fired once")

        // Same connection: hello again, signed with the new secret.
        let k0 = SymmetricKey(data: secret)
        try mac.hello(key: k0)
        let ack2 = try XCTUnwrap(mac.expectHelloAck(k0: k0))
        XCTAssertNil(ack2.needsPair)
        settle()
        XCTAssertEqual(queue.sync { peerUpdates.last },
                       [TTDebugBridge.Peer(macId: mac.macId, macName: "Dev MacBook", path: .simulator)])

        // Live: a signed resume reaches the hook.
        let resume = Wire.Resume(lastSeqReceived: 7, prev: nil, sessionId: core.sessionId)
        try mac.sendLive(.resume, body: Wire.encode(resume))
        settle()
        XCTAssertEqual(queue.sync { resumes }, [resume])
    }

    // MARK: EC-14 — Keychain locked since boot

    func testKeychainUnavailableUsesRamSecret() throws {
        try startCore(keychainAvailable: false)
        let mac = connect()
        try mac.hello(key: SessionCrypto.unpairedKey)
        XCTAssertEqual(mac.expectHelloAck(k0: SessionCrypto.unpairedKey)?.needsPair, true)

        let secret = SessionCrypto.makePairingSecret()
        let pairKey = try XCTUnwrap(mac.sessionKey)
        mac.send(try WireCodec.seal(type: .pairRequest, seq: 0,
                                    payload: Wire.encode(Wire.PairRequest(macId: mac.macId, macName: "M", secret: secret)),
                                    link: mac.link, key: pairKey, sign: true))
        let result = try XCTUnwrap(mac.nextFrame())
        XCTAssertEqual(try Wire.decode(Wire.PairResult.self, from: result.payload).ok, true, "pairing does not fail")
        XCTAssertEqual(store.pendingCount, 1)
        XCTAssertTrue(keychain.stored(service: PairingStore.pairingService).isEmpty)

        // The RAM secret is enough for the handshake.
        try mac.hello(key: SymmetricKey(data: secret))
        XCTAssertNil(mac.expectHelloAck(k0: SymmetricKey(data: secret))?.needsPair)

        // Unlocked → written out.
        keychain.isAvailable = true
        store.flush()
        XCTAssertEqual(store.pendingCount, 0)
        XCTAssertNotNil(keychain.stored(service: PairingStore.pairingService)[mac.macId.uuidString])
    }

    func testDeviceIdStableAcrossKeychainUnlock() {
        let kc = MemoryKeychain(available: false)
        let store = PairingStore(backend: kc)
        let ram = store.deviceId
        XCTAssertEqual(store.deviceId, ram, "stable while locked")
        kc.isAvailable = true
        XCTAssertEqual(store.deviceId, ram, "RAM id is written once the Keychain opens")
        XCTAssertEqual(PairingStore(backend: kc).deviceId, ram, "next launch reads it back")
    }

    // MARK: EC-4 — clock skew

    func testClockSkewRejected() throws {
        try startCore(clockOffset: 120) // device clock 2 min ahead of the Mac
        let mac = connect()
        try mac.hello(key: SessionCrypto.unpairedKey)
        mac.expectBye(.clockSkew, key: SessionCrypto.unpairedKey)
    }

    func testClockWithinToleranceAccepted() throws {
        try startCore(clockOffset: -50)
        let mac = connect()
        try mac.hello(key: SessionCrypto.unpairedKey)
        XCTAssertEqual(mac.expectHelloAck(k0: SessionCrypto.unpairedKey)?.needsPair, true)
    }

    // MARK: AC-8 — LAN never pairs in-band

    func testLanUnpairedReturnsPairRequired() throws {
        try startCore(link: .lan)
        let mac = connect(link: .lan)
        try mac.hello(key: SessionCrypto.unpairedKey)
        mac.expectBye(.pairRequired, key: SessionCrypto.unpairedKey)
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testLanPairedByQRGoesLive() throws {
        try startCore(link: .lan)
        let secret = SessionCrypto.makePairingSecret()
        let macId = UUID()
        store.save(secret: secret, macId: macId, macName: "QR Mac") // what pair(fromQR:) does
        let mac = connect(macId: macId, name: "QR Mac", link: .lan)
        try mac.hello(key: SymmetricKey(data: secret))
        XCTAssertNil(mac.expectHelloAck(k0: SymmetricKey(data: secret))?.needsPair)
        settle()
        XCTAssertEqual(queue.sync { peerUpdates.last?.first?.path }, .lan)
    }

    // MARK: Handshake rejections (§6.2 table)

    func testBadHmacRejected() throws {
        try startCore()
        let secret = SessionCrypto.makePairingSecret()
        let macId = UUID()
        store.save(secret: secret, macId: macId, macName: "M")
        let mac = connect(macId: macId)
        try mac.hello(key: SymmetricKey(data: SessionCrypto.makePairingSecret())) // wrong secret
        mac.expectBye(.badHmac, key: SymmetricKey(data: secret))
    }

    func testProtoMismatch() throws {
        try startCore()
        let mac = connect()
        try mac.hello(key: SessionCrypto.unpairedKey, protoVer: 2)
        mac.expectBye(.protoMismatch, key: SessionCrypto.unpairedKey)
    }

    func testPairedMacThatLostKeychainRepairsOverUsb() throws {
        try startCore()
        let macId = UUID()
        store.save(secret: SessionCrypto.makePairingSecret(), macId: macId, macName: "M")
        let mac = connect(macId: macId)
        try mac.hello(key: SessionCrypto.unpairedKey)
        XCTAssertEqual(mac.expectHelloAck(k0: SessionCrypto.unpairedKey)?.needsPair, true)
    }

    // MARK: EC-13 / §7.4 — admission

    func testThirdControlBusy() throws {
        try startCore()
        _ = try liveMac(name: "A")
        _ = try liveMac(name: "B")
        let secret = SessionCrypto.makePairingSecret()
        let macId = UUID()
        store.save(secret: secret, macId: macId, macName: "C")
        let third = connect(macId: macId, name: "C")
        try third.hello(key: SymmetricKey(data: secret))
        third.expectBye(.busy, key: SymmetricKey(data: secret))
        settle()
        XCTAssertEqual(queue.sync { core.peers.count }, 2)
    }

    func testMediaNeedsLiveControlAndDiesWithIt() throws {
        try startCore()
        let secret = SessionCrypto.makePairingSecret()
        let macId = UUID()
        store.save(secret: secret, macId: macId, macName: "M")
        let k0 = SymmetricKey(data: secret)

        let early = connect(macId: macId)
        try early.hello(key: k0, channel: .media, sessionId: core.sessionId)
        early.expectBye(.badSession, key: k0)

        let control = connect(macId: macId)
        try control.hello(key: k0)
        XCTAssertNotNil(control.expectHelloAck(k0: k0))
        let media = connect(macId: macId)
        try media.hello(key: k0, channel: .media, sessionId: core.sessionId)
        let ack = media.expectHelloAck(k0: k0, channel: .media)
        XCTAssertNil(ack?.prevSessionId)

        control.close()
        media.expectBye(.badSession, key: media.sessionKey)
    }

    // MARK: AC-28 — HMAC and seq after the handshake

    func testLiveSeqAndHmacChecks() throws {
        try startCore()
        let mac = try liveMac()

        try mac.sendLive(.ack, body: Wire.varintPayload(5), seq: 0)          // seq 0 → dropped
        try mac.sendLive(.ack, body: Wire.varintPayload(6), seq: 3)          // accepted
        try mac.sendLive(.ack, body: Wire.varintPayload(7), seq: 3)          // stale → dropped
        try mac.sendLive(.ack, body: Wire.varintPayload(8), seq: 4)          // accepted
        settle()
        XCTAssertEqual(queue.sync { acks }, [6, 8])
        let dropped = queue.sync { warnings }
        XCTAssertEqual(dropped.filter { $0.contains("dropped") }.count, 2, "\(dropped)")

        // Wrong key → bye{badHmac}, signed with the session key, seq from the device counter.
        try mac.sendLive(.ack, body: Wire.varintPayload(9), key: SymmetricKey(data: SessionCrypto.makePairingSecret()))
        guard let bye = mac.nextFrame() else { return XCTFail("no bye") }
        XCTAssertEqual(bye.type, .bye)
        XCTAssertGreaterThan(bye.seq, 0)
        XCTAssertNoThrow(try WireCodec.verify(bye, link: mac.link, key: try XCTUnwrap(mac.sessionKey)))
        XCTAssertEqual(try Wire.decode(Wire.Bye.self, from: bye.payload).reason, .badHmac)
        XCTAssertTrue(mac.waitClosed())
        settle()
        XCTAssertEqual(queue.sync { peerUpdates.last }, [], "peer gone")
    }

    func testPairRequestAfterHandshakeRejected() throws {
        try startCore()
        let mac = try liveMac()
        let request = Wire.PairRequest(macId: mac.macId, macName: "X", secret: SessionCrypto.makePairingSecret())
        mac.send(try WireCodec.seal(type: .pairRequest, seq: 0, payload: Wire.encode(request),
                                    link: mac.link, key: mac.sessionKey, sign: true))
        mac.expectBye(.badHmac, key: mac.sessionKey)
    }

    func testFrameBeforeHelloDropped() throws {
        try startCore()
        let mac = connect()
        mac.send(try WireCodec.seal(type: .ack, seq: 1, payload: Wire.varintPayload(1),
                                    link: mac.link, key: SessionCrypto.unpairedKey, sign: true))
        settle()
        XCTAssertEqual(queue.sync { warnings.count }, 1)
        try mac.hello(key: SessionCrypto.unpairedKey)
        XCTAssertNotNil(mac.expectHelloAck(k0: SessionCrypto.unpairedKey), "connection still usable")
    }

    // MARK: §7.5 — stop

    func testCloseAllSaysStopped() throws {
        try startCore()
        let mac = try liveMac()
        queue.sync { core.closeAll(reason: .stopped) }
        mac.expectBye(.stopped, key: mac.sessionKey)
    }

    // MARK: Runtime wiring

    func testRuntimeGoesLiveAfterHandshake() throws {
        let kc = MemoryKeychain()
        let runtime = BridgeRuntime(opensListener: true, store: PairingStore(backend: kc), ringDirectory: .testRingDirectory(),
                                    rendezvousEnvironment: nil)
        runtime.toastPresenter = nil
        let base = UInt16.random(in: 52000 ... 60000)
        let live = expectation(description: "live")
        let task = Task {
            for await state in runtime.makeStateStream() {
                if case .live(let peer) = state, peer.macName == "Runtime Mac" { live.fulfill(); break }
            }
        }
        runtime.start(TTDebugBridge.Config(portRange: base ... base + 7))
        let deadline = Date().addingTimeInterval(5)
        while runtime.listeningPort == nil, deadline.timeIntervalSinceNow > 0 { Thread.sleep(forTimeInterval: 0.02) }
        let port = try XCTUnwrap(runtime.listeningPort)

        let secret = SessionCrypto.makePairingSecret()
        let macId = UUID()
        runtime.store.save(secret: secret, macId: macId, macName: "Runtime Mac")
        let mac = FakeMac(port: port, queue: DebugTransport.sessionQueue, macId: macId, macName: "Runtime Mac").ignoresPerf()
        XCTAssertTrue(mac.waitReady())
        try mac.hello(key: SymmetricKey(data: secret))
        XCTAssertNotNil(mac.expectHelloAck(k0: SymmetricKey(data: secret)))
        wait(for: [live], timeout: 5)
        task.cancel()

        // B5: a record logged through the facade path reaches the Mac after `resume`.
        runtime.submit(.console(.init(level: .info, message: "hello ring", ts: 1)))
        XCTAssertNil(mac.nextFrame(0.3), "no data before resume")
        try mac.resume(Wire.Resume())
        let (frame, message) = try XCTUnwrap(mac.nextMessage())
        XCTAssertEqual(frame.type, .consoleLog)
        XCTAssertGreaterThanOrEqual(frame.seq, 1, "B8: perfMetrics/deviceInfo may take the first ring seqs")
        XCTAssertEqual(try Wire.decode([Wire.ConsoleRecord].self, from: message.body).map(\.message), ["hello ring"])

        runtime.stop()
        mac.expectBye(.stopped, key: mac.sessionKey)
        XCTAssertEqual(runtime.state, .idle)
        runtime.resetForTesting()
    }
}
