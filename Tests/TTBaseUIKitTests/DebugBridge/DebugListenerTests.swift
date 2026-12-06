//
//  DebugListenerTests.swift
//  TTBaseUIKitTests/DebugBridge — B3: port range (EC-3), loopback WebSocket, admission (EC-13)
//

import Darwin
import Foundation
import Network
import XCTest
@testable import TTBaseUIKit

final class DebugListenerTests: XCTestCase {
    private let queue = DispatchQueue(label: "DebugListenerTests")
    private var blockers: [Int32] = []

    override func tearDown() {
        blockers.forEach { Darwin.close($0) }
        blockers = []
        super.tearDown()
    }

    /// A range far from 47810… so the tests do not fight a running app or Mac.
    private func freshRange(_ width: UInt16) -> ClosedRange<UInt16> {
        let base = UInt16.random(in: 52000 ... 60000)
        return base ... base + width - 1
    }

    /// Holds 127.0.0.1:`port` with a plain BSD socket, like another debug tool would.
    private func occupy(_ port: UInt16) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            Darwin.close(fd)
            throw XCTSkip("port \(port) already busy on this host")
        }
        blockers.append(fd)
    }

    private func waitForEvent(_ listener: DebugListener, timeout: TimeInterval = 5) -> DebugListener.Event? {
        let got = expectation(description: "listener event")
        var result: DebugListener.Event?
        listener.onEvent = { event in
            if result == nil { result = event; got.fulfill() }
        }
        listener.start()
        wait(for: [got], timeout: timeout)
        return result
    }

    // MARK: EC-3

    func testFallsThroughPortRange() throws {
        let range = freshRange(4)
        try occupy(range.lowerBound)
        try occupy(range.lowerBound + 1)

        let listener = DebugListener(ports: range, queue: queue)
        defer { listener.cancel() }
        guard case .ready(let port)? = waitForEvent(listener) else {
            return XCTFail("listener did not become ready")
        }
        XCTAssertEqual(port, range.lowerBound + 2)
    }

    func testNoFreePortWhenRangeExhausted() throws {
        let range = freshRange(2)
        try occupy(range.lowerBound)
        try occupy(range.upperBound)

        let listener = DebugListener(ports: range, queue: queue)
        defer { listener.cancel() }
        XCTAssertEqual(waitForEvent(listener), .failed(.noFreePort(range)))
    }

    func testRuntimeReportsListeningThenIdle() throws {
        let runtime = BridgeRuntime(opensListener: true, store: PairingStore(backend: MemoryKeychain()),
                                    ringDirectory: .testRingDirectory(), rendezvousEnvironment: nil)
        let range = freshRange(3)
        try occupy(range.lowerBound)

        let listening = expectation(description: "listening")
        let task = Task {
            for await state in runtime.makeStateStream() {
                if case .listening = state { listening.fulfill(); break }
            }
        }
        runtime.start(TTDebugBridge.Config(portRange: range))
        wait(for: [listening], timeout: 5)
        task.cancel()
        XCTAssertEqual(runtime.listeningPort, range.lowerBound + 1)

        runtime.stop()
        XCTAssertEqual(runtime.state, .idle)
        XCTAssertNil(runtime.listeningPort)
        runtime.resetForTesting()
    }

    func testRuntimeReportsNoFreePort() throws {
        let runtime = BridgeRuntime(opensListener: true, store: PairingStore(backend: MemoryKeychain()),
                                    ringDirectory: .testRingDirectory(), rendezvousEnvironment: nil)
        let range = freshRange(1)
        try occupy(range.lowerBound)

        let failed = expectation(description: "failed")
        let task = Task {
            for await state in runtime.makeStateStream() {
                if state == .failed(.noFreePort(range)) { failed.fulfill(); break }
            }
        }
        runtime.start(TTDebugBridge.Config(portRange: range))
        wait(for: [failed], timeout: 5)
        task.cancel()
        runtime.resetForTesting()
    }

    // MARK: Loopback WebSocket

    func testLoopbackBinaryRoundTripAndClose() throws {
        let listener = DebugListener(ports: freshRange(4), queue: queue)
        defer { listener.cancel() }
        var server: DebugConnection?
        let serverClosed = expectation(description: "server saw close")
        listener.onConnection = { conn in
            server = conn
            conn.onEvent = { event in
                switch event {
                case .message(let data):
                    conn.send(Data(data.reversed()))
                case .closed:
                    serverClosed.fulfill()
                case .ready:
                    break
                }
            }
            conn.start()
        }
        guard case .ready(let port)? = waitForEvent(listener) else { return XCTFail("not ready") }

        let client = DebugConnection(connectingTo: "127.0.0.1", port: port, queue: queue)
        let echoed = expectation(description: "echo")
        let sent = expectation(description: "contentProcessed")
        var reply: Data?
        let big = Data((0 ..< 300_000).map { UInt8(truncatingIfNeeded: $0) }) // > one TCP segment
        client.onEvent = { event in
            switch event {
            case .ready:
                client.send(big) { error in XCTAssertNil(error); sent.fulfill() }
            case .message(let data):
                reply = data
                echoed.fulfill()
            case .closed:
                break
            }
        }
        client.start()
        wait(for: [sent, echoed], timeout: 5)
        XCTAssertEqual(reply, Data(big.reversed()))

        queue.sync { client.close() }
        wait(for: [serverClosed], timeout: 5)
        queue.sync {
            XCTAssertTrue(client.isClosed)
            XCTAssertEqual(server?.isClosed, true)
        }
    }

    func testSendAfterCloseFailsFast() throws {
        let listener = DebugListener(ports: freshRange(4), queue: queue)
        defer { listener.cancel() }
        guard case .ready(let port)? = waitForEvent(listener) else { return XCTFail("not ready") }
        let client = DebugConnection(connectingTo: "127.0.0.1", port: port, queue: queue)
        let done = expectation(description: "send completion")
        queue.sync {
            client.cancel()
            client.send(Data([1])) { error in
                XCTAssertNotNil(error)
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 1)
    }

    func testUnclaimedConnectionIsClosed() throws {
        let listener = DebugListener(ports: freshRange(4), queue: queue)
        defer { listener.cancel() }
        guard case .ready(let port)? = waitForEvent(listener) else { return XCTFail("not ready") }
        // onConnection stays nil → the device turns the Mac away.
        let client = DebugConnection(connectingTo: "127.0.0.1", port: port, queue: queue)
        let closed = expectation(description: "client closed")
        client.onEvent = { if case .closed = $0 { closed.fulfill() } }
        client.start()
        wait(for: [closed], timeout: 5)
    }

    // MARK: EC-13

    func testThirdControlSessionBusy() {
        var admission = SessionAdmission()
        let session = UUID()
        let a = UUID(), b = UUID(), c = UUID()
        XCTAssertEqual(admission.admit(connection: a, channel: .control, sessionId: nil, currentSession: session), .accept)
        XCTAssertEqual(admission.admit(connection: b, channel: .control, sessionId: nil, currentSession: session), .accept)
        XCTAssertEqual(admission.admit(connection: c, channel: .control, sessionId: nil, currentSession: session), .reject(.busy))
        // Re-hello on the same connection (in-band pairing, §6.4) is not a third session.
        XCTAssertEqual(admission.admit(connection: a, channel: .control, sessionId: nil, currentSession: session), .accept)

        admission.release(connection: a)
        XCTAssertEqual(admission.admit(connection: c, channel: .control, sessionId: nil, currentSession: session), .accept)
        XCTAssertEqual(admission.control.count, SessionAdmission.maxControl)
    }

    func testMediaNeedsLiveControlOfSameSession() {
        var admission = SessionAdmission()
        let session = UUID()
        let control = UUID(), media1 = UUID(), media2 = UUID()

        XCTAssertEqual(admission.admit(connection: media1, channel: .media, sessionId: session, currentSession: session),
                       .reject(.badSession), "no control yet")
        _ = admission.admit(connection: control, channel: .control, sessionId: nil, currentSession: session)
        XCTAssertEqual(admission.admit(connection: media1, channel: .media, sessionId: UUID(), currentSession: session),
                       .reject(.badSession), "other session")
        XCTAssertEqual(admission.admit(connection: media1, channel: .media, sessionId: nil, currentSession: session),
                       .reject(.badSession), "missing sessionId")
        XCTAssertEqual(admission.admit(connection: media1, channel: .media, sessionId: session, currentSession: session), .accept)
        XCTAssertEqual(admission.admit(connection: media2, channel: .media, sessionId: session, currentSession: session),
                       .reject(.busy), "one media per control")

        XCTAssertEqual(admission.release(connection: control), [media1], "media dies with the last control")
        XCTAssertTrue(admission.media.isEmpty)
    }
}
