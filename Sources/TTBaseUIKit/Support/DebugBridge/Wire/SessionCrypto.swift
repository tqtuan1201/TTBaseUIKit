//
//  SessionCrypto.swift
//  DebugCore — Wire Protocol v1 (Protocol/PROTOCOL.md §6, §8)
//

import CryptoKit
import Foundation

enum SessionCrypto {
    static let hmacSize = 32
    static let nonceSize = 16
    static let secretSize = 32

    /// `SHA256("ttbdebug/v1/unpaired")` — public; only proves a frame is intact, never who sent it.
    static let unpairedKey = SymmetricKey(data: Data(SHA256.hash(data: Data("ttbdebug/v1/unpaired".utf8))))

    /// `K0` for the handshake: the pairing secret if known, otherwise `unpairedKey`.
    static func handshakeKey(pairingSecret: Data?) -> SymmetricKey {
        guard let secret = pairingSecret else { return unpairedKey }
        return SymmetricKey(data: secret)
    }

    /// `HKDF<SHA256>(K0, salt: nonceM ‖ nonceD, info: "ttbdebug/v1/" + channel, 32)`.
    static func sessionKey(k0: SymmetricKey, nonceM: Data, nonceD: Data, channel: Wire.Channel) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: k0,
            salt: nonceM + nonceD,
            info: Data(("ttbdebug/v1/" + channel.rawValue).utf8),
            outputByteCount: 32
        )
    }

    static func mac(_ data: Data, key: SymmetricKey) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: key))
    }

    /// Constant-time comparison (CryptoKit's `isValidAuthenticationCode`).
    static func verify(_ tag: Data, for data: Data, key: SymmetricKey) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: data, using: key)
    }

    static func randomBytes(_ count: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &g) })
    }

    static func makeNonce() -> Data { randomBytes(nonceSize) }
    static func makePairingSecret() -> Data { randomBytes(secretSize) }

    // MARK: Relay URL policy (§8)

    /// A relay URL both sides accept: `wss://` to any host, `ws://` only to a loopback or
    /// private-network host. Frames are signed, not encrypted, so a clear-text relay on the
    /// internet would let anyone on the path read the logs.
    static func isAllowedRelay(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else { return false }
        switch scheme {
        case "wss": return true
        case "ws": return isPrivateHost(host)
        default: return false
        }
    }

    /// Loopback, link-local, RFC 1918 / CGNAT IPv4, ULA / link-local IPv6, `localhost` and `.local`.
    static func isPrivateHost(_ rawHost: String) -> Bool {
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") { return true }
        if host.contains(":") { // IPv6
            if host == "::1" { return true }
            if host.hasPrefix("::ffff:") { return isPrivateHost(String(host.dropFirst(7))) }
            guard let first = host.split(separator: ":", omittingEmptySubsequences: false).first,
                  let word = UInt16(first, radix: 16) else { return false }
            return word & 0xFE00 == 0xFC00 /* fc00::/7 */ || word & 0xFFC0 == 0xFE80 /* fe80::/10 */
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let o = parts.compactMap { UInt8($0) }
        guard o.count == 4 else { return false }
        switch (o[0], o[1]) {
        case (127, _), (10, _), (192, 168), (169, 254): return true
        case (172, 16 ... 31): return true
        case (100, 64 ... 127): return true // CGNAT / tailnets
        default: return false
        }
    }

    /// §8: first 16 bytes of `HMAC-SHA256(pairingSecret, "ttbdebug/v1/room")`, lowercase hex.
    static func relayRoom(pairingSecret: Data) -> String {
        let tag = mac(Data("ttbdebug/v1/room".utf8), key: SymmetricKey(data: pairingSecret))
        return tag.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Pairing QR URI (§6.4)

struct PairingURI: Equatable, Sendable {
    static let scheme = "ttbdebug"
    static let lifetime: TimeInterval = 5 * 60
    /// Clock difference between Mac and device that a fresh code may carry.
    static let clockSkew: TimeInterval = 60
    static let maxNameLength = 64

    var macId: UUID
    var macName: String
    var secret: Data
    /// Unix seconds.
    var expiresAt: Int64
    var relay: URL?

    enum ParseError: Error, Equatable {
        case notPairURI, unsupportedVersion, missingField(String), badSecret, expired
    }

    var uri: String {
        var s = "\(Self.scheme)://pair?v=1&m=\(macId.uuidString)&n=\(Self.percentEncode(macName))"
        s += "&s=\(Self.base64URL(secret))&e=\(expiresAt)"
        if let relay { s += "&r=\(Self.percentEncode(relay.absoluteString))" }
        return s
    }

    static func parse(_ string: String, now: Date = Date()) throws -> PairingURI {
        guard let comps = URLComponents(string: string), comps.scheme == scheme, comps.host == "pair" else {
            throw ParseError.notPairURI
        }
        var q: [String: String] = [:]
        for item in comps.queryItems ?? [] { q[item.name] = item.value }
        guard q["v"] == "1" else { throw ParseError.unsupportedVersion }
        guard let m = q["m"], let macId = UUID(uuidString: m) else { throw ParseError.missingField("m") }
        guard let rawName = q["n"] else { throw ParseError.missingField("n") }
        // The name is shown in toasts and lists: no control characters, bounded length.
        let name = String(String.UnicodeScalarView(rawName.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        }).prefix(maxNameLength))
        guard let s = q["s"] else { throw ParseError.missingField("s") }
        guard let secret = fromBase64URL(s), secret.count == SessionCrypto.secretSize else { throw ParseError.badSecret }
        guard let e = q["e"], let exp = Int64(e) else { throw ParseError.missingField("e") }
        let nowSec = Int64(now.timeIntervalSince1970)
        guard nowSec <= exp else { throw ParseError.expired }
        // A code is valid for `lifetime` from when the Mac made it; a later expiry is forged.
        guard exp <= nowSec + Int64(lifetime + clockSkew) else { throw ParseError.missingField("e") }
        // Only a WebSocket URL with a host can be a relay.
        let relay = q["r"].flatMap(URL.init(string:)).flatMap { SessionCrypto.isAllowedRelay($0) ? $0 : nil }
        return PairingURI(macId: macId, macName: name, secret: secret, expiresAt: exp, relay: relay)
    }

    private static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func percentEncode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }

    static func base64URL(_ d: Data) -> String {
        d.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func fromBase64URL(_ s: String) -> Data? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: b)
    }
}
