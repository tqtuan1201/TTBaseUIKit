//
//  RingBufferTests.swift
//  TTBaseUIKitTests/DebugBridge — B2: crash replay (AC-16), CRC / header damage (EC-5), wrap
//

import Foundation
import XCTest
@testable import TTBaseUIKit

final class RingBufferTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RingBufferTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func payload(_ i: Int, size: Int = 32) -> Data {
        Data((0 ..< size).map { UInt8(truncatingIfNeeded: $0 &+ i) })
    }

    // MARK: CRC

    func testCRC32KnownVector() {
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(CRC32.checksum(Data()), 0)
    }

    // MARK: Basics

    func testAppendReadAck() throws {
        let sid = UUID()
        let ring = try RingBuffer(creating: dir.appendingPathComponent("a.ring"), capacity: 64 * 1024, sessionId: sid)
        XCTAssertEqual(ring.sessionId, sid)
        XCTAssertEqual(ring.capacity, 64 * 1024)
        XCTAssertEqual(ring.append((1 ... 5).map { .init(seq: UInt64($0), type: 3, payload: payload($0)) }), 5)
        XCTAssertEqual(ring.count, 5)
        XCTAssertEqual(ring.lastSeq, 5)
        XCTAssertTrue(ring.hasUnacked)

        XCTAssertEqual(ring.records().map(\.seq), [1, 2, 3, 4, 5])
        XCTAssertEqual(ring.records(after: 3).map(\.seq), [4, 5])
        XCTAssertEqual(ring.records(after: 3).first?.payload, payload(4))
        XCTAssertEqual(ring.records(after: 3).first?.type, 3)

        ring.ack(5)
        XCTAssertFalse(ring.hasUnacked)
        ring.ack(2) // never goes back
        XCTAssertEqual(ring.ackedSeq, 5)
        ring.ack(99) // clamped to lastSeq
        XCTAssertEqual(ring.ackedSeq, 5)
    }

    /// B5: the sender reads the ring a slice at a time.
    func testSliceReadsAndCountAfter() throws {
        let ring = try RingBuffer(creating: dir.appendingPathComponent("s.ring"), capacity: 64 * 1024, sessionId: UUID())
        XCTAssertEqual(ring.append((1 ... 6).map { .init(seq: UInt64($0), type: 3, payload: payload($0, size: 100)) }), 6)
        XCTAssertEqual(ring.records(after: 0, maxBytes: 250).map(\.seq), [1, 2, 3], "stops once 250 bytes are read")
        XCTAssertEqual(ring.records(after: 2, maxBytes: 1).map(\.seq), [3], "always at least one")
        XCTAssertEqual(ring.records(after: 6, maxBytes: 1_000), [])
        XCTAssertEqual(ring.count(after: 0), 6)
        XCTAssertEqual(ring.count(after: 4), 2)
        XCTAssertEqual(ring.count(after: 6), 0)
    }

    func testCapacityClampedToMinimum() throws {
        let ring = try RingBuffer(creating: dir.appendingPathComponent("s.ring"), capacity: 10, sessionId: UUID())
        XCTAssertEqual(ring.capacity, RingBuffer.minCapacity)
    }

    func testOversizedRecordRejected() throws {
        let ring = try RingBuffer(creating: dir.appendingPathComponent("o.ring"), capacity: 64 * 1024, sessionId: UUID())
        XCTAssertFalse(ring.append(seq: 1, type: 1, payload: Data(count: ring.maxPayload + 1)))
        XCTAssertEqual(ring.droppedRecords, 1)
        XCTAssertTrue(ring.append(seq: 2, type: 1, payload: Data(count: ring.maxPayload)))
        XCTAssertEqual(ring.records().map(\.seq), [2])
    }

    // MARK: Wrap

    func testWrapOverwritesOldestAndCountsUnackedDrops() throws {
        let ring = try RingBuffer(creating: dir.appendingPathComponent("w.ring"), capacity: 64 * 1024, sessionId: UUID())
        // 1 KB records: ~63 fit. Write 300 → several laps.
        var oldestAtAck = 0
        for i in 1 ... 300 {
            ring.append(seq: UInt64(i), type: 2, payload: payload(i, size: 1000))
            if i == 100 {
                ring.ack(100)
                oldestAtAck = Int(ring.records().first!.seq)
                XCTAssertEqual(ring.droppedRecords, oldestAtAck - 1)
            }
        }
        XCTAssertGreaterThan(ring.wrapCount, 3)
        let all = ring.records()
        XCTAssertEqual(all.count, ring.count)
        XCTAssertEqual(all.last?.seq, 300)
        // Contiguous run ending at 300, every payload intact.
        let first = Int(all.first!.seq)
        XCTAssertEqual(all.map { Int($0.seq) }, Array(first ... 300))
        for r in all { XCTAssertEqual(r.payload, payload(Int(r.seq), size: 1000)) }
        // Dropped before the ack: 1 ..< oldestAtAck. After it, oldestAtAck…100 fell off acked
        // (not counted) and 101 ..< first fell off unacked (counted).
        XCTAssertEqual(ring.droppedRecords, (oldestAtAck - 1) + (first - 1 - 100))
    }

    func testWrapWithVariableSizes() throws {
        let ring = try RingBuffer(creating: dir.appendingPathComponent("v.ring"), capacity: 64 * 1024, sessionId: UUID())
        var expected: [UInt64: Data] = [:]
        for i in 1 ... 2000 {
            let p = payload(i, size: (i * 37) % 3000)
            expected[UInt64(i)] = p
            ring.append(seq: UInt64(i), type: 1, payload: p)
        }
        let all = ring.records()
        XCTAssertEqual(all.count, ring.count)
        XCTAssertEqual(all.last?.seq, 2000)
        XCTAssertEqual(all.map(\.seq), Array(all.first!.seq ... 2000))
        for r in all { XCTAssertEqual(r.payload, expected[r.seq]) }
        XCTAssertEqual(ring.droppedRecords, Int(all.first!.seq) - 1)
    }

    // MARK: Read hint (F1 soak: CPU grew with the ring)

    /// The sender reads a slice, appends more, reads the next slice — across several wraps.
    /// Each slice must equal what a full scan returns.
    func testSliceReadsMatchAFullScanAcrossWraps() throws {
        let ring = try RingBuffer(creating: dir.appendingPathComponent("h.ring"), capacity: 64 * 1024, sessionId: UUID())
        var cursor: UInt64 = 0
        var received: [UInt64] = []
        var next = 1
        for round in 0 ..< 400 {
            for _ in 0 ..< (round % 5 + 1) {
                ring.append(seq: UInt64(next), type: 1, payload: payload(next, size: (next * 53) % 900))
                next += 1
            }
            let expected = ring.records().filter { $0.seq > cursor }
            let slice = ring.records(after: cursor, maxBytes: 600)
            XCTAssertEqual(slice.map(\.seq), Array(expected.prefix(slice.count)).map(\.seq), "round \(round)")
            XCTAssertFalse(slice.isEmpty)
            XCTAssertEqual(ring.count(after: cursor), expected.count)
            for r in slice { XCTAssertEqual(r.payload, payload(Int(r.seq), size: (Int(r.seq) * 53) % 900)) }
            received += slice.map(\.seq)
            cursor = slice.last!.seq
        }
        XCTAssertGreaterThan(ring.wrapCount, 3)
        // Gaps only where the ring overwrote records the reader had not reached.
        XCTAssertEqual(received, received.sorted())
        XCTAssertEqual(Set(received).count, received.count)
        // A read behind the hint (e.g. a replay from an older cursor) still starts at the tail.
        let oldest = ring.records().first!.seq
        XCTAssertEqual(ring.records(after: 0, maxBytes: 1).map(\.seq), [oldest])
        XCTAssertEqual(ring.records(after: oldest).count, ring.count - 1)
    }

    /// A ring whose seqs do not grow (not written by this code, or a reused seq) must not
    /// skip a wanted record that sits before the hint.
    func testUnorderedSeqsFallBackToAFullScan() throws {
        let url = dir.appendingPathComponent("u.ring")
        do {
            let ring = try RingBuffer(creating: url, capacity: 64 * 1024, sessionId: UUID())
            for s: UInt64 in [50, 1, 2] { ring.append(seq: s, type: 1, payload: payload(Int(s))) }
            XCTAssertEqual(ring.records(after: 1).map(\.seq), [50, 2])
            XCTAssertEqual(ring.records(after: 2).map(\.seq), [50])
            ring.close()
        }
        let reopened = try RingBuffer(opening: url)
        XCTAssertEqual(reopened.records(after: 1).map(\.seq), [50, 2])
        XCTAssertEqual(reopened.records(after: 2).map(\.seq), [50])
        XCTAssertEqual(reopened.count(after: 2), 1)
    }

    /// A hint pointing at a record that was then overwritten is ignored.
    func testHintDroppedWithTheRecordItPointsAt() throws {
        let ring = try RingBuffer(creating: dir.appendingPathComponent("d.ring"), capacity: 64 * 1024, sessionId: UUID())
        for i in 1 ... 10 { ring.append(seq: UInt64(i), type: 1, payload: payload(i, size: 1000)) }
        XCTAssertEqual(ring.records(after: 4, maxBytes: 1).map(\.seq), [5]) // hint at 5
        for i in 11 ... 200 { ring.append(seq: UInt64(i), type: 1, payload: payload(i, size: 1000)) }
        let all = ring.records()
        XCTAssertGreaterThan(all.first!.seq, 5)
        XCTAssertEqual(ring.records(after: 5).map(\.seq), all.map(\.seq))
        XCTAssertEqual(ring.count(after: 5), all.count)
    }

    // MARK: Crash replay (AC-16)

    func testReplayAfterCrash() throws {
        let oldSession = UUID()
        do {
            let store = try RingStore(directory: dir, capacity: 64 * 1024, sessionId: oldSession)
            XCTAssertNil(store.prev)
            store.current.append((1 ... 5).map { .init(seq: UInt64($0), type: 4, payload: payload($0)) })
            store.current.ack(2)
            // "Crash": the object goes away without close(); MAP_SHARED pages are in the file.
        }

        let newSession = UUID()
        let store = try RingStore(directory: dir, capacity: 64 * 1024, sessionId: newSession)
        let prev = try XCTUnwrap(store.prev)
        XCTAssertEqual(prev.sessionId, oldSession)
        XCTAssertEqual(prev.ackedSeq, 2)
        XCTAssertEqual(prev.records(after: prev.ackedSeq).map(\.seq), [3, 4, 5])
        XCTAssertEqual(prev.records(after: 4).map(\.payload), [payload(5)])

        XCTAssertEqual(store.current.sessionId, newSession)
        XCTAssertEqual(store.current.count, 0)

        store.discardPrev()
        XCTAssertNil(store.prev)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.prevURL.path))
    }

    func testFullyAckedSessionLeavesNoPrev() throws {
        do {
            let store = try RingStore(directory: dir, capacity: 64 * 1024, sessionId: UUID())
            store.current.append((1 ... 3).map { .init(seq: UInt64($0), type: 4, payload: payload($0)) })
            store.current.ack(3)
            store.close()
        }
        let store = try RingStore(directory: dir, capacity: 64 * 1024, sessionId: UUID())
        XCTAssertNil(store.prev)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.prevURL.path))
    }

    func testPrevSurvivesRestartUntilDiscarded() throws {
        let first = UUID()
        do {
            let store = try RingStore(directory: dir, capacity: 64 * 1024, sessionId: first)
            store.current.append(seq: 1, type: 4, payload: payload(1))
        }
        // Second run: replay not finished, nothing new written.
        do {
            let store = try RingStore(directory: dir, capacity: 64 * 1024, sessionId: UUID())
            XCTAssertEqual(store.prev?.sessionId, first)
        }
        let store = try RingStore(directory: dir, capacity: 64 * 1024, sessionId: UUID())
        XCTAssertEqual(store.prev?.sessionId, first)
        XCTAssertEqual(store.prev?.records().map(\.seq), [1])
    }

    // MARK: Damage (EC-5)

    func testCorruptRecordSkipped() throws {
        let url = dir.appendingPathComponent("current.ring")
        let sid = UUID()
        do {
            let ring = try RingBuffer(creating: url, capacity: 64 * 1024, sessionId: sid)
            ring.append((1 ... 3).map { .init(seq: UInt64($0), type: 1, payload: payload($0)) })
            ring.close()
        }
        // Flip one payload byte of record 2 (header 64 + record 1 [8+9+32] + 8 + 9 + 5).
        let recordSize = RingBuffer.frameOverhead + RingBuffer.bodyOverhead + 32
        try flipByte(in: url, at: RingBuffer.headerSize + recordSize + 17 + 5)

        let ring = try RingBuffer(opening: url)
        XCTAssertEqual(ring.records().map(\.seq), [1, 3])

        // RingStore still replays what is readable.
        ring.close()
        let store = try RingStore(directory: dir, capacity: 64 * 1024, sessionId: UUID())
        XCTAssertEqual(store.prev?.sessionId, sid)
        XCTAssertEqual(store.prev?.records().map(\.seq), [1, 3])
    }

    func testBadHeaderRecreates() throws {
        let url = dir.appendingPathComponent("current.ring")
        do {
            let ring = try RingBuffer(creating: url, capacity: 64 * 1024, sessionId: UUID())
            ring.append(seq: 1, type: 1, payload: payload(1))
            ring.close()
        }
        try flipByte(in: url, at: 0) // magic

        XCTAssertThrowsError(try RingBuffer(opening: url)) {
            XCTAssertEqual($0 as? RingBuffer.OpenError, .badHeader)
        }
        let sid = UUID()
        let store = try RingStore(directory: dir, capacity: 64 * 1024, sessionId: sid)
        XCTAssertNil(store.prev)
        XCTAssertEqual(store.current.sessionId, sid)
        XCTAssertEqual(store.current.count, 0)
        XCTAssertNoThrow(try RingBuffer(opening: url))
    }

    func testTruncatedFileRejected() throws {
        let url = dir.appendingPathComponent("t.ring")
        try Data(repeating: 0, count: 100).write(to: url)
        XCTAssertThrowsError(try RingBuffer(opening: url))
    }

    private func flipByte(in url: URL, at offset: Int) throws {
        var data = try Data(contentsOf: url)
        data[offset] ^= 0xFF
        try data.write(to: url)
    }
}
