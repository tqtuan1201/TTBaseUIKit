//
//  ScreenshotService.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  `screenshotRequest` → `screenshotChunk` on the media connection (2-TECH_DESIGN.md §4.5,
//  PROTOCOL.md §10, AC-22):
//  1. main: the foreground scene's visible windows, bottom to top, are drawn with
//     `drawHierarchy(afterScreenUpdates: false)` into a `CGImage` — the only main-thread work;
//  2. work queue: JPEG via `CGImageDestination` (never on main);
//  3. session queue: `[id 16B][w u16][h u16][JPEG]` on the media lane — binary, never
//     deflated, and the scheduler keeps only the newest frame waiting, so control
//     (heartbeat, ping) never queues behind pixels.
//  One capture at a time; requests that arrive meanwhile collapse to the latest one.
//
//  `quality` is clamped to 0.05…1; `scale` is a fraction of the screen's native pixels,
//  clamped to 0.1…1 (0.5 on a 3× iPhone → a 1.5× image).
//

#if canImport(UIKit) && !os(watchOS)
import Foundation
import ImageIO
import os
import UIKit

final class ScreenshotService {
    /// Draws the screen at `scale` of its native pixels. Runs on `uiQueue` (main).
    typealias Renderer = (_ scale: Double) -> CGImage?
    /// JPEG bytes. Runs on the work queue.
    typealias Encoder = (_ image: CGImage, _ quality: Double) -> Data?

    let queue: DispatchQueue
    private weak var core: SessionCore?
    private let uiQueue: DispatchQueue
    private let workQueue: DispatchQueue
    private let render: Renderer
    private let encode: Encoder
    private let log = Logger(subsystem: "vn.ttbase.debugbridge", category: "screenshot")

    // Session queue
    private var busy = false
    private var pending: (request: Wire.ScreenshotRequest, link: Weak<SessionLink>)?
    /// Dropped request / failed capture (tests).
    var onWarning: ((String) -> Void)?

    init(core: SessionCore,
         uiQueue: DispatchQueue = .main,
         workQueue: DispatchQueue = DebugTransport.workQueue,
         render: @escaping Renderer = ScreenshotService.renderScreen,
         encode: @escaping Encoder = ScreenshotService.jpeg) {
        self.core = core
        self.queue = core.queue
        self.uiQueue = uiQueue
        self.workQueue = workQueue
        self.render = render
        self.encode = encode
    }

    static func clampQuality(_ q: Double) -> Double { q.isFinite ? min(max(q, 0.05), 1) : 0.7 }
    static func clampScale(_ s: Double) -> Double { s.isFinite ? min(max(s, 0.1), 1) : 1 }

    /// A `screenshotRequest` from `link` (session queue).
    func handle(_ message: WireMessage, on link: SessionLink) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard link.channel == .media else { return warn("screenshotRequest on control dropped") }
        guard var request = try? Wire.decode(Wire.ScreenshotRequest.self, from: message.body) else {
            return warn("unreadable screenshotRequest")
        }
        request.quality = Self.clampQuality(request.quality)
        request.scale = Self.clampScale(request.scale)
        if busy {
            pending = (request, Weak(link)) // the newest one wins
            return
        }
        capture(request, for: Weak(link))
    }

    private func capture(_ request: Wire.ScreenshotRequest, for link: Weak<SessionLink>) {
        busy = true
        let render = self.render, encode = self.encode, workQueue = self.workQueue, queue = self.queue
        uiQueue.async { [weak self] in
            let image = render(request.scale)
            workQueue.async {
                let jpeg = image.flatMap { encode($0, request.quality) }
                queue.async { self?.finish(request, image: image, jpeg: jpeg, link: link) }
            }
        }
    }

    private func finish(_ request: Wire.ScreenshotRequest, image: CGImage?, jpeg: Data?, link: Weak<SessionLink>) {
        busy = false
        if let image, let jpeg, let target = link.value, target.isLive, let core {
            let header = ScreenshotChunkHeader(id: request.id,
                                               width: UInt16(clamping: image.width),
                                               height: UInt16(clamping: image.height))
            core.send(WireMessage(type: .screenshotChunk, body: header.encode(jpeg: jpeg)), on: target)
        } else if image == nil {
            warn("screenshot \(request.id) skipped: no window to draw")
        } else if jpeg == nil {
            warn("screenshot \(request.id) skipped: JPEG encoding failed")
        }
        if let next = pending {
            pending = nil
            capture(next.request, for: next.link)
        }
    }

    private func warn(_ text: String) {
        log.warning("\(text, privacy: .public)")
        onWarning?(text)
    }

    // MARK: Defaults

    /// Main: the foreground scene's visible windows (app + alerts + keyboard), bottom to top.
    static func renderScreen(scale: Double) -> CGImage? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            return nil
        }
        let windows = scene.windows
            .filter { !$0.isHidden && $0.alpha > 0.01 && !$0.bounds.isEmpty }
            .sorted { $0.windowLevel < $1.windowLevel }
        guard !windows.isEmpty else { return nil }
        let bounds = scene.coordinateSpace.bounds
        let format = UIGraphicsImageRendererFormat()
        format.scale = scene.screen.scale * CGFloat(scale)
        format.opaque = true
        let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
            for window in windows {
                window.drawHierarchy(in: window.frame, afterScreenUpdates: false)
            }
        }
        return image.cgImage
    }

    /// Work queue: baseline JPEG.
    static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(dest, image, options)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}

/// A weak reference that can sit in a tuple / closure.
struct Weak<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
}
#endif
