//
//  SendSchedulerTests.swift
//  TTBaseUIKitTests/DebugBridge — 2-TECH_DESIGN.md §4.2
//

import XCTest
@testable import TTBaseUIKit

final class SendSchedulerTests: XCTestCase {
    func testControlNotStarvedUnderFlood() {
        var s = SendScheduler()
        for _ in 0 ..< 500 { s.enqueue(Data(count: 60_000), lane: .data) }
        s.enqueueMedia([Data(count: 500_000)])

        // Data fills the 2 MiB control-channel budget.
        var inFlight: [SendScheduler.Item] = []
        while let item = s.next() { inFlight.append(item) }
        XCTAssertLessThanOrEqual(s.inFlightControl, SendScheduler.controlChannelLimit)

        // A command result arrives while the pipe is full of logs: it jumps the data queue.
        let id = s.enqueue(Data(count: 100), lane: .control)
        let next = s.next()
        XCTAssertEqual(next?.id, id)
        XCTAssertEqual(next?.lane, .control)

        // After completions, data resumes in order.
        for item in inFlight { s.completed(item) }
        XCTAssertEqual(s.next()?.lane, .data)
    }

    func testPriorityOrder() {
        var s = SendScheduler()
        s.enqueueMedia([Data([3])])
        s.enqueue(Data([2]), lane: .data)
        s.enqueue(Data([1]), lane: .control)
        XCTAssertEqual(s.next()?.lane, .control)
        XCTAssertEqual(s.next()?.lane, .data)
        XCTAssertEqual(s.next()?.lane, .media)
        XCTAssertNil(s.next())
        XCTAssertTrue(s.isIdle)
    }

    func testMediaKeepsNewestFrameOnly() {
        var s = SendScheduler()
        s.enqueueMedia([Data([1])])
        s.enqueueMedia([Data([2])])
        s.enqueueMedia([Data([3]), Data([4])])
        XCTAssertEqual(s.droppedMediaFrames, 2)
        XCTAssertEqual(s.next()?.bytes, Data([3]))
        // A frame already started is finished before a newer one.
        s.enqueueMedia([Data([5])])
        XCTAssertEqual(s.next()?.bytes, Data([4]))
        XCTAssertEqual(s.next()?.bytes, Data([5]))
    }

    func testMediaBudget() {
        var s = SendScheduler()
        s.enqueueMedia((0 ..< 5).map { _ in Data(count: 3 * 1024 * 1024) })
        XCTAssertNotNil(s.next())
        XCTAssertNotNil(s.next())
        XCTAssertNil(s.next(), "third 3 MiB piece exceeds the 8 MiB media budget")
        XCTAssertLessThanOrEqual(s.inFlightMedia, SendScheduler.mediaChannelLimit)
    }

    func testOversizeItemGoesWhenIdle() {
        var s = SendScheduler()
        s.enqueue(Data(count: 3 * 1024 * 1024), lane: .data)
        XCTAssertNotNil(s.next())
    }

    func testResetKeepsData() {
        var s = SendScheduler()
        s.enqueue(Data([1]), lane: .data)
        s.enqueue(Data([2]), lane: .control)
        s.enqueueMedia([Data([3])])
        _ = s.next()
        s.reset(keepData: true)
        XCTAssertEqual(s.inFlightControl, 0)
        XCTAssertEqual(s.next()?.lane, .data)
        XCTAssertNil(s.next())
    }

    func testLaneForType() {
        XCTAssertEqual(SendScheduler.Lane(for: .consoleLog), .data)
        XCTAssertEqual(SendScheduler.Lane(for: .apiLog), .data)
        XCTAssertEqual(SendScheduler.Lane(for: .screenshotChunk), .media)
        XCTAssertEqual(SendScheduler.Lane(for: .commandResult), .control)
        XCTAssertEqual(SendScheduler.Lane(for: .heartbeat), .control)
    }

    // MARK: LogBatcher

    private func record(_ i: Int, size: Int = 10) -> Wire.ConsoleRecord {
        Wire.ConsoleRecord(level: .info, message: "\(i)" + String(repeating: "x", count: size), ts: Int64(i))
    }

    func testBatcherFlushesAfter50ms() throws {
        var b = LogBatcher()
        XCTAssertNil(try b.append(record(1), now: 0))
        XCTAssertNil(try b.append(record(2), now: 0.01))
        XCTAssertNil(b.flushIfDue(now: 0.04))
        let body = try XCTUnwrap(b.flushIfDue(now: 0.05))
        let records = try Wire.decode([Wire.ConsoleRecord].self, from: body)
        XCTAssertEqual(records, [record(1), record(2)])
        XCTAssertTrue(b.isEmpty)
    }

    func testBatcherSplitsAt64KB() throws {
        var b = LogBatcher()
        var batches: [Data] = []
        for i in 0 ..< 100 {
            if let full = try b.append(record(i, size: 1000), now: 0) { batches.append(full) }
        }
        if let rest = b.flush() { batches.append(rest) }
        XCTAssertGreaterThan(batches.count, 1)
        XCTAssertTrue(batches.allSatisfy { $0.count <= LogBatcher.maxBytes })
        let all = try batches.flatMap { try Wire.decode([Wire.ConsoleRecord].self, from: $0) }
        XCTAssertEqual(all.map(\.ts), (0 ..< 100).map(Int64.init))
    }
}
