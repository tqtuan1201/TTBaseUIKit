//
//  Outbox.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  Records → ring → every Mac (2-TECH_DESIGN.md §4.2, PROTOCOL.md §5, §7).
//
//  - Console lines are batched (`LogBatcher`: 50 ms or 64 KB, JSON array); an `apiLog`
//    flushes the batch first so order is kept, then goes alone.
//  - Every record gets the next session seq (`dataCounter`) and is written to
//    `current.ring` at once — with or without a Mac (AC-16).
//  - Each control link has its own cursor into the ring. Nothing is sent before the Mac's
//    `resume`; then the link gets, in seq order:
//      1. `current` records after `resume.lastSeqReceived` (or from the start when the Mac
//         does not know this session) up to the ring's last seq R at resume time;
//      2. `prev.ring` records the Mac misses, as `replay` frames on a seq block reserved
//         at resume time (C+1 … C+N);
//      3. live records (seq > C+N).
//  - A link holds at most `linkBudget` bytes of data envelopes queued; the scheduler's
//    completion (`onDrain`) tops it up from the ring a slice at a time. A link that is
//    caught up gets new records pushed directly, without reading the ring back.
//  - `ack` marks the ring; `ack ≥ replayEnd` drops `prev.ring`.
//
//  One per `BridgeRuntime` lifetime; everything runs on the session queue.
//

#if canImport(UIKit) && !os(watchOS)
import CryptoKit
import Foundation
import os

/// Per-link progress through the ring. Lives on `SessionLink.data`.
struct DataStream {
    enum Stage: Equatable {
        /// No `resume` yet: no data frame may go out (§7.2).
        case waiting
        /// `current` records up to `until` (R) — what the Mac may have missed.
        case backlog(until: UInt64)
        /// `prev.ring` records as `replay` frames.
        case replay
        /// New records as they arrive.
        case live
    }

    var stage: Stage = .waiting
    /// Last `current` seq queued on this link.
    var cursor: UInt64 = 0
    /// Data envelope bytes queued or in flight (refill stops at `Outbox.linkBudget`).
    var queuedBytes = 0
    /// Last `prev.ring` origin seq queued as replay.
    var replayFrom: UInt64 = 0
    /// Next seq of the reserved replay block, and its last one.
    var nextReplaySeq: UInt64 = 0
    var replayEnd: UInt64 = 0
    /// Set while this link owes a replay; `ack ≥` it drops `prev.ring`.
    var pendingReplayEnd: UInt64?
}

final class Outbox: @unchecked Sendable {
    /// Data bytes queued per link before the ring is read again (§4.2).
    static let linkBudget = 256 * 1024
    /// A ring record must fit in one envelope, replay header included.
    static let maxRecordBytes = WireLimits.maxChunkData - 24

    let queue: DispatchQueue
    let ring: RingStore
    /// Session scope (§5): ring records and the reserved replay blocks.
    private(set) var dataCounter: SeqCounter
    private var batcher = LogBatcher()
    private var timer: DispatchSourceTimer?
    private weak var core: SessionCore?
    private let clock: () -> TimeInterval
    private let log = Logger(subsystem: "vn.ttbase.debugbridge", category: "outbox")
    /// Dropped / failed record (tests).
    var onWarning: ((String) -> Void)?

    init(ring: RingStore,
         queue: DispatchQueue = DebugTransport.sessionQueue,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.ring = ring
        self.queue = queue
        self.clock = clock
        self.dataCounter = SeqCounter(last: ring.current.lastSeq)
    }

    /// Wires a fresh `SessionCore` (one per `start()`). Call before the core gets connections.
    func attach(_ core: SessionCore) {
        core.prevSessionId = ring.prev?.sessionId
        core.onResume = { [weak self] link, resume in self?.resume(link, resume) }
        core.onAck = { [weak self] link, value in self?.ack(link, value) }
        core.onDrain = { [weak self] link in self?.refill(link) }
        queue.async { [weak self] in self?.core = core }
    }

    /// Sink for `BridgeRuntime.submit` — safe from any thread.
    func submit(_ record: BridgeRuntime.Record) {
        queue.async { [weak self] in self?.add(record) }
    }

    // MARK: Records (queue)

    func add(_ record: BridgeRuntime.Record) {
        dispatchPrecondition(condition: .onQueue(queue))
        switch record {
        case .console(let line):
            do {
                if let ready = try batcher.append(line, now: clock()) { store(.consoleLog, ready) }
            } catch {
                warn("console line not encodable: \(error)")
            }
            armTimer()
        case .api(let entry):
            flush() // keep console lines logged before this request ahead of it
            storeEncoded(.apiLog, entry)
        case .perf(let metrics):
            flush()
            storeEncoded(.perfMetrics, metrics)
        case .device(var info):
            flush()
            info.droppedRecords = ring.current.droppedRecords
            storeEncoded(.deviceInfo, info)
        }
    }

    private func storeEncoded<T: Encodable>(_ type: WireType, _ value: T) {
        do {
            store(type, try Wire.encode(value))
        } catch {
            warn("\(type) not encodable: \(error)")
        }
    }

    /// Writes the pending console batch now (timer, `apiLog`, `stop()`).
    func flush() {
        timer?.cancel()
        timer = nil
        if let batch = batcher.flush() { store(.consoleLog, batch) }
    }

    private func armTimer() {
        guard timer == nil, !batcher.isEmpty else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + LogBatcher.window)
        t.setEventHandler { [weak self] in self?.flush() }
        timer = t
        t.resume()
    }

    private func store(_ type: WireType, _ body: Data) {
        guard body.count <= min(Self.maxRecordBytes, ring.current.maxPayload) else {
            return warn("\(type) record of \(body.count) bytes dropped (too large)")
        }
        let before = ring.current.lastSeq
        let seq = dataCounter.next()
        guard ring.current.append(seq: seq, type: type.rawValue, payload: body) else {
            return warn("\(type) record not stored (ring closed)")
        }
        for link in liveLinks {
            if link.data.stage == .live, link.data.cursor >= before, link.data.queuedBytes < Self.linkBudget {
                // Caught up: push without reading the ring back.
                enqueue(RingBuffer.Record(seq: seq, type: type.rawValue, payload: body), seq: seq,
                        replay: nil, on: link)
                link.data.cursor = seq
                core?.pump(link)
            } else {
                refill(link)
            }
        }
    }

    private var liveLinks: [SessionLink] {
        (core?.links.values).map { $0.filter { $0.isLive && $0.channel == .control } } ?? []
    }

    // MARK: resume / ack (§7.2, §7.3)

    func resume(_ link: SessionLink, _ resume: Wire.Resume) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard link.data.stage == .waiting else { return warn("second resume ignored") }
        flush() // the Mac gets everything logged so far in the backlog
        var s = DataStream()
        let knowsSession = resume.sessionId == ring.current.sessionId
        s.cursor = knowsSession ? (resume.lastSeqReceived ?? 0) : 0
        s.stage = .backlog(until: ring.current.lastSeq)

        if let prev = ring.prev, let asked = resume.prev, asked.sessionId == prev.sessionId {
            let missing = UInt64(prev.count(after: asked.lastSeqReceived))
            if missing > 0 {
                let c = dataCounter.last
                dataCounter = SeqCounter(last: c + missing)
                s.replayFrom = asked.lastSeqReceived
                s.nextReplaySeq = c + 1
                s.replayEnd = c + missing
                s.pendingReplayEnd = c + missing
            } else {
                dropPrev() // this Mac already has all of it
            }
        }
        link.data = s
        refill(link)
    }

    func ack(_ link: SessionLink, _ value: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        ring.current.ack(value)
        if let end = link.data.pendingReplayEnd, value >= end {
            link.data.pendingReplayEnd = nil
            dropPrev()
        }
    }

    private func dropPrev() {
        guard ring.prev != nil else { return }
        ring.discardPrev()
        core?.prevSessionId = nil
    }

    // MARK: Refill

    /// Tops `link` up to `linkBudget` from the ring, in stage order, then pumps.
    func refill(_ link: SessionLink) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard link.isLive, link.channel == .control, !link.saidBye else { return }
        var queued = false
        loop: while link.data.queuedBytes < Self.linkBudget {
            let room = Self.linkBudget - link.data.queuedBytes
            switch link.data.stage {
            case .waiting:
                break loop
            case .backlog(let until):
                let records = link.data.cursor < until
                    ? ring.current.records(after: link.data.cursor, maxBytes: room) : []
                let due = records.filter { $0.seq <= until }
                for r in due {
                    enqueue(r, seq: r.seq, replay: nil, on: link)
                    link.data.cursor = r.seq
                    queued = true
                }
                if due.count < records.count || records.isEmpty || link.data.cursor >= until {
                    link.data.cursor = max(link.data.cursor, until)
                    link.data.stage = link.data.nextReplaySeq > 0 ? .replay : .live
                }
            case .replay:
                guard let prev = ring.prev, link.data.nextReplaySeq <= link.data.replayEnd else {
                    link.data.stage = .live
                    continue
                }
                let records = prev.records(after: link.data.replayFrom, maxBytes: room)
                if records.isEmpty { link.data.stage = .live; continue }
                let origin = prev.sessionId
                for r in records {
                    guard link.data.nextReplaySeq <= link.data.replayEnd else { break }
                    enqueue(r, seq: link.data.nextReplaySeq,
                            replay: .init(originSessionId: origin, originSeq: r.seq), on: link)
                    link.data.nextReplaySeq += 1
                    link.data.replayFrom = r.seq
                    queued = true
                }
            case .live:
                let records = ring.current.records(after: link.data.cursor, maxBytes: room)
                if records.isEmpty { break loop }
                for r in records {
                    enqueue(r, seq: r.seq, replay: nil, on: link)
                    link.data.cursor = r.seq
                    queued = true
                }
            }
        }
        if queued { core?.pump(link) }
    }

    /// Seals one ring record for `link` (one envelope; deflated when > 4 KB) and queues it.
    private func enqueue(_ record: RingBuffer.Record, seq: UInt64, replay: WireMessage.Replay?, on link: SessionLink) {
        guard case .live(let key) = link.phase else { return }
        let type = WireType(record.type)
        let pieces = WireCodec.pieces(for: WireMessage(type: type, body: record.payload, replay: replay))
        guard pieces.count == 1, let piece = pieces.first else {
            return warn("\(type) seq \(seq) skipped: does not fit one envelope")
        }
        do {
            let bytes = try WireCodec.seal(type: type, flags: piece.flags, seq: seq, payload: piece.payload,
                                           link: link.link, key: key)
            link.scheduler.enqueue(bytes, lane: .data)
            link.data.queuedBytes += bytes.count
        } catch {
            warn("\(type) seq \(seq) not sealed: \(error)")
        }
    }

    private func warn(_ text: String) {
        log.warning("\(text, privacy: .public)")
        onWarning?(text)
    }
}
#endif
