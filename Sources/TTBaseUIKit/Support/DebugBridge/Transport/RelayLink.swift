//
//  RelayLink.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  The device side of the relay path (PROTOCOL.md §8, 2-TECH_DESIGN §2.1, AC-9).
//  Over USB / LAN the device listens; through a relay it dials out, so one `RelayLink` per
//  room (= one QR-paired Mac + relay URL) keeps a socket waiting at the relay:
//  1. open `ws(s)://relay`, hand the socket to `SessionCore` as link `.relay`, send the clear
//     `relayHello{role: device, room}` (`seq = 0`, no HMAC — the only such frame on relay);
//  2. the relay pairs it with the Mac's socket of the same room and forwards bytes; the first
//     message that arrives (the Mac's `hello`) marks the socket *engaged* — from there it is
//     an ordinary session (every frame HMAC'd, unpaired → `bye{pairRequired}`, AC-8);
//  3. a new waiting socket opens right away, so the Mac's media connection (or its next
//     reconnect) finds one too;
//  4. a waiting socket that drops is dialled again after 0.5, 1, 2, 4, 8, 16, 30, 30… s; the
//     delay starts over once a socket got engaged or stayed up ≥ 30 s.
//  At most one waiting socket per room; engaged sockets end with their session.
//
//  Session queue only.
//

#if canImport(UIKit) && !os(watchOS)
import Foundation
import os

final class RelayLink {
    struct Target: Hashable {
        var macId: UUID
        var url: URL
        /// `SessionCrypto.relayRoom(pairingSecret:)`.
        var room: String
    }

    static let backoff: [TimeInterval] = [0.5, 1, 2, 4, 8, 16, 30]
    /// A waiting socket that lived this long was fine: the next retry starts from the first step.
    static let stableAfter: TimeInterval = 30

    let target: Target
    let queue: DispatchQueue
    /// Gives a new socket to the session (`SessionCore.accept(_, link: .relay)`, which starts
    /// it). `false` = no session to give it to.
    private let attach: (DebugConnection) -> Bool
    private let dial: (URL) -> DebugConnection
    private let clock: () -> TimeInterval
    private let backoff: [TimeInterval]
    private let log = Logger(subsystem: "vn.ttbase.debugbridge", category: "relay")

    private var running = false
    private var waiting: DebugConnection?
    private var waitingSince: TimeInterval = 0
    private var engaged: [UUID: DebugConnection] = [:]
    private var failures = 0
    private var retry: DispatchWorkItem?

    /// Delay before each redial (tests).
    var onRetryScheduled: ((TimeInterval) -> Void)?

    init(target: Target,
         queue: DispatchQueue = DebugTransport.sessionQueue,
         backoff: [TimeInterval] = RelayLink.backoff,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         dial: @escaping (URL) -> DebugConnection = { DebugConnection(connectingTo: $0) },
         attach: @escaping (DebugConnection) -> Bool) {
        self.target = target
        self.queue = queue
        self.backoff = backoff.isEmpty ? RelayLink.backoff : backoff
        self.clock = clock
        self.dial = dial
        self.attach = attach
    }

    /// Sockets this link holds open (tests).
    var openSockets: Int { (waiting == nil ? 0 : 1) + engaged.count }
    var engagedSockets: Int { engaged.count }

    /// The frame the device sends first on every relay socket.
    static func helloFrame(room: String) throws -> Data {
        try WireCodec.seal(type: .relayHello, seq: 0,
                           payload: Wire.encode(Wire.RelayHello(role: .device, room: room)),
                           link: .relay, key: nil, sign: false)
    }

    func start() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !running else { return }
        running = true
        failures = 0
        dialWaiting()
    }

    /// Stops dialling and closes the waiting socket. Engaged sockets belong to their session:
    /// they end with it (`stop()` / background say `bye` through `SessionCore.closeAll`).
    func cancel() {
        dispatchPrecondition(condition: .onQueue(queue))
        running = false
        retry?.cancel()
        retry = nil
        for socket in engaged.values {
            socket.onClosed = nil
            socket.onFirstMessage = nil
        }
        engaged = [:]
        guard let socket = waiting else { return }
        waiting = nil
        socket.onClosed = nil
        socket.onFirstMessage = nil
        socket.close()
    }

    // MARK: Private

    private func dialWaiting() {
        guard running, waiting == nil else { return }
        retry = nil
        let socket = dial(target.url)
        socket.onFirstMessage = { [weak self, weak socket] in
            guard let self, let socket else { return }
            self.engage(socket)
        }
        let id = socket.id
        socket.onClosed = { [weak self] in self?.closed(id) }
        waiting = socket
        waitingSince = clock()
        guard attach(socket) else {
            // No session right now; `RemotePaths` builds a new link when one exists.
            waiting = nil
            socket.onClosed = nil
            socket.onFirstMessage = nil
            running = false
            return
        }
        do {
            socket.send(try Self.helloFrame(room: target.room)) // queued until the socket is ready
        } catch {
            log.error("relayHello not encodable: \(String(describing: error), privacy: .public)")
            socket.close()
        }
    }

    private func engage(_ socket: DebugConnection) {
        guard socket === waiting else { return }
        waiting = nil
        engaged[socket.id] = socket
        failures = 0
        dialWaiting() // next one for the media channel / the Mac's next reconnect
    }

    private func closed(_ id: UUID) {
        if engaged.removeValue(forKey: id) != nil { return }
        guard let socket = waiting, socket.id == id else { return }
        waiting = nil
        guard running else { return }
        if clock() - waitingSince >= Self.stableAfter { failures = 0 }
        let delay = backoff[min(failures, backoff.count - 1)]
        failures += 1
        log.info("relay \(self.target.url.host ?? "?", privacy: .public) dropped, redial in \(delay)s")
        onRetryScheduled?(delay)
        let work = DispatchWorkItem { [weak self] in self?.dialWaiting() }
        retry = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
#endif
