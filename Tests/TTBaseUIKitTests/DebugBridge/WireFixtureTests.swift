//
//  WireFixtureTests.swift
//  TTBaseUIKitTests/DebugBridge — golden frames in Protocol/fixtures (AC-34, PROTOCOL.md §3)
//

import CryptoKit
import XCTest
@testable import TTBaseUIKit

final class WireFixtureTests: XCTestCase {
    func testFixturesLoad() throws {
        let all = try FixtureStore.all()
        XCTAssertGreaterThanOrEqual(all.count, 28, "fixtures missing")
    }

    // MARK: Error fixtures (9x)

    func testErrorFixturesThrowExpectedError() throws {
        let errors = try FixtureStore.all().filter { $0.expectError != nil }
        XCTAssertFalse(errors.isEmpty)
        for f in errors {
            XCTAssertThrowsError(try WireCodec.decode(f.bytes, link: f.link, key: f.key), f.name) { error in
                XCTAssertEqual((error as? WireError)?.rawValue, f.expectError, f.name)
            }
        }
    }

    // MARK: OK fixtures — decode

    func testOkFixturesDecode() throws {
        for f in try FixtureStore.all() where f.expectError == nil && f.chunk == nil {
            let frame = try WireCodec.decode(f.bytes, link: f.link, key: f.key)
            XCTAssertEqual(frame.type.rawValue, f.type, f.name)
            XCTAssertEqual(frame.flags.rawValue, f.flags, f.name)
            XCTAssertEqual(frame.seq, f.seq, f.name)

            var reader = WireReader()
            let msg = try XCTUnwrap(try reader.read(frame), f.name)
            XCTAssertEqual(msg.replay, f.replay, f.name)
            if f.payloadHex != nil {
                XCTAssertEqual(msg.body, f.expectedBody, f.name)
            } else {
                XCTAssertJSONEqual(msg.body, f.expectedBody, f.name)
            }
        }
    }

    /// Bodies decode into the Swift payload types and re-encode to the same bytes (canonical JSON).
    func testTypedPayloadRoundTrip() throws {
        for f in try FixtureStore.all() where f.expectError == nil && f.chunk == nil {
            let frame = try WireCodec.decode(f.bytes, link: f.link, key: f.key)
            var reader = WireReader()
            let body = try XCTUnwrap(try reader.read(frame)).body
            let reencoded: Data
            switch frame.type {
            case .hello: reencoded = try Wire.encode(Wire.decode(Wire.Hello.self, from: body))
            case .helloAck: reencoded = try Wire.encode(Wire.decode(Wire.HelloAck.self, from: body))
            case .resume: reencoded = try Wire.encode(Wire.decode(Wire.Resume.self, from: body))
            case .heartbeat: reencoded = try Wire.encode(Wire.decode(Wire.Heartbeat.self, from: body))
            case .bye: reencoded = try Wire.encode(Wire.decode(Wire.Bye.self, from: body))
            case .consoleLog: reencoded = try Wire.encode(Wire.decode([Wire.ConsoleRecord].self, from: body))
            case .apiLog: reencoded = try Wire.encode(Wire.decode(Wire.APILog.self, from: body))
            case .perfMetrics: reencoded = try Wire.encode(Wire.decode(Wire.PerfMetrics.self, from: body))
            case .command: reencoded = try Wire.encode(Wire.decode(Wire.Command.self, from: body))
            case .commandResult: reencoded = try Wire.encode(Wire.decode(Wire.CommandResult.self, from: body))
            case .pairRequest: reencoded = try Wire.encode(Wire.decode(Wire.PairRequest.self, from: body))
            case .ack, .heartbeatAck:
                reencoded = Wire.varintPayload(try Wire.readVarintPayload(body))
            case .screenshotChunk:
                let (header, jpeg) = try ScreenshotChunkHeader.decode(body)
                reencoded = header.encode(jpeg: jpeg)
            default:
                XCTFail("no typed round-trip for \(frame.type) in \(f.name)"); continue
            }
            XCTAssertEqual(String(decoding: reencoded, as: UTF8.self), String(decoding: body, as: UTF8.self), f.name)
            XCTAssertEqual(reencoded, body, f.name)
        }
    }

    func testAckValue() throws {
        let f = try FixtureStore.named("06-ack")
        let frame = try WireCodec.decode(f.bytes, link: f.link, key: f.key)
        XCTAssertEqual(try Wire.readVarintPayload(frame.payload), 18201)
    }

    func testScreenshotHeader() throws {
        let f = try FixtureStore.named("20-screenshotChunk")
        let frame = try WireCodec.decode(f.bytes, link: f.link, key: f.key)
        let (header, jpeg) = try ScreenshotChunkHeader.decode(frame.payload)
        XCTAssertEqual(header.width, 390)
        XCTAssertEqual(header.height, 844)
        XCTAssertEqual(jpeg.prefix(2), Data([0xFF, 0xD8]))
    }

    // MARK: OK fixtures — encode

    /// pieces + seal reproduce the exact bytes for every `encodeExact` fixture.
    func testEncodeExact() throws {
        for f in try FixtureStore.all() where f.expectError == nil && f.encodeExact && f.chunk == nil {
            let frame = try WireCodec.decode(f.bytes, link: f.link, key: f.key)
            var reader = WireReader()
            let msg = try XCTUnwrap(try reader.read(frame))
            let pieces = WireCodec.pieces(for: msg)
            XCTAssertEqual(pieces.count, 1, f.name)
            let p = try XCTUnwrap(pieces.first)
            let sealed = try WireCodec.seal(type: msg.type, flags: p.flags, seq: f.seq, payload: p.payload,
                                            link: f.link, key: f.key, sign: frame.flags.contains(.hmac))
            XCTAssertEqual(sealed.hexString, f.bytes.hexString, f.name)
        }
    }

    func testDeflateFixtureRoundTrip() throws {
        let f = try FixtureStore.named("13-consoleLog-deflate")
        let frame = try WireCodec.decode(f.bytes, link: f.link, key: f.key)
        XCTAssertTrue(frame.flags.contains(.deflate))
        var reader = WireReader()
        let msg = try XCTUnwrap(try reader.read(frame))
        XCTAssertGreaterThan(msg.body.count, WireLimits.compressThreshold)

        let pieces = WireCodec.pieces(for: WireMessage(type: .consoleLog, body: msg.body))
        XCTAssertEqual(pieces.count, 1)
        XCTAssertTrue(pieces[0].flags.contains(.deflate))
        let sealed = try WireCodec.seal(type: .consoleLog, flags: pieces[0].flags, seq: 301,
                                        payload: pieces[0].payload, link: .usb, key: nil)
        var reader2 = WireReader()
        let back = try XCTUnwrap(try reader2.read(WireCodec.decode(sealed, link: .usb, key: nil)))
        XCTAssertEqual(back.body, msg.body)
    }

    // MARK: Chunk pair 31 + 32

    func testChunkPairDecodes() throws {
        let c0 = try FixtureStore.named("31-chunk-0")
        let c1 = try FixtureStore.named("32-chunk-1-last")
        var reader = WireReader()
        XCTAssertNil(try reader.read(WireCodec.decode(c0.bytes, link: c0.link, key: c0.key)))
        XCTAssertEqual(reader.assemblingCount, 1)
        let msg = try XCTUnwrap(try reader.read(WireCodec.decode(c1.bytes, link: c1.link, key: c1.key)))
        XCTAssertEqual(msg.type, .apiLog)
        XCTAssertEqual(String(decoding: msg.body, as: UTF8.self), #"{"a":1}"#)
        XCTAssertEqual(reader.assemblingCount, 0)
    }

    func testChunkPairEncodesExactly() throws {
        let c0 = try FixtureStore.named("31-chunk-0")
        let c1 = try FixtureStore.named("32-chunk-1-last")
        let pieces = WireCodec.pieces(for: WireMessage(type: .apiLog, body: Data(#"{"a":1}"#.utf8)),
                                      chunkId: 7, maxChunkData: 5)
        XCTAssertEqual(pieces.count, 2)
        let s0 = try WireCodec.seal(type: .apiLog, flags: pieces[0].flags, seq: 400, payload: pieces[0].payload, link: .usb, key: nil)
        let s1 = try WireCodec.seal(type: .apiLog, flags: pieces[1].flags, seq: 401, payload: pieces[1].payload, link: .usb, key: nil)
        XCTAssertEqual(s0.hexString, c0.bytes.hexString)
        XCTAssertEqual(s1.hexString, c1.bytes.hexString)
    }
}
