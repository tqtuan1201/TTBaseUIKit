//
//  RemotePaths.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  The two paths off the loopback (B9, PROTOCOL.md §2, §8, AC-7, AC-9):
//  - LAN: a second `DebugListener` on every interface, port picked by the system, advertised
//    over Bonjour `_ttbdebug._tcp` with TXT `{did, v=1}`. Open only while the bridge runs,
//    `Config.lan` is on **and** at least one Mac was paired by QR — so an app that never
//    scanned a QR never binds a LAN socket and never triggers the Local Network prompt.
//  - Relay: one `RelayLink` per paired Mac that has a relay URL (`Config.relay`, else the
//    QR's `r=`), keyed by Mac + URL + room.
//  Connections from both go to the current `SessionCore` with their link (`.lan` / `.relay`),
//  where the HMAC-on-every-frame and QR-only pairing rules apply (§6.2, §6.3).
//
//  `BridgeRuntime` recomputes a `Plan` on every start / stop / background / foreground /
//  pair / unpair and calls `apply`; everything runs on the session queue.
//
//  The integrating app declares `NSLocalNetworkUsageDescription` and `NSBonjourServices`
//  (`_ttbdebug._tcp`) for LAN. Without them the advertisement fails: the failure is logged
//  and the bridge keeps working over USB / Simulator / relay.
//

#if canImport(UIKit) && !os(watchOS)
import Foundation
import Network
import os

final class RemotePaths {
    static let bonjourType = "_ttbdebug._tcp"

    struct Plan: Equatable {
        var lan: Bool
        var relays: Set<RelayLink.Target>

        static let none = Plan(lan: false, relays: [])
    }

    /// What should be open. Pure.
    static func plan(active: Bool, config: TTDebugBridge.Config, entries: [PairingStore.Entry]) -> Plan {
        guard active else { return .none }
        let lan = config.lan && entries.contains(where: \.isQRPaired)
        var relays = Set<RelayLink.Target>()
        for entry in entries {
            guard let url = config.relay ?? entry.relay, isRelayURL(url) else { continue }
            relays.insert(.init(macId: entry.macId, url: url,
                                room: SessionCrypto.relayRoom(pairingSecret: entry.secret)))
        }
        return Plan(lan: lan, relays: relays)
    }

    static func isRelayURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), url.host?.isEmpty == false else { return false }
        return scheme == "ws" || scheme == "wss"
    }

    static func txtRecord(deviceId: UUID) -> NWTXTRecord {
        NWTXTRecord(["did": deviceId.uuidString, "v": "1"])
    }

    let queue: DispatchQueue
    private let deviceId: () -> UUID
    /// `false` in tests: binds the LAN listener without publishing it.
    private let advertises: Bool
    private let makeRelay: (RelayLink.Target, @escaping (DebugConnection) -> Bool) -> RelayLink
    private let log = Logger(subsystem: "vn.ttbase.debugbridge", category: "remote")

    private weak var core: SessionCore?
    private var lan: DebugListener?
    private var relays: [RelayLink.Target: RelayLink] = [:]
    /// Bound LAN port (tests, logs).
    private(set) var lanPort: UInt16?
    /// LAN listener events (tests).
    var onLANEvent: ((DebugListener.Event) -> Void)?

    init(queue: DispatchQueue = DebugTransport.sessionQueue,
         advertises: Bool = true,
         deviceId: @escaping () -> UUID,
         makeRelay: @escaping (RelayLink.Target, @escaping (DebugConnection) -> Bool) -> RelayLink = {
             RelayLink(target: $0, attach: $1)
         }) {
        self.queue = queue
        self.advertises = advertises
        self.deviceId = deviceId
        self.makeRelay = makeRelay
    }

    var isLANOpen: Bool { lan != nil }
    var relayTargets: Set<RelayLink.Target> { Set(relays.keys) }
    func relay(for target: RelayLink.Target) -> RelayLink? { relays[target] }

    /// Opens / closes paths to match `plan`. A different `core` (a new `start()`) rebuilds
    /// everything so no socket is left talking to the old session.
    func apply(_ plan: Plan, core: SessionCore?) {
        dispatchPrecondition(condition: .onQueue(queue))
        if core !== self.core {
            closeLAN()
            for link in relays.values { link.cancel() }
            relays = [:]
            self.core = core
        }
        guard core != nil else {
            closeLAN()
            for link in relays.values { link.cancel() }
            relays = [:]
            return
        }

        if plan.lan, lan == nil {
            openLAN()
        } else if !plan.lan {
            closeLAN()
        }

        for (target, link) in relays where !plan.relays.contains(target) {
            link.cancel()
            relays[target] = nil
        }
        for target in plan.relays where relays[target] == nil {
            let link = makeRelay(target) { [weak self] socket in
                guard let core = self?.core else { return false }
                core.accept(socket, link: .relay)
                return true
            }
            relays[target] = link
            link.start()
        }
    }

    // MARK: LAN

    private func openLAN() {
        let listener = DebugListener(ports: 0 ... 0, host: nil, queue: queue)
        if advertises {
            listener.service = NWListener.Service(name: nil, type: Self.bonjourType, domain: nil,
                                                  txtRecord: Self.txtRecord(deviceId: deviceId()))
        }
        listener.onEvent = { [weak self, weak listener] event in
            guard let self, let listener, self.lan === listener else { return }
            switch event {
            case .ready(let port):
                self.lanPort = port
                self.log.info("LAN listener on port \(port)")
            case .failed:
                self.lanPort = nil
                self.log.warning("""
                    LAN listener failed; USB / Simulator / relay still work. Check \
                    NSLocalNetworkUsageDescription and NSBonjourServices (\(Self.bonjourType, privacy: .public)) \
                    in the app's Info.plist.
                    """)
            }
            self.onLANEvent?(event)
        }
        listener.onConnection = { [weak self] connection in
            guard let core = self?.core else { return connection.cancel() }
            core.accept(connection, link: .lan)
        }
        lan = listener
        listener.start()
    }

    private func closeLAN() {
        guard let listener = lan else { return }
        lan = nil
        lanPort = nil
        listener.onEvent = nil
        listener.onConnection = nil
        listener.cancel() // accepted sessions keep running until they end
    }
}
#endif
