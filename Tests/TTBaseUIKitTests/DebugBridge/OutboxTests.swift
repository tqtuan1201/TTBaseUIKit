//
//  OutboxTests.swift
//  TTBaseUIKitTests/DebugBridge — B5: ring → Mac. No data before `resume` (§7.2), batching (§4.2),
//  deflate > 4 KB, resend after reconnect (AC-17), `prev.ring` replay + discard (AC-16, §7.3),
//  budget refill under a flood (AC-18).
//
//  End to end over a loopback WebSocket: `DebugListener` + `SessionCore` + `Outbox` on one side,
//  `FakeMac` on the other.
//

import CryptoKit
import Foundation
import XCTest
@testable import TTBaseUIKit

final class OutboxTests: XCTestCase {
    private let queue = DispatchQueue(label: "OutboxTests")
    private var dir: URL!
    private var ring: RingStore!
    private var core: SessionCore!
    private var outbox: Outbox!
    private var store: PairingStore!
    private var listener: DebugListener?
    private var port: UInt16 = 0
    private var macs: [FakeMac] = []
    private var warnings: [String] = [] // on queue

    override func setUpWithError() throws {
        dir = .testRingDirectory()
    }

    override func tearDown() {
        macs.forEach { $0.close() }
        macs = []
        listener?.cancel()
        listener = nil
        ring?.close()
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    /// Ring for `sessionId`, core + outbox + loopback listener.
    private func start(sessionId: UUID = UUID(), capacity: Int = 4 * 1024 * 1024) throws {
        ring = try RingStore(directory: dir, capacity: capacity, sessionId: sessionId)
        store = PairingStore(backend: MemoryKeychain())
        core = SessionCore(queue: queue, store: store, sessionId: sessionId,
                           identity: .current(deviceName: "Test Device"))
        core.onWarning = { [unowned self] in warnings.append($0) }
        outbox = Outbox(ring: ring, queue: queue)
        outbox.onWarning = { [unowned self] in warnings.append($0) }
        outbox.attach(core)

        let base = UInt16.random(in: 52000 ... 60000)
        let made = DebugListener(ports: base ... base + 7, queue: queue)
        made.onConnection = { [core = core!] in core.accept($0, link: .simulator) }
        let ready = expectation(description: "listener ready")
        made.onEvent = { [unowned self] event in
            if case .ready(let p) = event, port == 0 { port = p; ready.fulfill() }
        }
        made.start()
        listener = made
        wait(for: [ready], timeout: 5)
    }

    /// A paired Mac past `helloAck` (no `resume` yet).
    private func liveMac() throws -> (FakeMac, Wire.HelloAck) {
        let secret = SessionCrypto.makePairingSecret()
        let macId = UUID()
        store.save(secret: secret, macId: macId, macName: "Mac")
        let mac = FakeMac(port: port, queue: queue, macId: macId, macName: "Mac")
        macs.append(mac)
        XCTAssertTrue(mac.waitReady())
        let k0 = SymmetricKey(data: secret)
        try mac.hello(key: k0)
        let ack = try XCTUnwrap(mac.expectHelloAck(k0: k0))
        return (mac, ack)
    }

    private func console(_ text: String) {
        queue.async { [outbox] in outbox!.add(.console(.init(level: .info, message: text, ts: 1))) }
    }

    private func api(_ body: Data) {
        let log = Wire.APILog(id: UUID(), method: "GET", reqBody: body, reqHeaders: [:], truncated: false,
                              ts: 1, url: "https://example.test")
        queue.async { [outbox] in outbox!.add(.api(log)) }
    }

    private func settle(_ seconds: Double = 0.15) {
        Thread.sleep(forTimeInterval: seconds)
        queue.sync {}
    }

    private func lines(_ message: WireMessage) -> [String] {
        (try? Wire.decode([Wire.ConsoleRecord].self, from: message.body).map(\.message)) ?? []
    }

    /// Reads data frames until `count` arrived (or a timeout).
    private func collect(_ mac: FakeMac, _ count: Int, timeout: Double = 5) -> [(WireFrame, WireMessage)] {
        var out: [(WireFrame, WireMessage)] = []
        while out.count < count, let next = mac.nextMessage(timeout) { out.append(next) }
        return out
    }

    // MARK: §7.2 — nothing before resume; then batch + order

    func testNoDataBeforeResumeThenBatchedInOrder() throws {
        try start()
        console("a")
        console("b")
        api(Data("x".utf8))
        console("c")
        settle()
        XCTAssertEqual(ring.current.lastSeq, 3, "a+b batch, api, then c once its 50 ms window closed")

        let (mac, _) = try liveMac()
        XCTAssertNil(mac.nextFrame(0.3), "no data frame before resume")
        try mac.resume(Wire.Resume())
        let got = collect(mac, 3)
        XCTAssertEqual(got.map(\.0.type), [.consoleLog, .apiLog, .consoleLog])
        XCTAssertEqual(got.map(\.0.seq), [1, 2, 3])
        XCTAssertEqual(lines(got[0].1), ["a", "b"])
        XCTAssertEqual(lines(got[2].1), ["c"], "the api record split the batch")

        // Live: the batch goes out ~50 ms after the first line.
        console("d")
        console("e")
        let live = try XCTUnwrap(mac.nextMessage(1))
        XCTAssertEqual(live.0.seq, 4)
        XCTAssertEqual(lines(live.1), ["d", "e"])
    }

    func testLargeRecordDeflated() throws {
        try start()
        let (mac, _) = try liveMac()
        try mac.resume(Wire.Resume())
        console(String(repeating: "log line ", count: 1_000)) // ~9 KB
        let (frame, message) = try XCTUnwrap(mac.nextMessage(1))
        XCTAssertTrue(frame.flags.contains(.deflate))
        XCTAssertLessThan(frame.payload.count, 4_096)
        XCTAssertEqual(lines(message).first?.count, 9_000)
    }

    // MARK: AC-17 — reconnect resends from the ring

    func testResumeResendsWhatTheMacMissed() throws {
        let sessionId = UUID()
        try start(sessionId: sessionId)
        let (mac1, _) = try liveMac()
        try mac1.resume(Wire.Resume())
        for i in 1 ... 3 { api(Data("\(i)".utf8)) }
        XCTAssertEqual(collect(mac1, 3).map(\.0.seq), [1, 2, 3])
        mac1.close()
        settle()

        for i in 4 ... 5 { api(Data("\(i)".utf8)) } // while no Mac is connected
        settle()

        let (mac2, _) = try liveMac()
        try mac2.resume(Wire.Resume(lastSeqReceived: 3, sessionId: sessionId))
        XCTAssertEqual(collect(mac2, 2).map(\.0.seq), [4, 5])
        XCTAssertNil(mac2.nextFrame(0.3), "nothing the Mac already had")

        // A Mac that does not know this session gets the whole ring.
        let (mac3, _) = try liveMac()
        try mac3.resume(Wire.Resume(lastSeqReceived: 3, sessionId: UUID()))
        XCTAssertEqual(collect(mac3, 5).map(\.0.seq), [1, 2, 3, 4, 5])
    }

    func testAckMarksRing() throws {
        try start()
        let (mac, _) = try liveMac()
        try mac.resume(Wire.Resume())
        for i in 1 ... 3 { api(Data("\(i)".utf8)) }
        XCTAssertEqual(collect(mac, 3).count, 3)
        try mac.ack(2)
        settle()
        XCTAssertEqual(ring.current.ackedSeq, 2)
        try mac.ack(99)
        settle()
        XCTAssertEqual(ring.current.ackedSeq, 3, "clamped to the last stored seq")
    }

    // MARK: AC-16 / §7.3 — prev.ring replay, then discard on ack

    func testPrevRingReplayedThenDiscarded() throws {
        let crashed = UUID()
        do { // the previous run: 3 records, none acknowledged, then a crash
            let old = try RingStore(directory: dir, capacity: 256 * 1024, sessionId: crashed)
            for seq in 1 ... 3 as ClosedRange<UInt64> {
                XCTAssertTrue(old.current.append(seq: seq, type: WireType.apiLog.rawValue, payload: Data("old\(seq)".utf8)))
            }
            old.close()
        }
        try start()
        XCTAssertEqual(ring.prev?.sessionId, crashed)
        api(Data("new".utf8)) // seq 1 of this session
        settle()

        let (mac, ack) = try liveMac()
        XCTAssertEqual(ack.prevSessionId, crashed)
        try mac.resume(Wire.Resume(prev: .init(lastSeqReceived: 1, sessionId: crashed)))
        let got = collect(mac, 3)
        XCTAssertEqual(got.map(\.0.seq), [1, 2, 3], "backlog 1, then replay block 2…3")
        XCTAssertNil(got[0].1.replay)
        XCTAssertFalse(got[0].0.flags.contains(.replay))
        XCTAssertTrue(got[1].0.flags.contains(.replay))
        XCTAssertEqual(got[1].1.replay, .init(originSessionId: crashed, originSeq: 2))
        XCTAssertEqual(got[2].1.replay, .init(originSessionId: crashed, originSeq: 3))
        XCTAssertEqual(got[2].1.body, Data("old3".utf8))

        api(Data("live".utf8))
        XCTAssertEqual(mac.nextMessage(1)?.0.seq, 4, "live after the reserved block")

        try mac.ack(2)
        settle()
        XCTAssertNotNil(ring.prev, "replay not fully stored yet")
        try mac.ack(3)
        settle()
        XCTAssertNil(ring.prev)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ring.prevURL.path))
        XCTAssertNil(queue.sync { core.prevSessionId })
    }

    func testPrevAlreadyStoredIsDiscardedAtResume() throws {
        let crashed = UUID()
        do {
            let old = try RingStore(directory: dir, capacity: 256 * 1024, sessionId: crashed)
            XCTAssertTrue(old.current.append(seq: 1, type: WireType.apiLog.rawValue, payload: Data("x".utf8)))
            old.close()
        }
        try start()
        let (mac, _) = try liveMac()
        try mac.resume(Wire.Resume(prev: .init(lastSeqReceived: 1, sessionId: crashed)))
        settle(0.3)
        XCTAssertNil(ring.prev)
        XCTAssertNil(mac.nextFrame(0.2))
    }

    // MARK: AC-18 — flood: the per-link budget refills on drain, every record arrives in order

    func testFloodArrivesInOrderThroughBudget() throws {
        try start(capacity: 8 * 1024 * 1024)
        let (mac, _) = try liveMac()
        try mac.resume(Wire.Resume())
        var rng = SystemRandomNumberGenerator()
        let count = 40 // 40 × ~27 KB base64 of random bytes ≈ 1 MB, 4× the link budget
        for _ in 0 ..< count {
            api(Data((0 ..< 20_000).map { _ in UInt8.random(in: 0 ... 255, using: &rng) }))
        }
        let got = collect(mac, count, timeout: 10)
        XCTAssertEqual(got.map(\.0.seq), Array(1 ... UInt64(count)))
        settle()
        let left = try XCTUnwrap(queue.sync { core.links.values.first?.data })
        XCTAssertEqual(left.queuedBytes, 0, "budget fully drained")
        XCTAssertEqual(left.stage, .live)
    }

    func testOversizedRecordDroppedWithWarning() throws {
        try start(capacity: 64 * 1024)
        api(Data(count: 100 * 1024))
        settle()
        XCTAssertEqual(ring.current.lastSeq, 0)
        XCTAssertTrue(queue.sync { warnings }.contains { $0.contains("too large") })
    }
}
