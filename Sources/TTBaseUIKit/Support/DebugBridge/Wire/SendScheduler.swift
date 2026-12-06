//
//  SendScheduler.swift
//  DebugCore — 2-TECH_DESIGN.md §4.2 (same design on both sides)
//
//  Pure state machine: owns no socket. The connection calls `next()` when it can write and
//  `completed(_:)` from the `.contentProcessed` callback.
//

import Foundation

struct SendScheduler: Sendable {
    enum Lane: Int, CaseIterable, Comparable, Sendable {
        case control = 0
        case data = 1
        case media = 2

        static func < (a: Lane, b: Lane) -> Bool { a.rawValue < b.rawValue }

        /// Default lane for a message type.
        init(for type: WireType) {
            switch type {
            case .consoleLog, .apiLog, .perfMetrics, .deviceInfo: self = .data
            case .screenshotChunk: self = .media
            default: self = .control
            }
        }
    }

    struct Item: Equatable, Sendable {
        var id: UInt64
        var lane: Lane
        var bytes: Data
    }

    static let controlChannelLimit = 2 * 1024 * 1024
    static let mediaChannelLimit = 8 * 1024 * 1024

    private var control: [Item] = []
    private var data: [Item] = []
    /// Pieces of the media frame already started (must finish, all chunks of one screenshot).
    private var mediaCurrent: [Item] = []
    /// Newest media frame not started yet; replaced by a newer one.
    private var mediaPending: [Item] = []
    private var nextId: UInt64 = 0

    private(set) var inFlightControl = 0
    private(set) var inFlightMedia = 0
    private(set) var droppedMediaFrames = 0

    var pendingCount: Int { control.count + data.count + mediaCurrent.count + mediaPending.count }
    var isIdle: Bool { pendingCount == 0 }

    /// Queue one envelope on `control` or `data`. Returns its id.
    @discardableResult
    mutating func enqueue(_ bytes: Data, lane: Lane) -> UInt64 {
        precondition(lane != .media, "use enqueueMedia")
        nextId += 1
        let item = Item(id: nextId, lane: lane, bytes: bytes)
        if lane == .control { control.append(item) } else { data.append(item) }
        return nextId
    }

    /// Queue one media frame (all its envelopes). Keeps only the newest not-yet-started frame.
    mutating func enqueueMedia(_ envelopes: [Data]) {
        guard !envelopes.isEmpty else { return }
        if !mediaPending.isEmpty { droppedMediaFrames += 1 }
        mediaPending = envelopes.map { bytes in
            nextId += 1
            return Item(id: nextId, lane: .media, bytes: bytes)
        }
    }

    /// Next envelope to write, by priority and in-flight budget. The item counts as in flight.
    mutating func next() -> Item? {
        if !control.isEmpty {
            let item = control.removeFirst()
            inFlightControl += item.bytes.count
            return item
        }
        if let first = data.first, fits(first.bytes.count, inFlight: inFlightControl, limit: Self.controlChannelLimit) {
            data.removeFirst()
            inFlightControl += first.bytes.count
            return first
        }
        if mediaCurrent.isEmpty, !mediaPending.isEmpty {
            mediaCurrent = mediaPending
            mediaPending = []
        }
        if let first = mediaCurrent.first, fits(first.bytes.count, inFlight: inFlightMedia, limit: Self.mediaChannelLimit) {
            mediaCurrent.removeFirst()
            inFlightMedia += first.bytes.count
            return first
        }
        return nil
    }

    /// `.contentProcessed` arrived for `item`.
    mutating func completed(_ item: Item) {
        switch item.lane {
        case .control, .data: inFlightControl = max(0, inFlightControl - item.bytes.count)
        case .media: inFlightMedia = max(0, inFlightMedia - item.bytes.count)
        }
    }

    /// Connection dropped: nothing is in flight any more; media is not resumed (§7.4).
    mutating func reset(keepData: Bool = false) {
        control.removeAll()
        if !keepData { data.removeAll() }
        mediaCurrent.removeAll()
        mediaPending.removeAll()
        inFlightControl = 0
        inFlightMedia = 0
    }

    /// An item larger than the whole budget may still go when nothing else is in flight.
    private func fits(_ size: Int, inFlight: Int, limit: Int) -> Bool {
        inFlight == 0 || inFlight + size <= limit
    }
}

// MARK: - LogBatcher (§4.2: 50 ms, ≤ 64 KB before compression)

struct LogBatcher: Sendable {
    static let window: TimeInterval = 0.05
    static let maxBytes = 64 * 1024

    private var parts: [Data] = []
    private var size = 2 // "[" + "]"
    private var openedAt: TimeInterval?

    var isEmpty: Bool { parts.isEmpty }
    var count: Int { parts.count }

    /// Adds a record. Returns a full batch body if adding it would exceed 64 KB.
    mutating func append(_ record: Wire.ConsoleRecord, now: TimeInterval) throws -> Data? {
        let encoded = try Wire.encode(record)
        var ready: Data?
        let extra = encoded.count + (parts.isEmpty ? 0 : 1)
        if !parts.isEmpty, size + extra > Self.maxBytes { ready = flush() }
        if parts.isEmpty { openedAt = now }
        size += encoded.count + (parts.isEmpty ? 0 : 1)
        parts.append(encoded)
        return ready
    }

    /// Timer tick: returns the batch once it is 50 ms old.
    mutating func flushIfDue(now: TimeInterval) -> Data? {
        guard let openedAt, now - openedAt >= Self.window else { return nil }
        return flush()
    }

    /// JSON array body for a `consoleLog` frame, or nil when empty.
    mutating func flush() -> Data? {
        guard !parts.isEmpty else { return nil }
        var out = Data(capacity: size)
        out.append(UInt8(ascii: "["))
        for (i, p) in parts.enumerated() {
            if i > 0 { out.append(UInt8(ascii: ",")) }
            out.append(p)
        }
        out.append(UInt8(ascii: "]"))
        parts.removeAll(keepingCapacity: true)
        size = 2
        openedAt = nil
        return out
    }
}
