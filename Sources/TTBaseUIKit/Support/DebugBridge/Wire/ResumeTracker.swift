//
//  ResumeTracker.swift
//  DebugCore — Wire Protocol v1 (Protocol/PROTOCOL.md §5, §7)
//

import Foundation

// MARK: - SeqGate (§5)

/// Sequence check for one scope (one session for device→Mac control, otherwise one connection).
struct SeqGate: Equatable, Sendable {
    enum Verdict: Equatable, Sendable {
        /// Normal frame, `seq > maxSeqAccepted`. `maxSeqAccepted` was advanced.
        case accept
        /// Handshake frame with `seq = 0`; exempt from the check, max unchanged.
        case handshake
        /// Dropped: non-handshake frame with `seq = 0`, or handshake frame with `seq ≠ 0`.
        case dropBadSeq
        /// Dropped: `seq ≤ maxSeqAccepted` (replay / duplicate).
        case dropStale
    }

    private(set) var maxSeqAccepted: UInt64

    init(maxSeqAccepted: UInt64 = 0) { self.maxSeqAccepted = maxSeqAccepted }

    /// - Parameter handshakeComplete: `bye` counts as a handshake frame only before the handshake finished.
    mutating func check(type: WireType, seq: UInt64, handshakeComplete: Bool) -> Verdict {
        let exempt = type.isHandshake || (type == .bye && !handshakeComplete)
        if exempt { return seq == 0 ? .handshake : .dropBadSeq }
        if type == .bye, seq == 0 { return .dropBadSeq }
        guard seq != 0 else { return .dropBadSeq }
        guard seq > maxSeqAccepted else { return .dropStale }
        maxSeqAccepted = seq
        return .accept
    }
}

extension SeqGate.Verdict {
    var isAccepted: Bool { self == .accept || self == .handshake }
}

// MARK: - SeqCounter

/// Sender side: next `seq` for one scope. Handshake frames use 0 and do not consume a number.
struct SeqCounter: Equatable, Sendable {
    private(set) var last: UInt64

    init(last: UInt64 = 0) { self.last = last }

    mutating func next() -> UInt64 {
        last += 1
        return last
    }

    /// `0` for handshake frames (and `bye` before the handshake finished), otherwise the next number.
    mutating func seq(for type: WireType, handshakeComplete: Bool) -> UInt64 {
        if type.isHandshake || (type == .bye && !handshakeComplete) { return 0 }
        return next()
    }
}

// MARK: - ResumeTracker (Mac side, one per deviceId; §7.2, §7.3)

///
/// Device → Mac `control` has two gates over the one session counter (§5):
/// - `dataGate` — ring records (`consoleLog`, `apiLog`, `perfMetrics`, `deviceInfo`, and their
///   `replay` frames). Scope = session; its max is `lastSeqReceived` / the `ack` value.
/// - `controlGate` — every other type (heartbeat, command results, `bye`, …). Scope = connection.
/// The device sends control frames ahead of a ring backlog (§4.2), so their seq can be higher
/// than ring records still on their way; one shared gate would drop those records.
struct ResumeTracker: Equatable, Sendable {
    /// Highest original seq stored per session (live and replayed records alike).
    private(set) var lastSeq: [UUID: UInt64] = [:]
    private(set) var currentSessionId: UUID?
    private(set) var dataGate = SeqGate()
    private(set) var controlGate = SeqGate()
    /// While a chunked record is half received: the `lastSeq` before its first piece. `ack`
    /// and the next `resume` report this value, so a drop mid-record makes the device resend
    /// every piece instead of the Mac losing the record (review LOW #9).
    private(set) var chunkHold: UInt64?

    /// Types the device keeps in its ring (`data` lane) — checked by `dataGate`.
    static func isRingType(_ type: WireType) -> Bool { SendScheduler.Lane(for: type) == .data }

    init(lastSeq: [UUID: UInt64] = [:]) { self.lastSeq = lastSeq }

    /// Called on `helloAck` for a control connection. Returns the `resume` to send and arms the gate.
    mutating func beginSession(_ ack: Wire.HelloAck) -> Wire.Resume {
        settleChunkHold()
        currentSessionId = ack.sessionId
        let known = lastSeq[ack.sessionId]
        dataGate = SeqGate(maxSeqAccepted: known ?? 0)
        controlGate = SeqGate()

        var resume = Wire.Resume()
        if let known {
            resume.sessionId = ack.sessionId
            resume.lastSeqReceived = known
        }
        if let prev = ack.prevSessionId, prev != ack.sessionId {
            resume.prev = .init(lastSeqReceived: lastSeq[prev] ?? 0, sessionId: prev)
        }
        return resume
    }

    /// Gate for a device→Mac frame on the `control` channel of the current session.
    /// Only ring types move `lastSeq` (what `resume` and `ack` report).
    mutating func accept(type: WireType, seq: UInt64, handshakeComplete: Bool = true) -> SeqGate.Verdict {
        guard Self.isRingType(type) else {
            return controlGate.check(type: type, seq: seq, handshakeComplete: handshakeComplete)
        }
        let verdict = dataGate.check(type: type, seq: seq, handshakeComplete: handshakeComplete)
        if verdict == .accept, let sid = currentSessionId {
            lastSeq[sid] = max(lastSeq[sid] ?? 0, seq)
        }
        return verdict
    }

    /// Dedupe for a replayed record (after the frame itself passed `accept`).
    /// Returns false when `(originSessionId, originSeq)` was already stored.
    mutating func acceptReplay(_ replay: WireMessage.Replay) -> Bool {
        let known = lastSeq[replay.originSessionId] ?? 0
        guard replay.originSeq > known else { return false }
        lastSeq[replay.originSessionId] = replay.originSeq
        return true
    }

    /// A piece of a chunked record arrived but the record is not complete yet.
    /// `before` is `currentLastSeq` read before that piece was accepted.
    mutating func holdForChunk(before: UInt64) {
        if chunkHold == nil { chunkHold = before }
    }

    /// The connection ended with a record half received: lower `lastSeq` to the held value so
    /// the next `resume` asks for every piece again.
    mutating func settleChunkHold() {
        if let hold = chunkHold, let sid = currentSessionId, let seq = lastSeq[sid] {
            lastSeq[sid] = min(seq, hold)
        }
        chunkHold = nil
    }

    /// The chunked record is complete (or the frame was not a piece).
    mutating func releaseChunkHold() { chunkHold = nil }

    /// Value Mac reports in `ack` for the current session.
    var currentLastSeq: UInt64 {
        let seq = currentSessionId.flatMap { lastSeq[$0] } ?? 0
        return chunkHold.map { min($0, seq) } ?? seq
    }
}

// MARK: - AckScheduler (§7.1)

/// Mac sends `ack` every 250 ms or every 256 frames, whichever first, only when the value changed.
struct AckScheduler: Equatable, Sendable {
    static let interval: TimeInterval = 0.25
    static let frameThreshold = 256

    private(set) var lastSent: UInt64
    private var latest: UInt64
    private var framesSinceSend = 0
    private var lastSentAt: TimeInterval

    init(lastSent: UInt64 = 0, now: TimeInterval = 0) {
        self.lastSent = lastSent
        self.latest = lastSent
        self.lastSentAt = now
    }

    /// Record an accepted frame. Returns the value to ack right now, if the frame threshold was hit.
    mutating func record(seq: UInt64, now: TimeInterval) -> UInt64? {
        latest = max(latest, seq)
        framesSinceSend += 1
        return framesSinceSend >= Self.frameThreshold ? flush(now: now) : nil
    }

    /// Timer tick. Returns the value to ack if 250 ms passed since the last ack and it changed.
    mutating func tick(now: TimeInterval) -> UInt64? {
        now - lastSentAt >= Self.interval ? flush(now: now) : nil
    }

    private mutating func flush(now: TimeInterval) -> UInt64? {
        guard latest != lastSent else {
            framesSinceSend = 0
            lastSentAt = now
            return nil
        }
        lastSent = latest
        framesSinceSend = 0
        lastSentAt = now
        return latest
    }
}
