//
//  APICapture.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  `TTDebugBridge.logAPI` → `Wire.APILog`. Bodies are cut on the calling thread
//  (copy of the prefix only) so a 50 MB response never reaches the session (AC-17).
//

#if canImport(UIKit) && !os(watchOS)
import Foundation

enum APICapture {
    static func record(_ record: TTDebugBridge.APIRecord,
                       maxInlineBody: Int,
                       redactedHeaders: Set<String> = TTDebugBridge.Config.defaultRedactedHeaders,
                       runtime: BridgeRuntime = .shared) {
        guard runtime.acceptsRecords else { return }
        runtime.submit(.api(makeLog(record, maxInlineBody: maxInlineBody, redactedHeaders: redactedHeaders)))
    }

    static let redactedValue = "<redacted>"

    /// `redactedHeaders` must be lowercased (Config does that).
    static func makeLog(_ r: TTDebugBridge.APIRecord, maxInlineBody: Int,
                        redactedHeaders: Set<String> = TTDebugBridge.Config.defaultRedactedHeaders) -> Wire.APILog {
        let req = cut(r.requestBody, limit: maxInlineBody)
        let res = cut(r.responseBody, limit: maxInlineBody)
        let truncated = req.truncated || res.truncated
        // `fullSize` = size of the largest original body, set only when something was cut.
        let fullSize = truncated ? max(r.requestBody?.count ?? 0, r.responseBody?.count ?? 0) : nil
        return Wire.APILog(durationMs: r.duration.map { Int(($0 * 1000).rounded()) },
                           error: r.error,
                           fullSize: fullSize,
                           id: r.id,
                           method: r.method.uppercased(),
                           reqBody: req.data,
                           reqHeaders: redact(r.requestHeaders, redactedHeaders),
                           resBody: res.data,
                           resHeaders: r.responseHeaders.map { redact($0, redactedHeaders) },
                           status: r.status,
                           truncated: truncated,
                           ts: Wire.nowMs(r.date),
                           url: r.url)
    }

    static func redact(_ headers: [String: String], _ names: Set<String>) -> [String: String] {
        guard !names.isEmpty else { return headers }
        var out = headers
        for key in headers.keys where names.contains(key.lowercased()) { out[key] = redactedValue }
        return out
    }

    static func cut(_ data: Data?, limit: Int) -> (data: Data?, truncated: Bool) {
        guard let data else { return (nil, false) }
        guard data.count > limit else { return (data, false) }
        return (Data(data.prefix(limit)), true)
    }
}
#endif
