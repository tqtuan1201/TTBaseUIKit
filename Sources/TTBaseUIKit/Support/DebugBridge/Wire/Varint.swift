//
//  Varint.swift
//  DebugCore — Wire Protocol v1 (Protocol/PROTOCOL.md §3.1)
//
//  Unsigned LEB128, at most 10 bytes (UInt64). Decoding rejects non-shortest forms.
//

import Foundation

enum Varint {
    static let maxBytes = 10

    static func encode(_ value: UInt64, into out: inout Data) {
        var v = value
        while v >= 0x80 {
            out.append(UInt8(truncatingIfNeeded: v) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
    }

    static func encode(_ value: UInt64) -> Data {
        var d = Data()
        encode(value, into: &d)
        return d
    }

    static func size(of value: UInt64) -> Int {
        var v = value, n = 1
        while v >= 0x80 { v >>= 7; n += 1 }
        return n
    }

    /// Reads one varint starting at `offset` (absolute index into `bytes`) and advances it.
    /// - Throws: `WireError.lengthMismatch` (ran out of bytes), `.varintOverflow`, `.nonCanonicalVarint`.
    static func decode(_ bytes: Data, at offset: inout Int) throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var count = 0
        while true {
            guard offset < bytes.endIndex else { throw WireError.lengthMismatch }
            let byte = bytes[offset]
            offset += 1
            count += 1
            if count == maxBytes, byte > 0x01 { throw WireError.varintOverflow }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 {
                if count > 1, byte == 0 { throw WireError.nonCanonicalVarint }
                return result
            }
            if count == maxBytes { throw WireError.varintOverflow }
            shift += 7
        }
    }

    /// Decodes a buffer that must contain exactly one varint.
    static func decodeExact(_ bytes: Data) throws -> UInt64 {
        var offset = bytes.startIndex
        let v = try decode(bytes, at: &offset)
        guard offset == bytes.endIndex else { throw WireError.lengthMismatch }
        return v
    }
}
