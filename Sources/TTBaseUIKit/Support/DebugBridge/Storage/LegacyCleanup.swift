//
//  LegacyCleanup.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  AC-37: the 2.x bridge kept its state in `UserDefaults` under `TTDebugBridge.*`
//  (`deviceId`, `hasEverConnected`, `relayPairingInfo` — the last one held a relay pairing
//  secret in clear text). 3.0 keeps secrets in the Keychain (`PairingStore`) and never reads
//  those keys, so the first `start()` after the upgrade removes them, once. A marker key
//  records that it ran; later launches only read that one flag.
//

#if canImport(UIKit) && !os(watchOS)
import Foundation
import os

enum LegacyCleanup {
    /// Prefix of every key the 2.x bridge wrote.
    static let legacyPrefix = "TTDebugBridge."
    /// Set once the cleanup ran.
    static let markerKey = "vn.ttbase.debugbridge.legacyCleaned"

    /// Removes the 2.x keys if that was not done yet. Returns the keys removed (tests).
    @discardableResult
    static func run(defaults: UserDefaults = .standard) -> [String] {
        guard !defaults.bool(forKey: markerKey) else { return [] }
        let stale = defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix(legacyPrefix) }
            .sorted()
        for key in stale { defaults.removeObject(forKey: key) }
        defaults.set(true, forKey: markerKey)
        if !stale.isEmpty {
            Logger(subsystem: "vn.ttbase.debugbridge", category: "runtime")
                .info("removed \(stale.count) DebugBridge 2.x defaults")
        }
        return stale
    }
}
#endif
