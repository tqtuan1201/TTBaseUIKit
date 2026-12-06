//
//  Payloads.swift
//  DebugCore — Wire Protocol v1 (Protocol/PROTOCOL.md §4, §10)
//
//  JSON payloads. Encoding: sortedKeys + withoutEscapingSlashes, nil keys omitted, ts = Unix ms.
//

import Foundation

enum Wire {
    static let protoVer = 1

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    static let decoder = JSONDecoder()

    static func encode<T: Encodable>(_ value: T) throws -> Data { try encoder.encode(value) }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try decoder.decode(type, from: data) } catch { throw WireError.badPayload }
    }

    static func nowMs(_ date: Date = Date()) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    // MARK: Enums

    enum Channel: String, Codable, Sendable, CaseIterable {
        case control
        case media
    }

    enum AppState: String, Codable, Sendable {
        case active
        case inactive
        case background
    }

    // MARK: Handshake

    struct Hello: Codable, Equatable, Sendable {
        var channel: Channel
        var macId: UUID
        var macName: String
        var nonceM: Data
        var protoVer: Int
        var sessionId: UUID?
        var ts: Int64
    }

    struct HelloAck: Codable, Equatable, Sendable {
        struct AppInfo: Codable, Equatable, Sendable {
            var build: String
            var bundleId: String
            var version: String
        }

        var appInfo: AppInfo
        var deviceId: UUID
        var deviceName: String
        var isSimulator: Bool
        var model: String
        var needsPair: Bool?
        var nonceD: Data
        var osVersion: String
        var pid: Int32
        var prevSessionId: UUID?
        var sessionId: UUID
        var simUDID: String?
    }

    struct Resume: Codable, Equatable, Sendable {
        struct Prev: Codable, Equatable, Sendable {
            var lastSeqReceived: UInt64
            var sessionId: UUID
        }

        var lastSeqReceived: UInt64?
        var prev: Prev?
        var sessionId: UUID?
    }

    // MARK: Liveness

    struct Heartbeat: Codable, Equatable, Sendable {
        var appState: AppState
        var mainLagMs: Int
        var t: Int64
    }

    struct AppStateMessage: Codable, Equatable, Sendable {
        var state: AppState
    }

    struct Bye: Codable, Equatable, Sendable {
        enum Reason: String, Codable, Sendable, CaseIterable {
            case suspended
            case stopped
            case pairRequired
            case clockSkew
            case busy
            case badHmac
            case protoMismatch
            case badSession

            /// Reasons after which reconnecting cannot succeed without user action.
            var isFatal: Bool {
                switch self {
                case .suspended, .busy, .badSession: return false
                case .stopped, .pairRequired, .clockSkew, .badHmac, .protoMismatch: return true
                }
            }
        }

        var reason: Reason
    }

    // MARK: Data

    struct ConsoleRecord: Codable, Equatable, Sendable {
        enum Level: String, Codable, Sendable, CaseIterable {
            case debug, info, notice, warning, error, fault
        }

        var category: String?
        var file: String?
        var level: Level
        var line: Int?
        var message: String
        var subsystem: String?
        var ts: Int64
    }

    struct APILog: Codable, Equatable, Sendable {
        var durationMs: Int?
        var error: String?
        var fullSize: Int?
        var id: UUID
        var method: String
        var reqBody: Data?
        var reqHeaders: [String: String]
        var resBody: Data?
        var resHeaders: [String: String]?
        var status: Int?
        var truncated: Bool
        var ts: Int64
        var url: String
    }

    struct PerfMetrics: Codable, Equatable, Sendable {
        var cpu: Double
        var fps: Int?
        var memMB: Int
        var threads: Int
        var ts: Int64
    }

    struct DeviceInfo: Codable, Equatable, Sendable {
        struct Screen: Codable, Equatable, Sendable {
            var h: Int
            var scale: Double
            var w: Int
        }

        var droppedRecords: Int
        var locale: String
        var model: String
        var osVersion: String
        var screen: Screen
    }

    // MARK: Commands

    struct Command: Codable, Equatable, Sendable {
        var args: JSONValue?
        var id: UUID
        var name: String
    }

    struct CommandResult: Codable, Equatable, Sendable {
        var data: JSONValue?
        var error: String?
        var id: UUID
        var ok: Bool
    }

    // MARK: Media

    struct ScreenshotRequest: Codable, Equatable, Sendable {
        var id: UUID
        var quality: Double
        var scale: Double
    }

    // MARK: Pairing / relay

    struct PairRequest: Codable, Equatable, Sendable {
        var macId: UUID
        var macName: String
        var secret: Data
    }

    struct PairResult: Codable, Equatable, Sendable {
        var ok: Bool
        var reason: String?
    }

    struct RelayHello: Codable, Equatable, Sendable {
        enum Role: String, Codable, Sendable { case device, mac }
        var role: Role
        var room: String
    }

    // MARK: Simulator rendezvous file (§2.2) — not a frame

    /// `$SIMULATOR_HOST_HOME/Library/Application Support/TTBDebugPlus/Rendezvous/<simUDID>-<pid>.json`.
    struct Rendezvous: Codable, Equatable, Sendable {
        static let folder = "Library/Application Support/TTBDebugPlus/Rendezvous"

        var bundleId: String
        var deviceId: UUID
        var pid: Int32
        var port: UInt16
        var protoVer: Int
        var simName: String
        var simUDID: String
        var ts: Int64

        /// `<simUDID>-<pid>.json`
        static func fileName(simUDID: String, pid: Int32) -> String { "\(simUDID)-\(pid).json" }
    }

    // MARK: Varint payloads (ack 0x04, heartbeatAck 0x06)

    static func varintPayload(_ value: UInt64) -> Data { Varint.encode(value) }
    static func readVarintPayload(_ body: Data) throws -> UInt64 { try Varint.decodeExact(Data(body)) }
}

// MARK: - JSONValue (command args / result data)

enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int64.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }
}
