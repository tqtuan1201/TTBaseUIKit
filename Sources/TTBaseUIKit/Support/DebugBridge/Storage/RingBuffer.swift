//
//  RingBuffer.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  Crash-safe outbox for records the Mac has not acknowledged yet (2-TECH_DESIGN.md §4.3).
//  One file, `mmap(MAP_SHARED)`: a write lands in the kernel page cache at once, so the
//  data survives `kill -9` / a crash of the app. A power loss can still lose the last batch
//  (accepted, 5-TEST_PLAN).
//
//  File layout (little-endian):
//
//      Header (64 bytes)
//        0  magic "TTRB"         24 capacity      u32    44 droppedRecords u32
//        4  version  u32         28 writeOffset   u32    48 lastSeq        u64
//        8  sessionId (16 bytes) 32 tailOffset    u32    56 ackedSeq       u64
//                                36 recordCount   u32
//                                40 wrapCount     u32
//      Records from byte 64:
//        [len: u32][crc32: u32][seq: u64][type: u8][payload]
//        `len` counts seq + type + payload; the CRC covers the same bytes.
//        `len == 0` (or fewer than 8 bytes left) marks a wrap back to byte 64.
//
//  When full, the oldest records are overwritten — acknowledged or not. The unacknowledged
//  ones are counted in `droppedRecords` (→ `deviceInfo.droppedRecords`).
//

#if canImport(UIKit) && !os(watchOS)
import Foundation

final class RingBuffer: @unchecked Sendable {
    struct Record: Equatable, Sendable {
        var seq: UInt64
        var type: UInt8
        var payload: Data
    }

    enum OpenError: Error, Equatable {
        case io(Int32)
        /// Wrong magic / version / sizes (EC-5) — the caller deletes the file and starts over.
        case badHeader
    }

    static let magic: UInt32 = 0x4252_5454 // "TTRB" read as little-endian u32
    static let version: UInt32 = 1
    static let headerSize = 64
    /// `len` + `crc32`.
    static let frameOverhead = 8
    /// `seq` + `type`.
    static let bodyOverhead = 9
    static let minCapacity = 64 * 1024

    let url: URL
    let capacity: Int
    private let base: UnsafeMutableRawPointer
    private let lock = NSLock()
    private var closed = false
    /// Records removed from the tail since this object opened the file (in memory only).
    private var droppedSinceOpen = 0
    /// Seqs grow from tail to head (always true for rings this code writes; checked on open).
    private var ordered = true
    /// Where the last read stopped: a live record by absolute index, its offset and seq.
    /// The next read with `after ≥ seq` starts there instead of at the tail, so the sender's
    /// slice reads cost what they return, not the whole ring (F1 soak: CPU grew with the ring).
    private var hint: (index: Int, pos: Int, seq: UInt64)?

    // MARK: Open

    /// Creates (or truncates) the file and writes a fresh header.
    init(creating url: URL, capacity: Int, sessionId: UUID) throws {
        let cap = min(max(capacity, Self.minCapacity), Int(UInt32.max))
        try? FileManager.default.removeItem(at: url)
        self.url = url
        self.capacity = cap
        self.base = try Self.map(url: url, size: cap, create: true)
        base.initializeMemory(as: UInt8.self, repeating: 0, count: Self.headerSize)
        put32(0, Self.magic)
        put32(4, Self.version)
        withUnsafeBytes(of: sessionId.uuid) { base.advanced(by: 8).copyMemory(from: $0.baseAddress!, byteCount: 16) }
        put32(24, UInt32(cap))
        put32(28, UInt32(Self.headerSize))
        put32(32, UInt32(Self.headerSize))
        flush()
    }

    /// Opens an existing file. Throws `.badHeader` when it is not a ring this code wrote.
    init(opening url: URL) throws {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size >= Self.minCapacity, size <= Int(UInt32.max) else { throw OpenError.badHeader }
        self.url = url
        self.capacity = size
        self.base = try Self.map(url: url, size: size, create: false)
        // Throwing here runs deinit, which unmaps.
        guard Self.headerIsValid(base: base, size: size) else { throw OpenError.badHeader }
        ordered = lock.locked { seqsAscendLocked() }
    }

    deinit { close() }

    func close() {
        lock.locked {
            guard !closed else { return }
            closed = true
            msync(base, capacity, MS_ASYNC)
            munmap(base, capacity)
        }
    }

    private static func map(url: URL, size: Int, create: Bool) throws -> UnsafeMutableRawPointer {
        let fd = url.path.withCString { open($0, create ? (O_RDWR | O_CREAT | O_TRUNC) : O_RDWR, 0o600) }
        guard fd >= 0 else { throw OpenError.io(errno) }
        defer { Darwin.close(fd) }
        if create, ftruncate(fd, off_t(size)) != 0 { throw OpenError.io(errno) }
        guard let p = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), p != MAP_FAILED else {
            throw OpenError.io(errno)
        }
        return p
    }

    private static func headerIsValid(base: UnsafeMutableRawPointer, size: Int) -> Bool {
        func u32(_ o: Int) -> Int { Int(UInt32(littleEndian: base.loadUnaligned(fromByteOffset: o, as: UInt32.self))) }
        func u64(_ o: Int) -> UInt64 { UInt64(littleEndian: base.loadUnaligned(fromByteOffset: o, as: UInt64.self)) }
        let range = headerSize ... size
        return u32(0) == Int(magic) && u32(4) == Int(version) && u32(24) == size
            && range.contains(u32(28)) && range.contains(u32(32))
            && u32(36) <= (size - headerSize) / (frameOverhead + bodyOverhead)
            && u64(56) <= u64(48)
    }

    // MARK: Header fields

    var sessionId: UUID {
        lock.locked {
            var raw: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            withUnsafeMutableBytes(of: &raw) { $0.copyMemory(from: UnsafeRawBufferPointer(start: base.advanced(by: 8), count: 16)) }
            return UUID(uuid: raw)
        }
    }

    var lastSeq: UInt64 { lock.locked { get64(48) } }
    var ackedSeq: UInt64 { lock.locked { get64(56) } }
    var droppedRecords: Int { lock.locked { Int(get32(44)) } }
    var wrapCount: Int { lock.locked { Int(get32(40)) } }
    var count: Int { lock.locked { Int(get32(36)) } }
    /// Records the Mac has not acknowledged (some may have been overwritten — see `droppedRecords`).
    var hasUnacked: Bool { lock.locked { get64(48) > get64(56) } }

    private var writeOffset: Int { get { Int(get32(28)) } set { put32(28, UInt32(newValue)) } }
    private var tailOffset: Int { get { Int(get32(32)) } set { put32(32, UInt32(newValue)) } }
    private var recordCount: Int { get { Int(get32(36)) } set { put32(36, UInt32(newValue)) } }

    // MARK: Write

    /// Largest payload one record can carry.
    var maxPayload: Int { capacity - Self.headerSize - Self.frameOverhead - Self.bodyOverhead }

    /// Appends a batch, then schedules the header flush (`msync(MS_ASYNC)`) once.
    /// Records larger than `maxPayload` are skipped and counted as dropped. Returns how many were stored.
    @discardableResult
    func append(_ records: [Record]) -> Int {
        lock.locked {
            guard !closed else { return 0 }
            var stored = 0
            for r in records where appendLocked(r) { stored += 1 }
            msync(base, capacity, MS_ASYNC)
            return stored
        }
    }

    @discardableResult
    func append(seq: UInt64, type: UInt8, payload: Data) -> Bool {
        append([Record(seq: seq, type: type, payload: payload)]) == 1
    }

    private func appendLocked(_ r: Record) -> Bool {
        let len = Self.bodyOverhead + r.payload.count
        let size = Self.frameOverhead + len
        guard r.payload.count <= maxPayload else {
            bumpDropped(1)
            return false
        }
        var w = writeOffset
        if w + size > capacity {
            // Everything still alive after `w` belongs to the previous lap: drop it, then wrap.
            while recordCount > 0, tailOffset >= w { dropTail() }
            if capacity - w >= 4 { put32(w, 0) }
            w = Self.headerSize
            writeOffset = w
            put32(40, get32(40) &+ 1)
            if recordCount == 0 { tailOffset = w }
        }
        while recordCount > 0, tailOffset >= w, tailOffset < w + size { dropTail() }

        // Body first, header fields last: a crash mid-write leaves the old header valid.
        put64(w + 8, r.seq)
        base.storeBytes(of: r.type, toByteOffset: w + 16, as: UInt8.self)
        r.payload.withUnsafeBytes { src in
            if let p = src.baseAddress, src.count > 0 { base.advanced(by: w + 17).copyMemory(from: p, byteCount: src.count) }
        }
        let crc = CRC32.checksum(UnsafeRawBufferPointer(start: base.advanced(by: w + 8), count: len))
        put32(w + 4, crc)
        put32(w, UInt32(len))

        if recordCount > 0, r.seq <= get64(48) { ordered = false }
        if recordCount == 0 { tailOffset = w }
        writeOffset = w + size
        recordCount += 1
        if r.seq > get64(48) { put64(48, r.seq) }
        return true
    }

    /// Removes the oldest record. Unacknowledged ones count as dropped.
    private func dropTail() {
        let t = tailOffset
        let len = Int(get32(t))
        if get64(t + 8) > get64(56) { bumpDropped(1) }
        droppedSinceOpen += 1
        recordCount -= 1
        tailOffset = recordCount == 0 ? writeOffset : normalized(t + Self.frameOverhead + len)
    }

    private func bumpDropped(_ n: UInt32) { put32(44, get32(44) &+ n) }

    /// Follows the wrap marker: past the end, or a `len == 0` word, means "continue at byte 64".
    private func normalized(_ offset: Int) -> Int {
        if offset + Self.frameOverhead > capacity || get32(offset) == 0 { return Self.headerSize }
        return offset
    }

    // MARK: Ack / read

    /// The Mac stored every record up to `seq`.
    func ack(_ seq: UInt64) {
        lock.locked {
            guard !closed, seq > get64(56) else { return }
            put64(56, min(seq, get64(48)))
            msync(base, capacity, MS_ASYNC)
        }
    }

    /// Records with `seq > after`, oldest first. A record whose CRC does not match is skipped
    /// (EC-5); a broken length ends the scan — nothing after it can be located.
    func records(after: UInt64 = 0) -> [Record] {
        records(after: after, maxBytes: .max)
    }

    /// Like `records(after:)` but stops once the payloads read reach `maxBytes` (always at
    /// least one record), so the sender pulls the ring a slice at a time (§4.2).
    func records(after: UInt64, maxBytes: Int) -> [Record] {
        lock.locked {
            var out: [Record] = []
            var bytes = 0
            scanLocked(after: after) { pos, len, seq in
                let type = base.load(fromByteOffset: pos + 16, as: UInt8.self)
                out.append(Record(seq: seq, type: type, payload: Data(bytes: base.advanced(by: pos + 17), count: len - Self.bodyOverhead)))
                bytes += len - Self.bodyOverhead
                return bytes < maxBytes
            }
            return out
        }
    }

    /// How many readable records have `seq > after` (replay block size, §7.3).
    func count(after: UInt64) -> Int {
        lock.locked {
            var n = 0
            scanLocked(after: after) { _, _, _ in
                n += 1
                return true
            }
            return n
        }
    }

    /// Walks the live records oldest first and visits those with `seq > after`, CRC-checked
    /// (records at or below `after` are stepped over without hashing, so the sender's slice
    /// reads stay cheap). `visit(pos, len, seq)` returns false to stop. Lock held.
    private func scanLocked(after: UInt64, _ visit: (Int, Int, UInt64) -> Bool) {
        guard !closed else { return }
        let end = droppedSinceOpen + recordCount
        var pos = tailOffset
        var index = droppedSinceOpen
        if ordered, let h = hint, h.index >= droppedSinceOpen, h.index < end, h.seq <= after {
            // Every record before the hint has a smaller seq, so none of them is wanted.
            pos = h.pos
            index = h.index
        }
        while index < end {
            pos = normalized(pos)
            let len = Int(get32(pos))
            guard len >= Self.bodyOverhead, pos + Self.frameOverhead + len <= capacity else { return }
            let seq = get64(pos + 8)
            if seq <= after {
                hint = (index, pos, seq)
            } else if CRC32.checksum(UnsafeRawBufferPointer(start: base.advanced(by: pos + 8), count: len)) == get32(pos + 4) {
                hint = (index, pos, seq)
                guard visit(pos, len, seq) else { return }
            }
            pos += Self.frameOverhead + len
            index += 1
        }
    }

    /// True when the records' seqs grow from tail to head (one pass over the headers).
    private func seqsAscendLocked() -> Bool {
        var pos = tailOffset
        var last: UInt64 = 0
        for i in 0 ..< recordCount {
            pos = normalized(pos)
            let len = Int(get32(pos))
            guard len >= Self.bodyOverhead, pos + Self.frameOverhead + len <= capacity else { return true }
            let seq = get64(pos + 8)
            if i > 0, seq <= last { return false }
            last = seq
            pos += Self.frameOverhead + len
        }
        return true
    }

    /// Schedules the dirty pages for write-back.
    func flush() {
        lock.locked {
            guard !closed else { return }
            msync(base, capacity, MS_ASYNC)
        }
    }

    // MARK: Raw access (little-endian)

    private func get32(_ o: Int) -> UInt32 { UInt32(littleEndian: base.loadUnaligned(fromByteOffset: o, as: UInt32.self)) }
    private func get64(_ o: Int) -> UInt64 { UInt64(littleEndian: base.loadUnaligned(fromByteOffset: o, as: UInt64.self)) }
    private func put32(_ o: Int, _ v: UInt32) { base.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt32.self) }
    private func put64(_ o: Int, _ v: UInt64) { base.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt64.self) }
}

// MARK: - RingStore

/// `current.ring` + `prev.ring` in `Library/Caches/TTDebugBridge/` (§3.4, §4.3).
final class RingStore: @unchecked Sendable {
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TTDebugBridge", isDirectory: true)
    }

    let directory: URL
    let current: RingBuffer
    private let lock = NSLock()
    private var _prev: RingBuffer?

    var currentURL: URL { directory.appendingPathComponent("current.ring") }
    var prevURL: URL { directory.appendingPathComponent("prev.ring") }

    /// The previous session's unsent records, if any (`helloAck.prevSessionId`).
    var prev: RingBuffer? { lock.locked { _prev } }

    /// Called by `start()`. An old `current.ring` with unacknowledged records becomes `prev.ring`
    /// (replacing an older one: the newest crash is the one worth replaying). A file with a bad
    /// header is deleted (EC-5). A fresh `current.ring` is always created for `sessionId`.
    init(directory: URL = RingStore.defaultDirectory, capacity: Int, sessionId: UUID) throws {
        self.directory = directory
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let currentURL = directory.appendingPathComponent("current.ring")
        let prevURL = directory.appendingPathComponent("prev.ring")

        if fm.fileExists(atPath: currentURL.path) {
            let keep: Bool
            if let old = try? RingBuffer(opening: currentURL) {
                keep = old.hasUnacked && !old.records(after: old.ackedSeq).isEmpty
                old.close()
            } else {
                keep = false
            }
            if keep {
                try? fm.removeItem(at: prevURL)
                try fm.moveItem(at: currentURL, to: prevURL)
            } else {
                try? fm.removeItem(at: currentURL)
            }
        }

        if fm.fileExists(atPath: prevURL.path) {
            if let p = try? RingBuffer(opening: prevURL), p.hasUnacked {
                _prev = p
            } else {
                try? fm.removeItem(at: prevURL)
            }
        }
        current = try RingBuffer(creating: currentURL, capacity: capacity, sessionId: sessionId)
    }

    /// The Mac stored the whole replay (`ack ≥ replayEndSeq`) — forget `prev.ring`.
    func discardPrev() {
        let p: RingBuffer? = lock.locked {
            defer { _prev = nil }
            return _prev
        }
        p?.close()
        try? FileManager.default.removeItem(at: prevURL)
    }

    func close() {
        current.close()
        lock.locked { _prev }?.close()
    }
}

// MARK: - CRC32 (IEEE 802.3, same as zlib)

enum CRC32 {
    private static let table: [UInt32] = (0 ..< 256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0 ..< 8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
        return c
    }

    static func checksum(_ bytes: UnsafeRawBufferPointer) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        table.withUnsafeBufferPointer { t in
            for b in bytes { c = t[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return c ^ 0xFFFF_FFFF
    }

    static func checksum(_ data: Data) -> UInt32 { data.withUnsafeBytes { checksum($0) } }
}
#endif
