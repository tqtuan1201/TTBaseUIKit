//
//  FixtureSupport.swift
//  TTBaseUIKitTests/DebugBridge — loads Protocol/fixtures (golden frames from scripts/gen-wire-fixtures.py)
//

import CryptoKit
import Foundation
import XCTest
@testable import TTBaseUIKit

struct Fixture {
    var name: String
    var meta: [String: Any]
    var bytes: Data

    var context: [String: Any] { meta["context"] as? [String: Any] ?? [:] }
    var frame: [String: Any] { meta["frame"] as? [String: Any] ?? [:] }
    var link: WireLink { WireLink(rawValue: context["link"] as? String ?? "usb") ?? .usb }
    var keyName: String { context["key"] as? String ?? "none" }
    var key: SymmetricKey? { FixtureStore.key(named: keyName) }
    var expectError: String? { (meta["expect"] as? [String: Any])?["error"] as? String }
    var encodeExact: Bool { meta["encodeExact"] as? Bool ?? false }

    var type: UInt8 { UInt8(frame["type"] as? Int ?? -1) }
    var flags: UInt8 { UInt8(frame["flags"] as? Int ?? 0) }
    var seq: UInt64 { (frame["seq"] as? NSNumber)?.uint64Value ?? 0 }
    var payloadJson: Any? { frame["payloadJson"] }
    var payloadHex: String? { frame["payloadHex"] as? String }

    var replay: WireMessage.Replay? {
        guard let r = frame["replay"] as? [String: Any],
              let id = (r["originSessionId"] as? String).flatMap(UUID.init(uuidString:)),
              let seq = (r["originSeq"] as? NSNumber)?.uint64Value else { return nil }
        return .init(originSessionId: id, originSeq: seq)
    }

    var chunk: (chunkId: UInt64, index: UInt32)? {
        guard let c = frame["chunk"] as? [String: Any],
              let id = (c["chunkId"] as? NSNumber)?.uint64Value,
              let idx = (c["index"] as? NSNumber)?.uint32Value else { return nil }
        return (id, idx)
    }

    /// The original (pre-replay-header, pre-chunk, inflated) payload bytes the generator started from.
    var expectedBody: Data {
        if let hex = payloadHex { return Data(hexString: hex)! }
        return try! JSONSerialization.data(withJSONObject: payloadJson!, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    }
}

enum FixtureStore {
    /// `Fixtures/wire` copied into the test bundle (`resources: [.copy("Fixtures")]`), so it also works on a simulator.
    static let directory: URL = Bundle.module.resourceURL!
        .appendingPathComponent("Fixtures/wire", isDirectory: true)

    static let vectors: [String: Any] = {
        let data = try! Data(contentsOf: directory.appendingPathComponent("vectors.json"))
        return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }()

    static func key(named name: String) -> SymmetricKey? {
        guard let keys = vectors["keys"] as? [String: Any], let hex = keys[name] as? String else { return nil }
        return SymmetricKey(data: Data(hexString: hex)!)
    }

    static func keyBytes(named name: String) -> Data? {
        guard let keys = vectors["keys"] as? [String: Any], let hex = keys[name] as? String else { return nil }
        return Data(hexString: hex)
    }

    static func all() throws -> [Fixture] {
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".json") && $0 != "vectors.json" }
            .sorted()
        return try files.map { file in
            let name = String(file.dropLast(5))
            let meta = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(file))) as! [String: Any]
            let bytes = try Data(contentsOf: directory.appendingPathComponent(name + ".bin"))
            return Fixture(name: name, meta: meta, bytes: bytes)
        }
    }

    static func named(_ name: String) throws -> Fixture {
        guard let f = try all().first(where: { $0.name == name }) else {
            throw NSError(domain: "FixtureStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "missing fixture \(name)"])
        }
        return f
    }
}

/// Semantic JSON equality (key order / number formatting independent).
func XCTAssertJSONEqual(_ lhs: Data, _ rhs: Data, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    let a = try? JSONSerialization.jsonObject(with: lhs, options: [.fragmentsAllowed]) as? NSObject
    let b = try? JSONSerialization.jsonObject(with: rhs, options: [.fragmentsAllowed]) as? NSObject
    XCTAssertNotNil(a, "lhs is not JSON: \(message)", file: file, line: line)
    XCTAssertEqual(a, b, message, file: file, line: line)
}
