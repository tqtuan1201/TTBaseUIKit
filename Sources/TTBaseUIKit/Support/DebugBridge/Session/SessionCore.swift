//
//  SessionCore.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  Device side of the handshake (PROTOCOL.md §5–§7): checks `hello`, pairs over USB /
//  Simulator, derives the session key, gates `seq`, verifies HMAC and turns Macs away
//  with a signed `bye`. Every outgoing envelope goes through the link's `SendScheduler`
//  (control > data > media, paced on `contentProcessed`). Ring records (data lane) are fed
//  by `Outbox` through `onResume` / `onAck` / `onDrain`; other messages use `send(_:on:)`.
//
//  Everything runs on one serial queue (`DebugTransport.sessionQueue` in the app).
//  `accept(_:link:)` and every other method must be called on that queue.
//

#if canImport(UIKit) && !os(watchOS)
import CryptoKit
import Darwin
import Foundation
import os

// MARK: - Device identity (helloAck fields)

struct DeviceIdentity: Equatable, Sendable {
    var deviceName: String
    var model: String
    var osVersion: String
    var isSimulator: Bool
    var simUDID: String?
    var pid: Int32
    var appInfo: Wire.HelloAck.AppInfo

    /// Reads nothing from UIKit, so it is safe off the main thread.
    /// `deviceName` falls back to the model name; the runtime fills in `UIDevice.name` later.
    static func current(deviceName: String? = nil) -> DeviceIdentity {
        let env = ProcessInfo.processInfo.environment
        #if targetEnvironment(simulator)
        let isSimulator = true
        let model = env["SIMULATOR_MODEL_IDENTIFIER"] ?? machine()
        let name = deviceName ?? env["SIMULATOR_DEVICE_NAME"] ?? model
        #else
        let isSimulator = false
        let model = machine()
        let name = deviceName ?? model
        #endif
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let info = Bundle.main.infoDictionary ?? [:]
        return DeviceIdentity(
            deviceName: name,
            model: model,
            osVersion: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            isSimulator: isSimulator,
            simUDID: isSimulator ? env["SIMULATOR_UDID"] : nil,
            pid: ProcessInfo.processInfo.processIdentifier,
            appInfo: .init(build: info["CFBundleVersion"] as? String ?? "",
                           bundleId: Bundle.main.bundleIdentifier ?? "",
                           version: info["CFBundleShortVersionString"] as? String ?? "")
        )
    }

    /// `hw.machine`, e.g. "iPhone16,2".
    private static func machine() -> String {
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: &u.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

// MARK: - One connection

/// Per-connection state. Owned by `SessionCore` on its queue.
final class SessionLink {
    enum Phase {
        /// Waiting for `hello` (first one, or the re-hello after in-band pairing).
        case awaitingHello
        /// `helloAck{needsPair}` sent; only `pairRequest` (or a new `hello`) may follow.
        case awaitingPair(sessionKey: SymmetricKey)
        case live(sessionKey: SymmetricKey)
    }

    let connection: DebugConnection
    let link: WireLink
    var phase: Phase = .awaitingHello
    var channel: Wire.Channel?
    var macId: UUID?
    var macName: String?
    /// Mac → device, scope = connection (§5). Survives the re-hello of §6.4.
    var gate = SeqGate()
    var reader = WireReader()
    /// Device → Mac, scope = connection (§5): every frame on `media`, and the non-ring types
    /// (heartbeat, command results, `bye`) on `control`. Ring records carry their ring seq.
    var connCounter = SeqCounter()
    /// Outgoing envelopes of this connection (§4.2).
    var scheduler = SendScheduler()
    /// Ring records queued for this Mac (`Outbox`). `.waiting` until `resume`.
    var data = DataStream()
    /// Our `bye` was queued; the connection closes once it is written.
    var saidBye = false

    init(connection: DebugConnection, link: WireLink) {
        self.connection = connection
        self.link = link
    }

    var id: UUID { connection.id }

    var isLive: Bool {
        if case .live = phase { return true }
        return false
    }

    var sessionKey: SymmetricKey? {
        switch phase {
        case .awaitingHello: return nil
        case .awaitingPair(let key), .live(let key): return key
        }
    }

    var peer: TTDebugBridge.Peer? {
        guard isLive, channel == .control, let macName else { return nil }
        return TTDebugBridge.Peer(macId: macId, macName: macName, path: TTDebugBridge.Path(link))
    }
}

extension TTDebugBridge.Path {
    init(_ link: WireLink) {
        switch link {
        case .usb: self = .usb
        case .simulator: self = .simulator
        case .lan: self = .lan
        case .relay: self = .relay
        }
    }
}

// MARK: - Core

final class SessionCore {
    /// §6.2: `|ts − now| > 60 s` → `bye{clockSkew}` (EC-4).
    static let clockTolerance: Int64 = 60_000

    let queue: DispatchQueue
    let store: PairingStore
    /// The device's live session (seq scope of device → Mac control, §5).
    let sessionId: UUID
    /// Set when `prev.ring` still has unsent records (B5 wires the ring).
    var prevSessionId: UUID?
    var identity: DeviceIdentity
    /// Injected for EC-4 tests.
    var now: () -> Date

    // Hooks (all called on `queue`).
    /// Live control peers changed (first one drives `TTDebugBridge.State.live`).
    var onPeersChanged: (([TTDebugBridge.Peer]) -> Void)?
    /// A Mac was paired over USB / Simulator (toast, AC-26).
    var onPaired: ((TTDebugBridge.PairedMac) -> Void)?
    /// Rejected / dropped frame (AC-28: "dropped and a warning is logged").
    var onWarning: ((String) -> Void)?
    /// `resume` on a live control connection (B5/B6 replays the ring).
    var onResume: ((SessionLink, Wire.Resume) -> Void)?
    /// `ack` value (B5 marks the ring).
    var onAck: ((SessionLink, UInt64) -> Void)?
    /// Every other verified message (command, screenshotRequest, …) for later tasks.
    var onMessage: ((SessionLink, WireMessage) -> Void)?
    /// A data-lane envelope was handed to TCP; `Outbox` tops the link up again.
    var onDrain: ((SessionLink) -> Void)?

    private(set) var links: [UUID: SessionLink] = [:]
    private var admission = SessionAdmission()
    private var lastPeers: [TTDebugBridge.Peer] = []
    private let log = Logger(subsystem: "vn.ttbase.debugbridge", category: "session")

    init(queue: DispatchQueue = DebugTransport.sessionQueue,
         store: PairingStore = .shared,
         sessionId: UUID = UUID(),
         prevSessionId: UUID? = nil,
         identity: DeviceIdentity = .current(),
         now: @escaping () -> Date = Date.init) {
        self.queue = queue
        self.store = store
        self.sessionId = sessionId
        self.prevSessionId = prevSessionId
        self.identity = identity
        self.now = now
    }

    var peers: [TTDebugBridge.Peer] { links.values.compactMap(\.peer) }

    // MARK: Connections

    /// Takes a new connection from a listener. `link` is what the listener stands for
    /// (loopback = USB / Simulator, all interfaces = LAN, relay socket = relay).
    func accept(_ connection: DebugConnection, link: WireLink) {
        dispatchPrecondition(condition: .onQueue(queue))
        let session = SessionLink(connection: connection, link: link)
        links[connection.id] = session
        connection.onEvent = { [weak self, weak session] event in
            guard let self, let session else { return }
            switch event {
            case .ready:
                break
            case .message(let data):
                self.receive(data, on: session)
            case .closed:
                self.closed(session)
            }
        }
        connection.start()
    }

    /// Says `bye{reason}` to every connection and closes it (`stop()` → `.stopped`).
    func closeAll(reason: Wire.Bye.Reason) {
        dispatchPrecondition(condition: .onQueue(queue))
        for link in Array(links.values) { bye(reason, on: link) }
    }

    /// Queues one non-ring message on a live connection (connection-scope seq, §5).
    /// Ring types (`consoleLog`, `apiLog`, `perfMetrics`, `deviceInfo`) must go through
    /// `Outbox`, which gives them their session-scope ring seq — refused here.
    @discardableResult
    func send(_ message: WireMessage, on link: SessionLink) -> Bool {
        guard case .live(let key) = link.phase, !link.saidBye else { return false }
        let lane = SendScheduler.Lane(for: message.type)
        if lane == .data, link.channel == .control {
            warn("\(message.type) is a ring type; use Outbox", on: link)
            return false
        }
        do {
            let frames = try WireCodec.encode(message, link: link.link, key: key,
                                              nextSeq: { link.connCounter.next() })
            if lane == .media || link.channel == .media {
                link.scheduler.enqueueMedia(frames)
            } else {
                frames.forEach { link.scheduler.enqueue($0, lane: .control) }
            }
            pump(link)
            return true
        } catch {
            warn("encode \(message.type) failed: \(error)", on: link)
            return false
        }
    }

    /// Writes queued envelopes while the in-flight budget allows. Each completion
    /// (`contentProcessed`, delivered on `queue`) frees budget and pumps again.
    func pump(_ link: SessionLink) {
        dispatchPrecondition(condition: .onQueue(queue))
        while !link.saidBye, !link.connection.isClosed, let item = link.scheduler.next() {
            link.connection.send(item.bytes) { [weak self, weak link] error in
                guard let self, let link else { return }
                self.queue.async {
                    link.scheduler.completed(item)
                    guard error == nil else { return }
                    if item.lane == .data {
                        link.data.queuedBytes = max(0, link.data.queuedBytes - item.bytes.count)
                        self.onDrain?(link)
                    }
                    self.pump(link)
                }
            }
        }
    }

    // MARK: Receive

    private func receive(_ data: Data, on link: SessionLink) {
        guard !link.saidBye else { return } // our bye is on its way; nothing else counts
        let frame: WireFrame
        do {
            frame = try WireCodec.parse(data)
        } catch {
            warn("malformed frame: \(error)", on: link)
            if !link.isLive { link.connection.cancel() }
            return
        }

        if frame.type == .bye {
            // §7.5: the receiver of `bye` sends nothing more. Before the handshake the Mac may
            // sign it with a key we do not hold, so it just ends the connection; once live it
            // must verify and pass the seq gate, or a forged bye could cut a session.
            guard case .live(let key) = link.phase else { return link.connection.cancel() }
            if (try? WireCodec.verify(frame, link: link.link, key: key)) != nil,
               link.gate.check(type: .bye, seq: frame.seq, handshakeComplete: true) == .accept {
                link.connection.cancel()
            } else {
                warn("bye dropped (HMAC or seq)", on: link)
            }
            return
        }

        switch link.phase {
        case .awaitingHello:
            guard frame.type == .hello else { return reject(frame, on: link) }
            handleHello(frame, on: link)
        case .awaitingPair(let key):
            switch frame.type {
            case .hello: handleHello(frame, on: link)
            case .pairRequest: handlePairRequest(frame, key: key, on: link)
            default: reject(frame, on: link)
            }
        case .live(let key):
            handleLive(frame, key: key, on: link)
        }
    }

    /// A frame that has no place in the current phase.
    private func reject(_ frame: WireFrame, on link: SessionLink) {
        if frame.type == .pairRequest {
            // §6.4: pairing in-band only right after `helloAck{needsPair}` on USB / Simulator.
            warn("pairRequest outside USB/Simulator pairing", on: link)
            return bye(.badHmac, on: link)
        }
        warn("\(frame.type) dropped before handshake", on: link)
    }

    // MARK: hello (§6.2)

    private func handleHello(_ frame: WireFrame, on link: SessionLink) {
        guard link.gate.check(type: .hello, seq: frame.seq, handshakeComplete: false) == .handshake else {
            return warn("hello with seq \(frame.seq) dropped", on: link)
        }
        var reader = WireReader()
        guard let message = try? reader.read(frame),
              let hello = try? Wire.decode(Wire.Hello.self, from: message.body) else {
            warn("unreadable hello", on: link)
            return bye(.protoMismatch, on: link, key: SessionCrypto.unpairedKey)
        }
        guard hello.protoVer == Wire.protoVer else {
            warn("protoVer \(hello.protoVer)", on: link)
            return bye(.protoMismatch, on: link, key: SessionCrypto.unpairedKey)
        }

        // Parse first, then pick the key by macId (§6.2). A paired Mac that lost its Keychain
        // signs with UNPAIRED_KEY; that verifies as "unpaired" and re-pairs on USB (§6.4).
        let secret = store.secret(for: hello.macId)
        let pairedKey = secret.map { SymmetricKey(data: $0) }
        let candidate = pairedKey ?? SessionCrypto.unpairedKey
        var verified: (key: SymmetricKey, paired: Bool)?
        if let tag = frame.hmac {
            if let pairedKey, SessionCrypto.verify(tag, for: frame.signedBytes, key: pairedKey) {
                verified = (pairedKey, true)
            } else if SessionCrypto.verify(tag, for: frame.signedBytes, key: SessionCrypto.unpairedKey) {
                verified = (SessionCrypto.unpairedKey, false)
            }
        }

        let skew = hello.ts - Wire.nowMs(now())
        guard abs(skew) <= Self.clockTolerance else {
            warn("hello clock skew \(skew) ms", on: link)
            return bye(.clockSkew, on: link, key: verified?.key ?? candidate)
        }
        guard let verified else {
            warn("hello HMAC invalid", on: link)
            return bye(.badHmac, on: link, key: candidate)
        }

        switch admission.admit(connection: link.id, channel: hello.channel, sessionId: hello.sessionId,
                               currentSession: sessionId) {
        case .accept:
            break
        case .reject(let reason):
            warn("hello refused: \(reason)", on: link)
            return bye(reason, on: link, key: verified.key)
        }

        link.channel = hello.channel
        link.connection.channel = hello.channel
        link.macId = hello.macId
        link.macName = hello.macName

        let nonceD = SessionCrypto.makeNonce()
        let sessionKey = SessionCrypto.sessionKey(k0: verified.key, nonceM: hello.nonceM, nonceD: nonceD,
                                                  channel: hello.channel)
        if !verified.paired {
            guard link.link.allowsInBandPairing, hello.channel == .control else {
                // AC-8: LAN / relay (and media) never pair in-band; QR is the only way.
                return bye(.pairRequired, on: link, key: SessionCrypto.unpairedKey)
            }
            guard sendHelloAck(nonceD: nonceD, needsPair: true, key: verified.key, on: link) else { return }
            link.phase = .awaitingPair(sessionKey: sessionKey)
            return
        }

        guard sendHelloAck(nonceD: nonceD, needsPair: nil, key: verified.key, on: link) else { return }
        link.phase = .live(sessionKey: sessionKey)
        publishPeers()
    }

    private func sendHelloAck(nonceD: Data, needsPair: Bool?, key: SymmetricKey, on link: SessionLink) -> Bool {
        let ack = Wire.HelloAck(
            appInfo: identity.appInfo,
            deviceId: store.deviceId,
            deviceName: identity.deviceName,
            isSimulator: identity.isSimulator,
            model: identity.model,
            needsPair: needsPair,
            nonceD: nonceD,
            osVersion: identity.osVersion,
            pid: identity.pid,
            prevSessionId: link.channel == .control ? prevSessionId : nil,
            sessionId: sessionId,
            simUDID: identity.simUDID
        )
        return sendHandshake(.helloAck, ack, key: key, on: link)
    }

    // MARK: pairRequest (§6.4)

    private func handlePairRequest(_ frame: WireFrame, key: SymmetricKey, on link: SessionLink) {
        guard link.gate.check(type: .pairRequest, seq: frame.seq, handshakeComplete: false) == .handshake else {
            return warn("pairRequest with seq \(frame.seq) dropped", on: link)
        }
        do {
            try WireCodec.verify(frame, link: link.link, key: key)
        } catch {
            warn("pairRequest HMAC invalid", on: link)
            return bye(.badHmac, on: link, key: key)
        }
        var reader = WireReader()
        guard let message = try? reader.read(frame),
              let request = try? Wire.decode(Wire.PairRequest.self, from: message.body) else {
            warn("unreadable pairRequest", on: link)
            _ = sendHandshake(.pairResult, Wire.PairResult(ok: false, reason: "badPayload"), key: key, on: link)
            return
        }
        guard request.macId == link.macId, request.secret.count == SessionCrypto.secretSize else {
            warn("pairRequest rejected (macId or secret size)", on: link)
            _ = sendHandshake(.pairResult, Wire.PairResult(ok: false, reason: "badSecret"), key: key, on: link)
            return
        }
        // Keychain locked → kept in RAM and written later (EC-14); never fails here.
        let entry = store.save(secret: request.secret, macId: request.macId, macName: request.macName, now: now())
        guard sendHandshake(.pairResult, Wire.PairResult(ok: true, reason: nil), key: key, on: link) else { return }
        link.macName = request.macName
        link.phase = .awaitingHello // the Mac sends `hello` again, signed with the new secret
        onPaired?(entry.pairedMac)
    }

    // MARK: Live

    private func handleLive(_ frame: WireFrame, key: SymmetricKey, on link: SessionLink) {
        if frame.type == .pairRequest { return reject(frame, on: link) }
        if frame.type.isHandshake {
            return warn("\(frame.type) dropped after handshake", on: link)
        }
        do {
            try WireCodec.verify(frame, link: link.link, key: key)
        } catch {
            // AC-28: wrong HMAC → session refused. Missing HMAC on a type that needs it too.
            warn("\(frame.type) HMAC invalid: \(error)", on: link)
            return bye(.badHmac, on: link)
        }
        let verdict = link.gate.check(type: frame.type, seq: frame.seq, handshakeComplete: true)
        guard verdict == .accept else {
            // AC-28: seq not increasing → dropped, warning logged; the session goes on.
            return warn("\(frame.type) seq \(frame.seq) dropped (\(verdict), max \(link.gate.maxSeqAccepted))", on: link)
        }
        let message: WireMessage
        do {
            guard let m = try link.reader.read(frame) else { return } // chunk in progress
            message = m
        } catch {
            return warn("\(frame.type) unreadable: \(error)", on: link)
        }

        switch message.type {
        case .resume:
            guard link.channel == .control else { return warn("resume on media dropped", on: link) }
            guard let resume = try? Wire.decode(Wire.Resume.self, from: message.body) else {
                return warn("unreadable resume", on: link)
            }
            onResume?(link, resume)
        case .ack:
            guard link.channel == .control, let value = try? Wire.readVarintPayload(message.body) else {
                return warn("bad ack dropped", on: link)
            }
            onAck?(link, value)
        default:
            onMessage?(link, message)
        }
    }

    // MARK: Sending helpers

    @discardableResult
    private func sendHandshake<T: Encodable>(_ type: WireType, _ body: T, key: SymmetricKey, on link: SessionLink) -> Bool {
        do {
            let frame = try WireCodec.seal(type: type, seq: 0, payload: try Wire.encode(body),
                                           link: link.link, key: key, sign: true)
            link.connection.send(frame)
            return true
        } catch {
            warn("\(type) encode failed: \(error)", on: link)
            link.connection.cancel()
            return false
        }
    }

    /// `bye{reason}` then close (§7.5). Before the handshake it carries `seq = 0` and is signed
    /// with `key` (K0, or UNPAIRED_KEY for protoMismatch / pairRequired); after it, the next
    /// seq and the session key.
    private func bye(_ reason: Wire.Bye.Reason, on link: SessionLink, key: SymmetricKey? = nil) {
        guard !link.connection.isClosed, !link.saidBye else { return }
        link.saidBye = true
        let payload = (try? Wire.encode(Wire.Bye(reason: reason))) ?? Data()
        let data: Data?
        if case .live(let sessionKey) = link.phase {
            data = try? WireCodec.seal(type: .bye, seq: link.connCounter.next(), payload: payload,
                                       link: link.link, key: sessionKey, sign: true)
        } else {
            let k = key ?? link.sessionKey ?? SessionCrypto.unpairedKey
            data = try? WireCodec.seal(type: .bye, seq: 0, payload: payload, link: link.link, key: k, sign: true)
        }
        if let data {
            link.connection.send(final: data)
        } else {
            link.connection.close()
        }
    }

    // MARK: Close

    private func closed(_ link: SessionLink) {
        links[link.id] = nil
        link.scheduler.reset()
        link.data = DataStream()
        let orphans = admission.release(connection: link.id)
        for id in orphans {
            // §7.4: media needs a live control of the same session.
            if let media = links[id] { bye(.badSession, on: media) }
        }
        publishPeers()
    }

    private func publishPeers() {
        let now = peers.sorted { ($0.macName, $0.path.rawValue) < ($1.macName, $1.path.rawValue) }
        guard now != lastPeers else { return }
        lastPeers = now
        onPeersChanged?(now)
    }

    private func warn(_ text: String, on link: SessionLink) {
        log.warning("[\(link.link.rawValue, privacy: .public)] \(text, privacy: .public)")
        onWarning?(text)
    }
}
#endif
