//
//  Envelope.swift
//  DebugCore — Wire Protocol v1 (Protocol/PROTOCOL.md §3)
//
//  [type u8][flags u8][seq varint][len varint][payload][hmac 32?]
//

import Compression
import CryptoKit
import Foundation

// MARK: - Flags & errors

struct WireFlags: OptionSet, Hashable, Sendable {
    let rawValue: UInt8
    init(rawValue: UInt8) { self.rawValue = rawValue }

    static let deflate = WireFlags(rawValue: 1 << 0)
    static let hmac = WireFlags(rawValue: 1 << 1)
    static let replay = WireFlags(rawValue: 1 << 2)
    static let chunk = WireFlags(rawValue: 1 << 3)
    static let lastChunk = WireFlags(rawValue: 1 << 4)

    static let reservedMask: UInt8 = 0xE0
}

/// Raw values match the `expect.error` strings in `Protocol/fixtures/*.json`.
enum WireError: String, Error, Equatable, Sendable {
    case reservedFlags
    case nonCanonicalVarint
    case varintOverflow
    case lengthMismatch
    case tooLarge
    case hmacRequired
    case badHmac
    case missingKey
    case decompressFailed
    case badChunk
    case badReplayHeader
    case badPayload
}

enum WireLimits {
    /// §11: max wire payload and max inflated payload.
    static let maxPayload = 16 * 1024 * 1024
    /// §3.2: compress only bodies larger than this.
    static let compressThreshold = 4096
    static let chunkHeaderSize = 12
    static let replayHeaderSize = 24
    /// Max data bytes per chunk so `header + data` stays within `maxPayload`.
    static let maxChunkData = maxPayload - chunkHeaderSize
    /// §3.4: at most 2 chunk ids and 64 MiB being assembled per connection.
    static let maxAssemblingChunks = 2
    static let maxAssemblingBytes = 64 * 1024 * 1024
}

// MARK: - Frame

/// One envelope as it is on the wire (payload still compressed / chunked).
struct WireFrame: Equatable, Sendable {
    var type: WireType
    var flags: WireFlags
    var seq: UInt64
    /// Payload bytes exactly as on the wire.
    var payload: Data
    var hmac: Data?
    /// `type‖flags‖seq‖len‖payload` — the bytes the HMAC covers.
    var signedBytes: Data
}

/// A decoded message: inflated, reassembled, replay header split off.
struct WireMessage: Equatable, Sendable {
    struct Replay: Equatable, Hashable, Sendable {
        var originSessionId: UUID
        var originSeq: UInt64
    }

    var type: WireType
    var seq: UInt64
    var body: Data
    var replay: Replay?

    init(type: WireType, seq: UInt64 = 0, body: Data, replay: Replay? = nil) {
        self.type = type
        self.seq = seq
        self.body = body
        self.replay = replay
    }
}

// MARK: - Codec

enum WireCodec {

    /// Step 1 of §3.3: header, reserved bits, canonical varints, exact length.
    static func parse(_ data: Data) throws -> WireFrame {
        let bytes = Data(data) // rebase to startIndex 0
        guard bytes.count >= 4 else { throw WireError.lengthMismatch }
        let type = WireType(bytes[0])
        let flagsByte = bytes[1]
        guard flagsByte & WireFlags.reservedMask == 0 else { throw WireError.reservedFlags }
        let flags = WireFlags(rawValue: flagsByte)
        if flags.contains(.lastChunk), !flags.contains(.chunk) { throw WireError.reservedFlags }

        var offset = 2
        let seq = try Varint.decode(bytes, at: &offset)
        let len = try Varint.decode(bytes, at: &offset)
        guard len <= UInt64(WireLimits.maxPayload) else { throw WireError.tooLarge }

        let macSize = flags.contains(.hmac) ? SessionCrypto.hmacSize : 0
        let expected = offset + Int(len) + macSize
        guard bytes.count == expected else { throw WireError.lengthMismatch }

        let payloadEnd = offset + Int(len)
        let payload = bytes.subdata(in: offset ..< payloadEnd)
        let hmac = macSize > 0 ? bytes.subdata(in: payloadEnd ..< expected) : nil
        return WireFrame(type: type, flags: flags, seq: seq, payload: payload, hmac: hmac,
                         signedBytes: bytes.subdata(in: 0 ..< payloadEnd))
    }

    /// Step 2 of §3.3. `key == nil` means "no key yet" — only acceptable when the type does not need HMAC.
    static func verify(_ frame: WireFrame, link: WireLink, key: SymmetricKey?) throws {
        if frame.type.requiresHMAC(on: link), !frame.flags.contains(.hmac) { throw WireError.hmacRequired }
        guard let tag = frame.hmac else { return }
        guard let key else { throw WireError.missingKey }
        guard SessionCrypto.verify(tag, for: frame.signedBytes, key: key) else { throw WireError.badHmac }
    }

    static func decode(_ data: Data, link: WireLink, key: SymmetricKey?) throws -> WireFrame {
        let frame = try parse(data)
        try verify(frame, link: link, key: key)
        return frame
    }

    /// Writes one envelope. Signs when the type requires it on `link` or when `sign` is forced.
    static func seal(type: WireType, flags: WireFlags = [], seq: UInt64, payload: Data,
                     link: WireLink, key: SymmetricKey?, sign: Bool = false) throws -> Data {
        guard payload.count <= WireLimits.maxPayload else { throw WireError.tooLarge }
        var flags = flags
        flags.remove(.hmac)
        let needsMac = sign || type.requiresHMAC(on: link)
        if needsMac {
            guard key != nil else { throw WireError.missingKey }
            flags.insert(.hmac)
        }
        var out = Data(capacity: payload.count + 24 + (needsMac ? SessionCrypto.hmacSize : 0))
        out.append(type.rawValue)
        out.append(flags.rawValue)
        Varint.encode(seq, into: &out)
        Varint.encode(UInt64(payload.count), into: &out)
        out.append(payload)
        if needsMac, let key { out.append(SessionCrypto.mac(out, key: key)) }
        return out
    }

    /// Steps 1–3 of §3.2: replay header → chunk split → per-piece deflate.
    /// Returns `(flags, wirePayload)` per envelope; the caller assigns `seq` and seals each.
    static func pieces(for message: WireMessage, chunkId: UInt64 = 0,
                       maxChunkData: Int = WireLimits.maxChunkData) -> [(flags: WireFlags, payload: Data)] {
        var body = Data()
        var baseFlags: WireFlags = []
        if let replay = message.replay {
            body.append(contentsOf: replay.originSessionId.wireBytes)
            body.append(UInt64BE: replay.originSeq)
            baseFlags.insert(.replay)
        }
        body.append(message.body)

        var raw: [(WireFlags, Data)] = []
        let step = max(1, min(maxChunkData, WireLimits.maxChunkData))
        if body.count > step {
            var index: UInt32 = 0
            var start = body.startIndex
            while start < body.endIndex {
                let end = min(start + step, body.endIndex)
                var piece = Data(capacity: WireLimits.chunkHeaderSize + (end - start))
                piece.append(UInt64BE: chunkId)
                piece.append(UInt32BE: index)
                piece.append(body[start ..< end])
                var f = baseFlags.union(.chunk)
                if end == body.endIndex { f.insert(.lastChunk) }
                raw.append((f, piece))
                index += 1
                start = end
            }
        } else {
            raw.append((baseFlags, body))
        }

        return raw.map { flags, piece in
            if message.type.isCompressible, piece.count > WireLimits.compressThreshold,
               let packed = Deflate.compress(piece), packed.count < piece.count {
                return (flags.union(.deflate), packed)
            }
            return (flags, piece)
        }
    }

    /// Convenience: pieces + seal with consecutive sequence numbers from `nextSeq`.
    static func encode(_ message: WireMessage, link: WireLink, key: SymmetricKey?,
                       nextSeq: () -> UInt64, chunkId: UInt64 = 0) throws -> [Data] {
        try pieces(for: message, chunkId: chunkId).map { flags, payload in
            try seal(type: message.type, flags: flags, seq: nextSeq(), payload: payload, link: link, key: key)
        }
    }
}

// MARK: - Reader (steps 4–6 of §3.3)

/// Turns verified frames into messages. One per connection; not thread-safe (owned by the connection's queue).
struct WireReader {
    private struct Assembly {
        var type: WireType
        var flags: WireFlags
        var nextIndex: UInt32
        var data: Data
        var order: Int
    }

    private var assemblies: [UInt64: Assembly] = [:]
    private var counter = 0

    var assemblingCount: Int { assemblies.count }
    var assemblingBytes: Int { assemblies.values.reduce(0) { $0 + $1.data.count } }

    /// Returns nil while a chunked message is incomplete.
    mutating func read(_ frame: WireFrame) throws -> WireMessage? {
        var payload = frame.payload
        if frame.flags.contains(.deflate) {
            guard let inflated = Deflate.decompress(payload, limit: WireLimits.maxPayload) else {
                throw WireError.decompressFailed
            }
            payload = inflated
        }

        var body: Data
        if frame.flags.contains(.chunk) {
            guard let assembled = try assemble(frame: frame, piece: payload) else { return nil }
            body = assembled
        } else {
            body = payload
        }

        var replay: WireMessage.Replay?
        if frame.flags.contains(.replay) {
            guard body.count >= WireLimits.replayHeaderSize else { throw WireError.badReplayHeader }
            let b = Data(body)
            let id = UUID(wireBytes: b.subdata(in: 0 ..< 16))
            let seq = b.readUInt64BE(at: 16)
            replay = WireMessage.Replay(originSessionId: id, originSeq: seq)
            body = b.subdata(in: WireLimits.replayHeaderSize ..< b.count)
        }
        return WireMessage(type: frame.type, seq: frame.seq, body: Data(body), replay: replay)
    }

    private mutating func assemble(frame: WireFrame, piece: Data) throws -> Data? {
        let p = Data(piece)
        guard p.count >= WireLimits.chunkHeaderSize else { throw WireError.badChunk }
        let chunkId = p.readUInt64BE(at: 0)
        let index = p.readUInt32BE(at: 8)
        let data = p.subdata(in: WireLimits.chunkHeaderSize ..< p.count)

        if var a = assemblies[chunkId] {
            guard a.type == frame.type, a.nextIndex == index else {
                assemblies[chunkId] = nil
                throw WireError.badChunk
            }
            a.data.append(data)
            a.nextIndex += 1
            assemblies[chunkId] = a
        } else {
            guard index == 0 else { throw WireError.badChunk }
            counter += 1
            assemblies[chunkId] = Assembly(type: frame.type, flags: frame.flags, nextIndex: 1, data: data, order: counter)
        }
        evictIfNeeded(keeping: chunkId)

        // Evicted itself: a single message larger than the whole assembly budget.
        guard let a = assemblies[chunkId] else { throw WireError.tooLarge }
        guard frame.flags.contains(.lastChunk) else { return nil }
        assemblies[chunkId] = nil
        return a.data
    }

    /// §3.4: ≤ 2 ids and ≤ 64 MiB; drop the oldest other assembly first.
    private mutating func evictIfNeeded(keeping current: UInt64) {
        while assemblies.count > WireLimits.maxAssemblingChunks || assemblingBytes > WireLimits.maxAssemblingBytes {
            guard let oldest = assemblies.filter({ $0.key != current }).min(by: { $0.value.order < $1.value.order }) else {
                assemblies[current] = nil
                return
            }
            assemblies[oldest.key] = nil
        }
    }

    mutating func reset() { assemblies.removeAll() }
}

// MARK: - Screenshot chunk header (type 0x31)

struct ScreenshotChunkHeader: Equatable, Sendable {
    static let size = 20
    var id: UUID
    var width: UInt16
    var height: UInt16

    func encode(jpeg: Data) -> Data {
        var d = Data(capacity: Self.size + jpeg.count)
        d.append(contentsOf: id.wireBytes)
        d.append(UInt16BE: width)
        d.append(UInt16BE: height)
        d.append(jpeg)
        return d
    }

    static func decode(_ payload: Data) throws -> (ScreenshotChunkHeader, Data) {
        let p = Data(payload)
        guard p.count >= size else { throw WireError.badPayload }
        let header = ScreenshotChunkHeader(id: UUID(wireBytes: p.subdata(in: 0 ..< 16)),
                                           width: p.readUInt16BE(at: 16), height: p.readUInt16BE(at: 18))
        return (header, p.subdata(in: size ..< p.count))
    }
}

// MARK: - Raw DEFLATE (RFC 1951) via Compression.framework

enum Deflate {
    static func compress(_ input: Data) -> Data? {
        run(input, operation: COMPRESSION_STREAM_ENCODE, limit: Int.max)
    }

    /// Returns nil on corrupt input or when the output would exceed `limit`.
    static func decompress(_ input: Data, limit: Int) -> Data? {
        run(input, operation: COMPRESSION_STREAM_DECODE, limit: limit)
    }

    private static func run(_ input: Data, operation: compression_stream_operation, limit: Int) -> Data? {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, operation, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(stream) }

        let bufferSize = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        var output = Data()
        return input.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Data? in
            stream.pointee.src_ptr = src.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(buffer)
            stream.pointee.src_size = src.count
            let flags = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
            while true {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = bufferSize
                let status = compression_stream_process(stream, flags)
                let produced = bufferSize - stream.pointee.dst_size
                if produced > 0 {
                    guard output.count + produced <= limit else { return nil }
                    output.append(buffer, count: produced)
                }
                switch status {
                case COMPRESSION_STATUS_OK:
                    // Decoder stuck with no input left and no output → truncated stream.
                    if produced == 0, stream.pointee.src_size == 0 { return nil }
                case COMPRESSION_STATUS_END:
                    return output
                default:
                    return nil
                }
            }
        }
    }
}

// MARK: - Byte helpers

extension UUID {
    /// 16 bytes in RFC 4122 order.
    var wireBytes: [UInt8] {
        let u = uuid
        return [u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15]
    }

    init(wireBytes d: Data) {
        let b = [UInt8](d.prefix(16)) + [UInt8](repeating: 0, count: max(0, 16 - d.count))
        self.init(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                         b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}

extension Data {
    mutating func append(UInt64BE v: UInt64) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }
    mutating func append(UInt32BE v: UInt32) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }
    mutating func append(UInt16BE v: UInt16) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }

    /// `offset` is relative to `startIndex`.
    func readUInt64BE(at offset: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0 ..< 8 { v = v << 8 | UInt64(self[startIndex + offset + i]) }
        return v
    }

    func readUInt32BE(at offset: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in 0 ..< 4 { v = v << 8 | UInt32(self[startIndex + offset + i]) }
        return v
    }

    func readUInt16BE(at offset: Int) -> UInt16 {
        UInt16(self[startIndex + offset]) << 8 | UInt16(self[startIndex + offset + 1])
    }

    var hexString: String { map { String(format: "%02x", $0) }.joined() }

    init?(hexString: String) {
        let chars = Array(hexString.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = Self.nibble(chars[i]), let lo = Self.nibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        self = out
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 48 ... 57: return c - 48
        case 65 ... 70: return c - 55
        case 97 ... 102: return c - 87
        default: return nil
        }
    }
}
