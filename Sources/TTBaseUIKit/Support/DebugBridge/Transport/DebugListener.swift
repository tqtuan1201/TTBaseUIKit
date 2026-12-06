//
//  DebugListener.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  The WebSocket listener the Mac connects to (PROTOCOL.md §2.1, 2-TECH_DESIGN §2.1).
//  Tries each port of `Config.portRange` in order and keeps the first one it can bind;
//  if none is free it reports `.noFreePort` (EC-3) — unless `anyPortWhenFull` (Simulator with a
//  rendezvous file, §2.2): then one last try on a port the system picks. USB and Simulator bind 127.0.0.1 only,
//  so iOS never asks for Local Network on those paths (AC-4). No timers: idle costs nothing.
//  B9: the LAN listener is one more instance on every interface (`host: nil`), port `0...0`
//  (the system picks; Bonjour `service` publishes it) — see `RemotePaths`.
//
//  All callbacks run on `queue`; `start()` / `cancel()` may be called from any thread.
//

#if canImport(UIKit) && !os(watchOS)
import Foundation
import Network

final class DebugListener: @unchecked Sendable {
    enum Event: Equatable {
        case ready(port: UInt16)
        case failed(TTDebugBridge.Failure)
    }

    let queue: DispatchQueue
    let ports: ClosedRange<UInt16>
    /// `nil` = every interface (LAN, B9). Loopback otherwise.
    let host: NWEndpoint.Host?
    /// Range full → bind port 0 instead of failing. Only worth it when the port is published
    /// some other way (the Simulator rendezvous file); the Mac's port scan cannot find it.
    let anyPortWhenFull: Bool

    /// Bonjour advertisement (LAN listener, B9). Set before `start()`.
    var service: NWListener.Service?

    /// Owned by `queue`.
    var onEvent: ((Event) -> Void)?
    /// A new, already started connection. Nobody to take it → it is closed.
    var onConnection: ((DebugConnection) -> Void)?

    private var listener: NWListener?
    private var candidate: UInt16?
    private var triedAnyPort = false
    private var generation = 0
    private(set) var port: UInt16?

    init(ports: ClosedRange<UInt16>,
         host: NWEndpoint.Host? = "127.0.0.1",
         anyPortWhenFull: Bool = false,
         queue: DispatchQueue = DebugTransport.sessionQueue) {
        self.ports = ports
        self.host = host
        self.anyPortWhenFull = anyPortWhenFull
        self.queue = queue
    }

    deinit { listener?.cancel() }

    func start() {
        queue.async { [self] in
            stopCurrent()
            generation += 1
            restartRange()
            tryNext(generation)
        }
    }

    func cancel() {
        queue.async { [self] in
            generation += 1
            stopCurrent()
        }
    }

    // MARK: Private (on queue)

    private func stopCurrent() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        port = nil
    }

    private func restartRange() {
        candidate = ports.lowerBound
        triedAnyPort = false
    }

    private func advance() {
        if let c = candidate, c != 0, c < ports.upperBound {
            candidate = c + 1
        } else if candidate != 0, anyPortWhenFull, !triedAnyPort {
            triedAnyPort = true
            candidate = 0 // the system picks
        } else {
            candidate = nil
        }
    }

    private func tryNext(_ gen: Int) {
        guard gen == generation else { return }
        guard let number = candidate else {
            onEvent?(.failed(.noFreePort(ports)))
            return
        }
        let made: NWListener
        do {
            made = try makeListener(port: number)
        } catch {
            advance()
            tryNext(gen)
            return
        }
        listener = made
        made.service = service
        made.stateUpdateHandler = { [weak self, weak made] state in
            guard let self, let made, gen == self.generation, self.listener === made else { return }
            switch state {
            case .ready:
                let bound = made.port?.rawValue ?? number
                self.port = bound
                self.onEvent?(.ready(port: bound))
            case .failed, .waiting:
                // Port taken (EADDRINUSE) before ready, or the listener died after it.
                let wasReady = self.port != nil
                self.stopCurrent()
                if wasReady {
                    self.restartRange()
                } else {
                    self.advance()
                }
                self.tryNext(gen)
            default:
                break
            }
        }
        made.newConnectionHandler = { [weak self] nw in
            guard let self else { nw.cancel(); return }
            let connection = DebugConnection(nw, queue: self.queue)
            guard let take = self.onConnection else { connection.cancel(); return }
            take(connection)
        }
        made.start(queue: queue)
    }

    private func makeListener(port number: UInt16) throws -> NWListener {
        if let host {
            return try NWListener(using: DebugTransport.parameters(localHost: host, localPort: number))
        }
        guard let port = NWEndpoint.Port(rawValue: number) else { throw NWError.posix(.EINVAL) }
        return try NWListener(using: DebugTransport.parameters(), on: port)
    }
}

// MARK: - Admission (EC-13)

/// Who may stay after `hello` (PROTOCOL.md §2.1, §6.2 table, §7.4). Pure bookkeeping; the
/// session (B4) asks it once `hello` is verified and sends the signed `bye` it returns.
struct SessionAdmission {
    /// At most two Macs watch one device at the same time.
    static let maxControl = 2

    enum Decision: Equatable {
        case accept
        case reject(Wire.Bye.Reason)
    }

    private(set) var control: Set<UUID> = []
    /// media connection → sessionId it attached to.
    private(set) var media: [UUID: UUID] = [:]

    /// - Parameters:
    ///   - connection: `DebugConnection.id`.
    ///   - sessionId: `hello.sessionId` (needed for media).
    ///   - currentSession: the device's live session.
    mutating func admit(connection: UUID, channel: Wire.Channel, sessionId: UUID?, currentSession: UUID) -> Decision {
        switch channel {
        case .control:
            if control.contains(connection) { return .accept }
            guard control.count < Self.maxControl else { return .reject(.busy) }
            control.insert(connection)
            return .accept
        case .media:
            guard let sessionId, sessionId == currentSession, !control.isEmpty else { return .reject(.badSession) }
            if media[connection] != nil { return .accept }
            // One media stream per control is enough for screenshots / live view.
            guard media.count < control.count else { return .reject(.busy) }
            media[connection] = sessionId
            return .accept
        }
    }

    /// Forgets a closed connection. Returns the media connections that must now close
    /// because no control is left (§7.4: media needs a live control).
    @discardableResult
    mutating func release(connection: UUID) -> [UUID] {
        media.removeValue(forKey: connection)
        guard control.remove(connection) != nil, control.isEmpty else { return [] }
        let orphans = Array(media.keys)
        media.removeAll()
        return orphans
    }

    mutating func reset() {
        control.removeAll()
        media.removeAll()
    }
}
#endif
