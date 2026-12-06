//
//  FacadeTests.swift
//  TTBaseUIKitTests/DebugBridge — B1: public facade, state stream, pairing parse, capture builders
//

import Foundation
import XCTest
@testable import TTBaseUIKit

final class FacadeTests: XCTestCase {
    private var runtime: BridgeRuntime!
    private var keychain: MemoryKeychain!

    override func setUp() {
        super.setUp()
        keychain = MemoryKeychain()
        runtime = BridgeRuntime(opensListener: false, store: PairingStore(backend: keychain))
        runtime.toastPresenter = nil
    }

    // MARK: Config

    func testConfigDefaultsAndClamp() {
        let c = TTDebugBridge.Config()
        XCTAssertTrue(c.lan)
        XCTAssertNil(c.relay)
        XCTAssertEqual(c.maxInlineBody, 256 * 1024)
        XCTAssertEqual(c.ringBufferBytes, 10 * 1024 * 1024)
        XCTAssertEqual(c.portRange, 47810 ... 47825)

        let clamped = TTDebugBridge.Config(maxInlineBody: -5, ringBufferBytes: 10)
        XCTAssertEqual(clamped.maxInlineBody, 0)
        XCTAssertEqual(clamped.ringBufferBytes, 64 * 1024)
    }

    // MARK: State

    func testStateStreamYieldsCurrentThenChanges() async {
        let stream = runtime.makeStateStream()
        var it = stream.makeAsyncIterator()
        let first = await it.next()
        XCTAssertEqual(first, .idle)

        runtime.setState(.listening(port: 47810))
        let second = await it.next()
        XCTAssertEqual(second, .listening(port: 47810))

        // Same state twice is not re-sent.
        runtime.setState(.listening(port: 47810))
        runtime.setState(.idle)
        let third = await it.next()
        XCTAssertEqual(third, .idle)
    }

    func testStopReturnsToIdle() {
        runtime.start(TTDebugBridge.Config())
        XCTAssertTrue(runtime.isStarted)
        runtime.setState(.listening(port: 47811))
        runtime.stop()
        XCTAssertFalse(runtime.isStarted)
        XCTAssertEqual(runtime.state, .idle)
    }

    // MARK: Records

    func testRecordsDroppedWithoutSinkOrWhenStopped() {
        let box = RecordBox()
        XCTAssertFalse(runtime.acceptsRecords)

        runtime.install(sink: { box.append($0) })
        XCTAssertFalse(runtime.acceptsRecords, "not started")
        ConsoleCapture.record("x", level: .info, subsystem: nil, category: nil, file: "A.swift", line: 1, runtime: runtime)
        XCTAssertEqual(box.count, 0)

        runtime.start(TTDebugBridge.Config())
        XCTAssertTrue(runtime.acceptsRecords)
        ConsoleCapture.record("x", level: .info, subsystem: nil, category: nil, file: "A.swift", line: 1, runtime: runtime)
        APICapture.record(.init(method: "get", url: "https://a.b"), maxInlineBody: 10, runtime: runtime)
        XCTAssertEqual(box.count, 2)

        runtime.stop()
        ConsoleCapture.record("x", level: .info, subsystem: nil, category: nil, file: "A.swift", line: 1, runtime: runtime)
        XCTAssertEqual(box.count, 2)
    }

    func testConsoleMakeRecord() {
        let now = Date(timeIntervalSince1970: 1_700_000_000.123)
        let r = ConsoleCapture.makeRecord("hello", level: .warning, subsystem: "net", category: "auth",
                                          file: "MyApp/Features/Login.swift", line: 42, now: now)
        XCTAssertEqual(r.message, "hello")
        XCTAssertEqual(r.level, .warning)
        XCTAssertEqual(r.subsystem, "net")
        XCTAssertEqual(r.category, "auth")
        XCTAssertEqual(r.file, "Login.swift")
        XCTAssertEqual(r.line, 42)
        XCTAssertEqual(r.ts, Wire.nowMs(now))
    }

    func testLogLevelsMatchWire() {
        XCTAssertEqual(TTDebugBridge.LogLevel.allCases.map(\.rawValue),
                       Wire.ConsoleRecord.Level.allCases.map(\.rawValue))
    }

    // MARK: API capture

    func testAPIMakeLogNoTruncation() {
        let rec = TTDebugBridge.APIRecord(method: "post", url: "https://api.example.com/x",
                                          requestHeaders: ["A": "1"], requestBody: Data("abc".utf8),
                                          status: 201, responseHeaders: ["B": "2"], responseBody: Data("ok".utf8),
                                          duration: 0.1234)
        let log = APICapture.makeLog(rec, maxInlineBody: 1024)
        XCTAssertEqual(log.method, "POST")
        XCTAssertEqual(log.durationMs, 123)
        XCTAssertFalse(log.truncated)
        XCTAssertNil(log.fullSize)
        XCTAssertEqual(log.reqBody, Data("abc".utf8))
        XCTAssertEqual(log.resBody, Data("ok".utf8))
        XCTAssertEqual(log.status, 201)
        XCTAssertEqual(log.id, rec.id)
    }

    /// Credentials never reach the ring file or the wire unless the app opts out.
    func testAPIMakeLogRedactsCredentialHeadersByDefault() {
        let rec = TTDebugBridge.APIRecord(method: "GET", url: "https://a.b",
                                          requestHeaders: ["Authorization": "Bearer t", "Accept": "json",
                                                           "COOKIE": "s=1", "X-Api-Key": "k"],
                                          status: 200, responseHeaders: ["Set-Cookie": "s=2", "ETag": "e"])
        let log = APICapture.makeLog(rec, maxInlineBody: 1024)
        XCTAssertEqual(log.reqHeaders["Authorization"], APICapture.redactedValue)
        XCTAssertEqual(log.reqHeaders["COOKIE"], APICapture.redactedValue)
        XCTAssertEqual(log.reqHeaders["X-Api-Key"], APICapture.redactedValue)
        XCTAssertEqual(log.reqHeaders["Accept"], "json")
        XCTAssertEqual(log.resHeaders?["Set-Cookie"], APICapture.redactedValue)
        XCTAssertEqual(log.resHeaders?["ETag"], "e")

        let open = APICapture.makeLog(rec, maxInlineBody: 1024,
                                      redactedHeaders: TTDebugBridge.Config(redactedHeaders: []).redactedHeaders)
        XCTAssertEqual(open.reqHeaders["Authorization"], "Bearer t")
        XCTAssertEqual(TTDebugBridge.Config(redactedHeaders: ["X-Token"]).redactedHeaders, ["x-token"])
    }

    func testAPIMakeLogTruncatesAtLimit() {
        let big = Data(repeating: 0x41, count: 5000)
        let rec = TTDebugBridge.APIRecord(method: "GET", url: "https://a.b", requestBody: Data("q".utf8),
                                          status: 200, responseBody: big)
        let log = APICapture.makeLog(rec, maxInlineBody: 1000)
        XCTAssertTrue(log.truncated)
        XCTAssertEqual(log.fullSize, 5000)
        XCTAssertEqual(log.resBody?.count, 1000)
        XCTAssertEqual(log.reqBody, Data("q".utf8))
        XCTAssertNil(log.durationMs)
    }

    /// §4.2 / Config default: bodies above 256 KB are cut, `fullSize` keeps the real size.
    func testTruncatesAt256KB() {
        let limit = TTDebugBridge.Config().maxInlineBody
        XCTAssertEqual(limit, 256 * 1024)
        let rec = TTDebugBridge.APIRecord(method: "GET", url: "https://a.b", requestBody: Data(count: limit),
                                          status: 200, responseBody: Data(count: limit + 1))
        let log = APICapture.makeLog(rec, maxInlineBody: limit)
        XCTAssertTrue(log.truncated)
        XCTAssertEqual(log.reqBody?.count, limit, "exactly the limit is kept whole")
        XCTAssertEqual(log.resBody?.count, limit)
        XCTAssertEqual(log.fullSize, limit + 1)
    }

    func testCutEdges() {
        XCTAssertNil(APICapture.cut(nil, limit: 4).data)
        XCTAssertFalse(APICapture.cut(Data([1, 2, 3, 4]), limit: 4).truncated)
        let r = APICapture.cut(Data([1, 2, 3, 4, 5]), limit: 4)
        XCTAssertTrue(r.truncated)
        XCTAssertEqual(r.data, Data([1, 2, 3, 4]))
        XCTAssertEqual(APICapture.cut(Data([1]), limit: 0).data, Data())
    }

    // MARK: Pairing

    private var pairRow: [String: Any] { FixtureStore.vectors["pairURI"] as! [String: Any] }

    func testPairFromQRStoresMac() throws {
        let expiresAt = (pairRow["expiresAt"] as! NSNumber).int64Value
        let now = Date(timeIntervalSince1970: TimeInterval(expiresAt - 60))
        let mac = try runtime.pair(fromQR: "  \(pairRow["uri"] as! String)\n", now: now)
        XCTAssertEqual(mac.macId, UUID(uuidString: pairRow["macId"] as! String))
        XCTAssertEqual(mac.macName, "Dev MacBook")
        XCTAssertEqual(runtime.pairedMacs, [mac])
        // AC-26: the secret from the QR is what the Keychain keeps, under the Mac's id.
        let stored = keychain.stored(service: PairingStore.pairingService)
        XCTAssertEqual(Array(stored.keys), [mac.macId.uuidString])
        XCTAssertEqual(runtime.store.secret(for: mac.macId)?.count, SessionCrypto.secretSize)

        runtime.unpair(macId: mac.macId)
        XCTAssertTrue(runtime.pairedMacs.isEmpty)
        XCTAssertTrue(keychain.stored(service: PairingStore.pairingService).isEmpty)
    }

    func testPairFromQRErrors() {
        let expiresAt = (pairRow["expiresAt"] as! NSNumber).int64Value
        let after = Date(timeIntervalSince1970: TimeInterval(expiresAt + 1))
        XCTAssertThrowsError(try runtime.pair(fromQR: pairRow["uri"] as! String, now: after)) {
            XCTAssertEqual($0 as? TTDebugBridge.PairError, .expired)
        }
        XCTAssertThrowsError(try runtime.pair(fromQR: "https://example.com")) {
            XCTAssertEqual($0 as? TTDebugBridge.PairError, .invalidCode)
        }
        let v9 = (pairRow["uri"] as! String).replacingOccurrences(of: "v=1", with: "v=9")
        XCTAssertThrowsError(try runtime.pair(fromQR: v9, now: after.addingTimeInterval(-120))) {
            XCTAssertEqual($0 as? TTDebugBridge.PairError, .unsupportedVersion)
        }
        XCTAssertTrue(runtime.pairedMacs.isEmpty)
    }
}

private final class RecordBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [BridgeRuntime.Record] = []
    func append(_ r: BridgeRuntime.Record) { lock.lock(); items.append(r); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return items.count }
}
