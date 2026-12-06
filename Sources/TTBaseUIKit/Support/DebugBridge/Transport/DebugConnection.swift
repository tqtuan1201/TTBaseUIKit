//
//  DebugConnection.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  One WebSocket connection from the Mac (PROTOCOL.md §2.1). Binary messages only; one
//  message = one envelope. Every callback runs on the session queue the connection was
//  started on, and every method must be called on that queue.
//

#if canImport(UIKit) && !os(watchOS)
import Foundation
import Network

enum DebugTransport {
    /// Serial queue shared by listeners, connections and the session (2-TECH_DESIGN §2.1).
    /// One QoS step above `workQueue`: on a two-core phone (A10) a full-size JPEG encode plus
    /// the render on main used to starve this queue, so a ping reply and a heartbeat came
    /// ~500 ms late (F3 on iPhone 7 Plus). Work here is short; heavy work goes to `workQueue`.
    static let sessionQueue = DispatchQueue(label: "vn.ttbase.debugbridge.session", qos: .userInitiated)

    /// Off-main work that must not hold the session queue: JPEG encoding, perf sampling
    /// (2-TECH_DESIGN §4.1, §4.5). Lower QoS than `sessionQueue` on purpose.
    static let workQueue = DispatchQueue(label: "vn.ttbase.debugbridge.work", qos: .utility)

    /// 16 MiB payload + envelope header + HMAC, rounded up (PROTOCOL.md §2.1).
    static let maximumMessageSize = 17 * 1024 * 1024

    /// TCP + WebSocket stack used by the listeners, the relay link and tests (client side).
    /// `localHost`/`localPort` bind a listener; leave them nil for a client.
    /// `tls`: `wss://` relay (B9). Loopback and LAN never use TLS — frames are HMAC'd (§6.3).
    static func parameters(localHost: NWEndpoint.Host? = nil, localPort: UInt16? = nil,
                           tls: Bool = false) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        tcp.keepaliveInterval = 1
        tcp.keepaliveCount = 3

        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = maximumMessageSize

        let params = NWParameters(tls: tls ? NWProtocolTLS.Options() : nil, tcp: tcp)
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = false
        if let localHost, let localPort, let port = NWEndpoint.Port(rawValue: localPort) {
            params.requiredLocalEndpoint = .hostPort(host: localHost, port: port)
        }
        return params
    }
}

final class DebugConnection: @unchecked Sendable {
    enum Event {
        case ready
        /// One complete binary WebSocket message.
        case message(Data)
        /// Closed by either side or failed. Sent once; nothing follows.
        case closed(NWError?)
    }

    let id = UUID()
    let queue: DispatchQueue
    private let connection: NWConnection

    /// Set by the session after `hello` (B4).
    var channel: Wire.Channel?
    var onEvent: ((Event) -> Void)?
    /// Watchers that are not the owner of `onEvent` (the relay link, B9). Each fires once.
    /// `onFirstMessage` runs before the message reaches `onEvent`.
    var onFirstMessage: (() -> Void)?
    var onClosed: (() -> Void)?
    private(set) var isClosed = false

    var remoteEndpoint: NWEndpoint { connection.endpoint }

    init(_ connection: NWConnection, queue: DispatchQueue = DebugTransport.sessionQueue) {
        self.connection = connection
        self.queue = queue
    }

    /// Client side, for tests and tools: WebSocket to `ws://host:port/`.
    convenience init(connectingTo host: NWEndpoint.Host, port: UInt16, queue: DispatchQueue = DebugTransport.sessionQueue) {
        let url = URL(string: "ws://\(host):\(port)/")!
        self.init(NWConnection(to: .url(url), using: DebugTransport.parameters()), queue: queue)
    }

    /// Client side to a `ws://` / `wss://` URL (the relay, B9).
    convenience init(connectingTo url: URL, queue: DispatchQueue = DebugTransport.sessionQueue) {
        let tls = url.scheme?.lowercased() == "wss"
        self.init(NWConnection(to: .url(url), using: DebugTransport.parameters(tls: tls)), queue: queue)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onEvent?(.ready)
            case .failed(let error):
                self.finish(error)
            case .waiting(let error):
                // Peer gone or refused; a debug link never waits for the network to come back.
                self.finish(error)
            case .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveNext()
    }

    /// Sends one binary message. `completion` runs once the bytes are handed to TCP
    /// (`contentProcessed`), which is what the send scheduler paces on.
    func send(_ data: Data, completion: ((NWError?) -> Void)? = nil) {
        guard !isClosed else {
            completion?(NWError.posix(.ENOTCONN))
            return
        }
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "binary", metadata: [meta])
        connection.send(content: data, contentContext: context, isComplete: true,
                        completion: .contentProcessed { error in completion?(error) })
    }

    /// Sends `last` (e.g. a signed `bye`), then closes. The peer must not answer (§7.5).
    func send(final last: Data) {
        send(last) { _ in self.close() } // strong: the bye must finish even if the owner let go
    }

    /// WebSocket close 1000, then cancel.
    func close() {
        guard !isClosed else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .close)
        meta.closeCode = .protocolCode(.normalClosure)
        let context = NWConnection.ContentContext(identifier: "close", metadata: [meta])
        let connection = self.connection
        connection.send(content: nil, contentContext: context, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
        finish(nil)
    }

    /// Drops the connection without a close frame.
    func cancel() {
        connection.cancel()
        finish(nil)
    }

    // MARK: Private

    private func receiveNext() {
        connection.receiveMessage { [weak self] content, context, _, error in
            guard let self, !self.isClosed else { return }
            if let error {
                self.finish(error)
                self.connection.cancel()
                return
            }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            switch meta?.opcode {
            case .binary?:
                if let first = self.onFirstMessage {
                    self.onFirstMessage = nil
                    first()
                }
                self.onEvent?(.message(content ?? Data()))
            case .close?:
                self.finish(nil)
                self.connection.cancel()
                return
            case nil where content == nil:
                // Stream ended without a close frame.
                self.finish(nil)
                self.connection.cancel()
                return
            default:
                // Text and other opcodes are not part of the protocol; ping/pong are answered by NW.
                break
            }
            if !self.isClosed { self.receiveNext() }
        }
    }

    private func finish(_ error: NWError?) {
        guard !isClosed else { return }
        isClosed = true
        let handler = onEvent
        let watcher = onClosed
        onEvent = nil
        onClosed = nil
        onFirstMessage = nil
        handler?(.closed(error))
        watcher?()
    }
}
#endif
