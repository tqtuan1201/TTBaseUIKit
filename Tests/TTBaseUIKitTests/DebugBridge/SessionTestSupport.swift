//
//  SessionTestSupport.swift
//  TTBaseUIKitTests/DebugBridge — a `DebugConnection` playing the Mac (SessionCore / Outbox tests)
//

import CryptoKit
import Foundation
import XCTest
@testable import TTBaseUIKit

// MARK: - Fake Mac

final class FakeMac {
    let conn: DebugConnection
    let queue: DispatchQueue
    let macId: UUID
    let macName: String
    let link: WireLink
    private let frameSem = DispatchSemaphore(value: 0)
    private let readySem = DispatchSemaphore(value: 0)
    private let closedSem = DispatchSemaphore(value: 0)
    private var inbox: [WireFrame] = [] // on queue
    /// `heartbeat` / `appState` (B6) land here, so the other tests see the frames they expect.
    private var liveness: [WireFrame] = [] // on queue
    private let livenessSem = DispatchSemaphore(value: 0)
    private var seq = SeqCounter()
    /// Frame types thrown away on arrival. Set before `hello` (read on `queue`). B8: runtime
    /// tests skip the sampler's `perfMetrics` / `deviceInfo` with `ignoresPerf()`.
    var ignored: Set<WireType> = []
    func ignoresPerf() -> FakeMac { ignored = [.perfMetrics, .deviceInfo]; return self }
    /// Set once `helloAck` (without needsPair) arrived.
    var sessionKey: SymmetricKey?
    var lastNonceM = Data()

    init(port: UInt16, queue: DispatchQueue, macId: UUID = UUID(), macName: String = "Test Mac", link: WireLink = .simulator) {
        self.queue = queue
        self.macId = macId
        self.macName = macName
        self.link = link
        conn = DebugConnection(connectingTo: "127.0.0.1", port: port, queue: queue)
        conn.onEvent = { [self] event in
            switch event {
            case .ready: readySem.signal()
            case .message(let data):
                if let frame = try? WireCodec.parse(data), !ignored.contains(frame.type) {
                    if frame.type == .heartbeat || frame.type == .appState {
                        liveness.append(frame)
                        livenessSem.signal()
                    } else {
                        inbox.append(frame)
                        frameSem.signal()
                    }
                }
            case .closed: closedSem.signal()
            }
        }
        conn.start()
    }

    func waitReady() -> Bool { readySem.wait(timeout: .now() + 5) == .success }
    func waitClosed(_ seconds: Double = 5) -> Bool { closedSem.wait(timeout: .now() + seconds) == .success }

    func nextFrame(_ seconds: Double = 5) -> WireFrame? {
        guard frameSem.wait(timeout: .now() + seconds) == .success else { return nil }
        return queue.sync { inbox.removeFirst() }
    }

    func send(_ data: Data) { queue.async { self.conn.send(data) } }

    /// Next `heartbeat` / `appState` frame, signature checked.
    func nextLiveness(_ seconds: Double = 5, file: StaticString = #filePath, line: UInt = #line) -> WireFrame? {
        guard livenessSem.wait(timeout: .now() + seconds) == .success else { return nil }
        let frame = queue.sync { liveness.removeFirst() }
        XCTAssertNoThrow(try WireCodec.verify(frame, link: link, key: sessionKey), "signature", file: file, line: line)
        return frame
    }

    /// Drops the liveness frames received so far.
    func drainLiveness() {
        while livenessSem.wait(timeout: .now()) == .success { _ = queue.sync { liveness.removeFirst() } }
    }

    func hello(key: SymmetricKey, channel: Wire.Channel = .control, sessionId: UUID? = nil,
               ts: Int64 = Wire.nowMs(), protoVer: Int = Wire.protoVer) throws {
        lastNonceM = SessionCrypto.makeNonce()
        let body = Wire.Hello(channel: channel, macId: macId, macName: macName, nonceM: lastNonceM,
                              protoVer: protoVer, sessionId: sessionId, ts: ts)
        send(try WireCodec.seal(type: .hello, seq: 0, payload: Wire.encode(body), link: link, key: key, sign: true))
    }

    /// Live frame with the next Mac → device seq (connection scope).
    func sendLive(_ type: WireType, body: Data, key: SymmetricKey? = nil, seq fixed: UInt64? = nil) throws {
        let s = fixed ?? seq.next()
        send(try WireCodec.seal(type: type, seq: s, payload: body, link: link, key: key ?? sessionKey, sign: true))
    }

    /// Expects `helloAck` signed with `k0`; derives the session key.
    func expectHelloAck(k0: SymmetricKey, channel: Wire.Channel = .control,
                        file: StaticString = #filePath, line: UInt = #line) -> Wire.HelloAck? {
        guard let frame = nextFrame() else { XCTFail("no helloAck", file: file, line: line); return nil }
        XCTAssertEqual(frame.type, .helloAck, file: file, line: line)
        XCTAssertEqual(frame.seq, 0, file: file, line: line)
        XCTAssertNoThrow(try WireCodec.verify(frame, link: link, key: k0), "helloAck signed with K0", file: file, line: line)
        guard let ack = try? Wire.decode(Wire.HelloAck.self, from: frame.payload) else {
            XCTFail("unreadable helloAck", file: file, line: line); return nil
        }
        sessionKey = SessionCrypto.sessionKey(k0: k0, nonceM: lastNonceM, nonceD: ack.nonceD, channel: channel)
        return ack
    }

    /// Expects `bye{reason}` and the connection to close.
    func expectBye(_ reason: Wire.Bye.Reason, key: SymmetricKey?, file: StaticString = #filePath, line: UInt = #line) {
        guard let frame = nextFrame() else { return XCTFail("no bye", file: file, line: line) }
        XCTAssertEqual(frame.type, .bye, file: file, line: line)
        if let key {
            XCTAssertNoThrow(try WireCodec.verify(frame, link: link, key: key), "bye signature", file: file, line: line)
        }
        XCTAssertEqual(try? Wire.decode(Wire.Bye.self, from: frame.payload).reason, reason, file: file, line: line)
        XCTAssertTrue(waitClosed(), "closed after bye", file: file, line: line)
    }

    func close() { queue.sync { conn.cancel() } }

    /// `resume` with the next live seq.
    func resume(_ body: Wire.Resume) throws {
        try sendLive(.resume, body: Wire.encode(body))
    }

    /// `ack{value}` with the next live seq.
    func ack(_ value: UInt64) throws {
        try sendLive(.ack, body: Wire.varintPayload(value))
    }

    /// Next frame, signature checked and decoded (inflate + replay header).
    private var reader = WireReader()
    func nextMessage(_ seconds: Double = 5, file: StaticString = #filePath, line: UInt = #line) -> (WireFrame, WireMessage)? {
        guard let frame = nextFrame(seconds) else { return nil }
        XCTAssertNoThrow(try WireCodec.verify(frame, link: link, key: sessionKey), "signature", file: file, line: line)
        guard let message = try? reader.read(frame) else { XCTFail("unreadable \(frame.type)", file: file, line: line); return nil }
        return (frame, message)
    }

}


extension URL {
    /// Fresh folder for a test's `current.ring` / `prev.ring` (never the app's Caches).
    static func testRingDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("RingTests-\(UUID().uuidString)", isDirectory: true)
    }
}
