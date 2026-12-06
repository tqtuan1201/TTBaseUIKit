//
//  EnvelopeTests.swift
//  TTBaseUIKitTests/DebugBridge — chunking (EC-11), eviction, HMAC rules, seq gate
//

import CryptoKit
import XCTest
@testable import TTBaseUIKit

final class EnvelopeTests: XCTestCase {
    private let key = SymmetricKey(data: Data(repeating: 0x42, count: 32))

    private func roundTrip(_ message: WireMessage, link: WireLink = .usb, key: SymmetricKey? = nil,
                           chunkId: UInt64 = 1) throws -> WireMessage? {
        var seq: UInt64 = 0
        let frames = try WireCodec.encode(message, link: link, key: key, nextSeq: { seq += 1; return seq }, chunkId: chunkId)
        var reader = WireReader()
        var out: WireMessage?
        for (i, bytes) in frames.enumerated() {
            let m = try reader.read(WireCodec.decode(bytes, link: link, key: key))
            if i < frames.count - 1 { XCTAssertNil(m) } else { out = m }
        }
        return out
    }

    /// EC-11: a payload larger than 16 MiB is split, every envelope stays under the limit, and it reassembles.
    func testChunkOver16MiB() throws {
        var body = Data(count: WireLimits.maxPayload + 1_000_000)
        body.withUnsafeMutableBytes { raw in
            var g = SystemRandomNumberGenerator()
            for i in 0 ..< raw.count { raw[i] = UInt8.random(in: 0 ... 255, using: &g) }
        }
        let msg = WireMessage(type: .apiLog, body: body)
        let pieces = WireCodec.pieces(for: msg, chunkId: 9)
        XCTAssertEqual(pieces.count, 2)
        XCTAssertTrue(pieces.allSatisfy { $0.payload.count <= WireLimits.maxPayload })
        XCTAssertTrue(pieces[0].flags.contains(.chunk))
        XCTAssertFalse(pieces[0].flags.contains(.lastChunk))
        XCTAssertTrue(pieces[1].flags.isSuperset(of: [.chunk, .lastChunk]))

        let back = try XCTUnwrap(try roundTrip(msg, chunkId: 9))
        XCTAssertEqual(back.body, body)
    }

    func testCompressibleChunkedReplayRoundTrip() throws {
        let body = Data(String(repeating: "abcdefgh", count: 4000).utf8) // 32 000 bytes
        let replay = WireMessage.Replay(originSessionId: UUID(), originSeq: 77)
        let msg = WireMessage(type: .consoleLog, body: body, replay: replay)
        let pieces = WireCodec.pieces(for: msg, chunkId: 3, maxChunkData: 10_000)
        XCTAssertEqual(pieces.count, 4)
        XCTAssertTrue(pieces.allSatisfy { $0.flags.contains(.replay) })
        // Pieces over 4096 bytes compress; the 2 000-byte tail stays raw (§3.2 step 3).
        XCTAssertTrue(pieces.dropLast().allSatisfy { $0.flags.contains(.deflate) })
        XCTAssertFalse(pieces[3].flags.contains(.deflate))

        var reader = WireReader()
        var result: WireMessage?
        for (i, p) in pieces.enumerated() {
            let bytes = try WireCodec.seal(type: .consoleLog, flags: p.flags, seq: UInt64(i + 1), payload: p.payload, link: .usb, key: nil)
            result = try reader.read(WireCodec.decode(bytes, link: .usb, key: nil))
        }
        XCTAssertEqual(result?.body, body)
        XCTAssertEqual(result?.replay, replay)
    }

    func testScreenshotNeverCompressed() {
        let body = Data(repeating: 0, count: 50_000)
        let pieces = WireCodec.pieces(for: WireMessage(type: .screenshotChunk, body: body))
        XCTAssertFalse(pieces[0].flags.contains(.deflate))
    }

    func testIncompressibleNotDeflated() {
        var g = SystemRandomNumberGenerator()
        let body = Data((0 ..< 8000).map { _ in UInt8.random(in: 0 ... 255, using: &g) })
        let pieces = WireCodec.pieces(for: WireMessage(type: .apiLog, body: body))
        XCTAssertFalse(pieces[0].flags.contains(.deflate))
    }

    func testEvictsOldestAssembly() throws {
        var reader = WireReader()
        func first(_ id: UInt64) throws {
            var p = Data(); p.append(UInt64BE: id); p.append(UInt32BE: 0); p.append(Data([1, 2, 3]))
            let bytes = try WireCodec.seal(type: .apiLog, flags: [.chunk], seq: id, payload: p, link: .usb, key: nil)
            XCTAssertNil(try reader.read(WireCodec.parse(bytes)))
        }
        try first(1)
        try first(2)
        XCTAssertEqual(reader.assemblingCount, 2)
        try first(3)
        XCTAssertEqual(reader.assemblingCount, 2)

        // id 1 was evicted: its next piece has no assembly and index ≠ 0 → badChunk.
        var p = Data(); p.append(UInt64BE: 1); p.append(UInt32BE: 1); p.append(Data([4]))
        let bytes = try WireCodec.seal(type: .apiLog, flags: [.chunk, .lastChunk], seq: 9, payload: p, link: .usb, key: nil)
        XCTAssertThrowsError(try reader.read(WireCodec.parse(bytes))) { XCTAssertEqual($0 as? WireError, .badChunk) }
    }

    func testOutOfOrderChunkRejected() throws {
        var reader = WireReader()
        var p = Data(); p.append(UInt64BE: 5); p.append(UInt32BE: 1); p.append(Data([1]))
        let bytes = try WireCodec.seal(type: .apiLog, flags: [.chunk], seq: 1, payload: p, link: .usb, key: nil)
        XCTAssertThrowsError(try reader.read(WireCodec.parse(bytes))) { XCTAssertEqual($0 as? WireError, .badChunk) }
    }

    func testShortReplayHeaderRejected() throws {
        var reader = WireReader()
        let bytes = try WireCodec.seal(type: .consoleLog, flags: [.replay], seq: 1, payload: Data([1, 2, 3]), link: .usb, key: nil)
        XCTAssertThrowsError(try reader.read(WireCodec.parse(bytes))) { XCTAssertEqual($0 as? WireError, .badReplayHeader) }
    }

    func testOversizePayloadRejectedOnSeal() {
        XCTAssertThrowsError(try WireCodec.seal(type: .apiLog, seq: 1, payload: Data(count: WireLimits.maxPayload + 1),
                                                link: .usb, key: nil)) { XCTAssertEqual($0 as? WireError, .tooLarge) }
    }

    // MARK: HMAC rules

    func testHMACRequiredMatrix() {
        let loopbackSigned: [WireType] = [.hello, .helloAck, .resume, .ack, .bye, .command, .commandResult,
                                          .screenshotRequest, .pairRequest, .pairResult]
        for t in WireType.known.keys {
            XCTAssertEqual(t.requiresHMAC(on: .usb), loopbackSigned.contains(t), "\(t) usb")
            XCTAssertEqual(t.requiresHMAC(on: .simulator), loopbackSigned.contains(t), "\(t) sim")
            XCTAssertEqual(t.requiresHMAC(on: .lan), t != .relayHello, "\(t) lan")
            XCTAssertEqual(t.requiresHMAC(on: .relay), t != .relayHello, "\(t) relay")
        }
    }

    func testSealWithoutKeyWhenRequiredThrows() {
        XCTAssertThrowsError(try WireCodec.seal(type: .command, seq: 1, payload: Data("{}".utf8), link: .usb, key: nil)) {
            XCTAssertEqual($0 as? WireError, .missingKey)
        }
    }

    func testSignedFrameNeedsKeyToVerify() throws {
        let bytes = try WireCodec.seal(type: .heartbeat, seq: 1, payload: Data("{}".utf8), link: .usb, key: key, sign: true)
        XCTAssertThrowsError(try WireCodec.decode(bytes, link: .usb, key: nil)) { XCTAssertEqual($0 as? WireError, .missingKey) }
        XCTAssertNoThrow(try WireCodec.decode(bytes, link: .usb, key: key))
        let other = SymmetricKey(data: Data(repeating: 1, count: 32))
        XCTAssertThrowsError(try WireCodec.decode(bytes, link: .usb, key: other)) { XCTAssertEqual($0 as? WireError, .badHmac) }
    }

    func testOversizeLengthRejectedOnParse() {
        var bytes = Data([0x11, 0x00, 0x01])
        Varint.encode(UInt64(WireLimits.maxPayload + 1), into: &bytes)
        XCTAssertThrowsError(try WireCodec.parse(bytes)) { XCTAssertEqual($0 as? WireError, .tooLarge) }
    }

    func testDecompressBomb() {
        let bomb = Deflate.compress(Data(count: WireLimits.maxPayload + 1024))!
        XCTAssertNil(Deflate.decompress(bomb, limit: WireLimits.maxPayload))
    }

    // MARK: SeqGate / SeqCounter

    func testSeqGate() {
        var gate = SeqGate()
        XCTAssertEqual(gate.check(type: .hello, seq: 0, handshakeComplete: false), .handshake)
        XCTAssertEqual(gate.check(type: .hello, seq: 3, handshakeComplete: false), .dropBadSeq)
        XCTAssertEqual(gate.check(type: .bye, seq: 0, handshakeComplete: false), .handshake)
        XCTAssertEqual(gate.check(type: .bye, seq: 0, handshakeComplete: true), .dropBadSeq)
        XCTAssertEqual(gate.check(type: .heartbeat, seq: 0, handshakeComplete: true), .dropBadSeq)
        XCTAssertEqual(gate.check(type: .heartbeat, seq: 1, handshakeComplete: true), .accept)
        XCTAssertEqual(gate.check(type: .heartbeat, seq: 1, handshakeComplete: true), .dropStale)
        XCTAssertEqual(gate.check(type: .consoleLog, seq: 5, handshakeComplete: true), .accept)
        XCTAssertEqual(gate.check(type: .consoleLog, seq: 4, handshakeComplete: true), .dropStale)
        XCTAssertEqual(gate.maxSeqAccepted, 5)
    }

    func testSeqCounter() {
        var c = SeqCounter()
        XCTAssertEqual(c.seq(for: .hello, handshakeComplete: false), 0)
        XCTAssertEqual(c.seq(for: .bye, handshakeComplete: false), 0)
        XCTAssertEqual(c.seq(for: .heartbeat, handshakeComplete: true), 1)
        XCTAssertEqual(c.seq(for: .bye, handshakeComplete: true), 2)
        XCTAssertEqual(c.last, 2)
    }
}
