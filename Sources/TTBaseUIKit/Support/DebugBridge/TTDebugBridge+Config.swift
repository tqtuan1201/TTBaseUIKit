//
//  TTDebugBridge+Config.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  Settings passed to `TTDebugBridge.start(_:)`. Every field has a default, so
//  `TTDebugBridge.start()` with no argument is enough for USB and Simulator (AC-1).
//

#if canImport(UIKit) && !os(watchOS)
import Foundation

public extension TTDebugBridge {
    struct Config: Equatable, Sendable {
        /// Ports the listener tries in order; the first free one wins (PROTOCOL.md §2, EC-3).
        public static let defaultPortRange: ClosedRange<UInt16> = 47810 ... 47825
        /// Headers whose values `logAPI` replaces with `<redacted>` before the record is
        /// written to disk or sent. Compared case-insensitively.
        public static let defaultRedactedHeaders: Set<String> = [
            "authorization", "proxy-authorization", "cookie", "set-cookie", "x-api-key",
        ]

        /// Wi-Fi path. Only used after at least one Mac is paired by QR, so iOS asks for
        /// Local Network only then. `false` = never asks (needs no Info.plist keys).
        public var lan: Bool
        /// Relay override. `nil` = use the relay address carried in the pairing QR, if any.
        public var relay: URL?
        /// `logAPI` cuts request/response bodies at this size and marks the record `truncated` (AC-17).
        public var maxInlineBody: Int
        /// Size of the on-disk ring that keeps records until the Mac acks them (AC-16).
        public var ringBufferBytes: Int
        public var portRange: ClosedRange<UInt16>
        /// Name shown on the Mac. `nil` = `UIDevice.current.name`.
        public var deviceName: String?
        /// `logAPI` hides the values of these headers (case-insensitive). Pass `[]` to keep
        /// every header as is, for example while debugging auth.
        public var redactedHeaders: Set<String>

        public init(lan: Bool = true,
                    relay: URL? = nil,
                    maxInlineBody: Int = 256 * 1024,
                    ringBufferBytes: Int = 10 * 1024 * 1024,
                    portRange: ClosedRange<UInt16> = Config.defaultPortRange,
                    deviceName: String? = nil,
                    redactedHeaders: Set<String> = Config.defaultRedactedHeaders) {
            self.lan = lan
            self.relay = relay
            self.maxInlineBody = max(0, maxInlineBody)
            self.ringBufferBytes = max(64 * 1024, ringBufferBytes)
            self.portRange = portRange
            self.deviceName = deviceName
            self.redactedHeaders = Set(redactedHeaders.map { $0.lowercased() })
        }
    }
}
#endif
