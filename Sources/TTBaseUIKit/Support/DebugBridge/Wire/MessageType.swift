//
//  MessageType.swift
//  DebugCore — Wire Protocol v1 (Protocol/PROTOCOL.md §10)
//

import Foundation

/// Message type byte. A struct (not an enum) so unknown types survive parsing and can be skipped (§3.3 step 6).
struct WireType: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    let rawValue: UInt8
    init(rawValue: UInt8) { self.rawValue = rawValue }
    init(_ raw: UInt8) { self.rawValue = raw }

    // Handshake
    static let hello = WireType(0x01)
    static let helloAck = WireType(0x02)
    static let resume = WireType(0x03)
    static let ack = WireType(0x04)
    // Liveness
    static let heartbeat = WireType(0x05)
    static let heartbeatAck = WireType(0x06)
    static let appState = WireType(0x07)
    static let bye = WireType(0x08)
    // Data
    static let consoleLog = WireType(0x10)
    static let apiLog = WireType(0x11)
    static let perfMetrics = WireType(0x12)
    static let deviceInfo = WireType(0x13)
    // Commands
    static let command = WireType(0x20)
    static let commandResult = WireType(0x21)
    // Media
    static let screenshotRequest = WireType(0x30)
    static let screenshotChunk = WireType(0x31)
    // Pairing / relay
    static let pairRequest = WireType(0x40)
    static let pairResult = WireType(0x41)
    static let relayHello = WireType(0x50)

    static let known: [WireType: String] = [
        .hello: "hello", .helloAck: "helloAck", .resume: "resume", .ack: "ack",
        .heartbeat: "heartbeat", .heartbeatAck: "heartbeatAck", .appState: "appState", .bye: "bye",
        .consoleLog: "consoleLog", .apiLog: "apiLog", .perfMetrics: "perfMetrics", .deviceInfo: "deviceInfo",
        .command: "command", .commandResult: "commandResult",
        .screenshotRequest: "screenshotRequest", .screenshotChunk: "screenshotChunk",
        .pairRequest: "pairRequest", .pairResult: "pairResult", .relayHello: "relayHello",
    ]

    var isKnown: Bool { Self.known[self] != nil }

    var description: String {
        Self.known[self] ?? String(format: "0x%02X", rawValue)
    }

    /// Types that carry HMAC on USB / Simulator (§10 column "HMAC").
    private static let hmacOnLoopback: Set<WireType> = [
        .hello, .helloAck, .resume, .ack, .bye, .command, .commandResult,
        .screenshotRequest, .pairRequest, .pairResult,
    ]

    /// §6.3: LAN / relay sign every frame except the clear-text `relayHello` sent to the relay itself.
    func requiresHMAC(on link: WireLink) -> Bool {
        switch link {
        case .usb, .simulator: return Self.hmacOnLoopback.contains(self)
        case .lan, .relay: return self != .relayHello
        }
    }

    /// §5: handshake frames carry `seq = 0` and skip the sequence check.
    var isHandshake: Bool {
        self == .hello || self == .helloAck || self == .pairRequest || self == .pairResult || self == .relayHello
    }

    /// Media frames are never compressed (§3.2 step 2).
    var isCompressible: Bool { self != .screenshotChunk }
}

/// Physical path of a connection. Decides which frames need HMAC (§6.3).
enum WireLink: String, Codable, Sendable, CaseIterable {
    case usb
    case simulator
    case lan
    case relay

    /// Loopback-style paths where unpaired first contact may pair in-band (§6.4).
    var allowsInBandPairing: Bool { self == .usb || self == .simulator }

    var displayTitle: String {
        switch self {
        case .usb: return "USB"
        case .simulator: return "Simulator"
        case .lan: return "LAN"
        case .relay: return "Relay"
        }
    }
}
