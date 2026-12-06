//
//  ResumeTrackerTests.swift
//  TTBaseUIKitTests/DebugBridge — PROTOCOL.md §7 (resume, replay dedupe, ack cadence), EC-12
//

import XCTest
@testable import TTBaseUIKit

final class ResumeTrackerTests: XCTestCase {
    private let s1 = UUID(uuidString: "9F2C0000-0000-4000-8000-0000000000A0")!
    private let s2 = UUID(uuidString: "9F2C0000-0000-4000-8000-0000000000A1")!

    private func ack(_ sid: UUID, prev: UUID? = nil) -> Wire.HelloAck {
        Wire.HelloAck(appInfo: .init(build: "1", bundleId: "x", version: "1"), deviceId: UUID(), deviceName: "d",
                      isSimulator: true, model: "m", needsPair: nil, nonceD: Data(count: 16), osVersion: "27",
                      pid: 1, prevSessionId: prev, sessionId: sid, simUDID: nil)
    }

    func testFirstSessionSendsEmptyResume() {
        var t = ResumeTracker()
        XCTAssertEqual(t.beginSession(ack(s1)), Wire.Resume())
    }

    func testSameSessionResumesFromLastSeq() {
        var t = ResumeTracker()
        _ = t.beginSession(ack(s1))
        XCTAssertEqual(t.accept(type: .consoleLog, seq: 1), .accept)
        XCTAssertEqual(t.accept(type: .consoleLog, seq: 2), .accept)
        let r = t.beginSession(ack(s1)) // reconnect, same app run
        XCTAssertEqual(r.sessionId, s1)
        XCTAssertEqual(r.lastSeqReceived, 2)
        XCTAssertNil(r.prev)
        // Retransmitted frames ≤ 2 are dropped.
        XCTAssertEqual(t.accept(type: .consoleLog, seq: 2), .dropStale)
        XCTAssertEqual(t.accept(type: .consoleLog, seq: 3), .accept)
    }

    /// B5 amendment (PROTOCOL §5): control frames jump ahead of the ring backlog on their own
    /// connection-scoped counter. A heartbeat with a higher seq must not drop ring records that
    /// are still queued, and must not move what `ack` / `resume` report.
    func testControlFramesDoNotMoveDataGate() {
        var t = ResumeTracker()
        _ = t.beginSession(ack(s1))
        XCTAssertEqual(t.accept(type: .consoleLog, seq: 1), .accept)
        XCTAssertEqual(t.accept(type: .heartbeat, seq: 1), .accept)
        XCTAssertEqual(t.accept(type: .heartbeat, seq: 2), .accept)
        XCTAssertEqual(t.accept(type: .heartbeat, seq: 2), .dropStale)
        XCTAssertEqual(t.accept(type: .apiLog, seq: 2), .accept, "ring record after a control frame")
        XCTAssertEqual(t.currentLastSeq, 2)
        XCTAssertEqual(t.accept(type: .commandResult, seq: 3), .accept)
        XCTAssertEqual(t.currentLastSeq, 2, "control seq never reaches ack")
        // Reconnect: data gate resumes at 2, control gate starts over at 1.
        let r = t.beginSession(ack(s1))
        XCTAssertEqual(r.lastSeqReceived, 2)
        XCTAssertEqual(t.accept(type: .heartbeat, seq: 1), .accept)
        XCTAssertEqual(t.accept(type: .consoleLog, seq: 2), .dropStale)
        XCTAssertEqual(t.accept(type: .consoleLog, seq: 3), .accept)
    }

    /// EC-12: a new sessionId (app restarted) closes the old one; `prev` reports what Mac had of it.
    func testNewSessionIdClosesOld() {
        var t = ResumeTracker()
        _ = t.beginSession(ack(s1))
        for s in 1 ... 930 { _ = t.accept(type: .consoleLog, seq: UInt64(s)) }
        let r = t.beginSession(ack(s2, prev: s1))
        XCTAssertNil(r.sessionId)
        XCTAssertNil(r.lastSeqReceived)
        XCTAssertEqual(r.prev, .init(lastSeqReceived: 930, sessionId: s1))
        XCTAssertEqual(t.currentSessionId, s2)
        // New session starts at 1 again.
        XCTAssertEqual(t.accept(type: .consoleLog, seq: 1), .accept)
        XCTAssertEqual(t.currentLastSeq, 1)
        XCTAssertEqual(t.lastSeq[s1], 930)
    }

    /// Replayed records are stored under their origin session, not the current one, and deduped.
    func testReplayGoesToOriginSession() {
        var t = ResumeTracker()
        _ = t.beginSession(ack(s1))
        for s in 1 ... 930 { _ = t.accept(type: .consoleLog, seq: UInt64(s)) }
        _ = t.beginSession(ack(s2, prev: s1))

        XCTAssertEqual(t.accept(type: .consoleLog, seq: 1), .accept)
        XCTAssertTrue(t.acceptReplay(.init(originSessionId: s1, originSeq: 931)))
        XCTAssertEqual(t.lastSeq[s1], 931)
        XCTAssertEqual(t.currentLastSeq, 1, "replay must not move the current session")

        // Same record again (e.g. resent after another reconnect) is a duplicate.
        XCTAssertEqual(t.accept(type: .consoleLog, seq: 2), .accept)
        XCTAssertFalse(t.acceptReplay(.init(originSessionId: s1, originSeq: 931)))
        XCTAssertFalse(t.acceptReplay(.init(originSessionId: s1, originSeq: 500)))
    }

    func testResumeJSONMatchesFixture() throws {
        var t = ResumeTracker(lastSeq: [s1: 930, s2: 18201])
        let r = t.beginSession(ack(s2, prev: s1))
        let f = try FixtureStore.named("05-resume-with-prev")
        XCTAssertJSONEqual(try Wire.encode(r), f.expectedBody)
    }

    // MARK: AckScheduler

    func testAckEvery250ms() {
        var a = AckScheduler(now: 0)
        XCTAssertNil(a.record(seq: 1, now: 0.01))
        XCTAssertNil(a.tick(now: 0.1))
        XCTAssertEqual(a.tick(now: 0.25), 1)
        XCTAssertNil(a.tick(now: 0.6), "unchanged value is not re-sent")
        XCTAssertNil(a.record(seq: 2, now: 0.61))
        XCTAssertNil(a.tick(now: 0.7))
        XCTAssertEqual(a.tick(now: 0.86), 2)
    }

    func testAckEvery256Frames() {
        var a = AckScheduler(now: 0)
        for s in 1 ..< 256 { XCTAssertNil(a.record(seq: UInt64(s), now: 0)) }
        XCTAssertEqual(a.record(seq: 256, now: 0), 256)
        XCTAssertEqual(a.lastSent, 256)
    }
}
