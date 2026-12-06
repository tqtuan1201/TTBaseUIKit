//
//  CaptureTests.swift
//  TTBaseUIKitTests/DebugBridge — B8: perf sampler (AC-25), perfMetrics/deviceInfo as ring
//  records (AC-17), screenshot on media with the JPEG off main (AC-22, AC-24), Mac → device
//  commands (AC-23 device side).
//

import CoreGraphics
import CryptoKit
import Foundation
import UIKit
import XCTest
@testable import TTBaseUIKit

// MARK: - Fakes

final class FakeFrames: FrameCounting, @unchecked Sendable {
    private let lock = NSLock()
    private var _started = false
    var perTake = 12

    var started: Bool { lock.locked { _started } }
    func start() { lock.locked { _started = true } }
    func stop() { lock.locked { _started = false } }
    func take() -> Int { lock.locked { perTake } }
}

private let fakeScreen = Wire.DeviceInfo.Screen(h: 844, scale: 3, w: 390)
private let fakeStats = ProcessStats(cpu: 12.5, memMB: 80, threads: 9)

private func testImage(width: Int, height: Int) -> CGImage? {
    guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ctx.makeImage()
}

// MARK: - Process stats / sampler (no network)

final class PerformanceSamplerTests: XCTestCase {
    private let queue = DispatchQueue(label: "SamplerTests")
    private let ui = DispatchQueue(label: "SamplerTests.ui")

    private func makeSampler(frames: FakeFrames, period: Double = 0.3) -> PerformanceSampler {
        PerformanceSampler(identity: .current(deviceName: "Test Device"), queue: queue, period: period,
                           frames: frames, stats: { fakeStats }, uiQueue: ui, screen: { fakeScreen })
    }

    func testDefaultPeriodIsTwoSeconds() {
        XCTAssertEqual(PerformanceSampler.period, 2.0)
        let s = PerformanceSampler(identity: .current(deviceName: "x"), frames: FakeFrames())
        XCTAssertEqual(s.period, 2.0)
    }

    func testProcessStatsAreSane() throws {
        let s = try XCTUnwrap(ProcessStats.current())
        XCTAssertGreaterThanOrEqual(s.cpu, 0)
        XCTAssertGreaterThan(s.threads, 0)
        XCTAssertGreaterThan(s.memMB, 0)
        XCTAssertNotNil(ProcessStats.footprintMB())
    }

    func testIdleUntilActiveThenSamplesAndStops() throws {
        let frames = FakeFrames()
        let sampler = makeSampler(frames: frames)
        var samples: [Wire.PerfMetrics] = [] // on queue
        var infos: [Wire.DeviceInfo] = []
        sampler.onSample = { samples.append($0) }
        sampler.onDeviceInfo = { infos.append($0) }

        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertFalse(sampler.isRunning, "no Mac → no timer")
        XCTAssertFalse(frames.started, "no Mac → no display link")
        XCTAssertTrue(queue.sync { samples.isEmpty })

        sampler.setActive(true)
        Thread.sleep(forTimeInterval: 0.75) // ticks at 0, 0.3, 0.6
        XCTAssertTrue(sampler.isRunning)
        XCTAssertTrue(frames.started)
        let got = queue.sync { samples }
        XCTAssertGreaterThanOrEqual(got.count, 2)
        XCTAssertNil(got[0].fps, "first sample has no window")
        let fps = try XCTUnwrap(got[1].fps)
        XCTAssertEqual(Double(fps), 12 / 0.3, accuracy: 12, "12 frames over ~0.3 s")
        XCTAssertEqual(got[0].cpu, 12.5)
        XCTAssertEqual(got[0].memMB, 80)
        XCTAssertEqual(got[0].threads, 9)
        XCTAssertLessThan(abs(got[0].ts - Wire.nowMs()), 5_000)

        let info = try XCTUnwrap(queue.sync { infos }.first)
        XCTAssertEqual(queue.sync { infos.count }, 1, "once per activation")
        XCTAssertEqual(info.screen, fakeScreen)
        XCTAssertEqual(info.droppedRecords, 0, "filled by the Outbox")
        XCTAssertFalse(info.model.isEmpty)
        XCTAssertFalse(info.osVersion.isEmpty)
        XCTAssertEqual(info.locale, Locale.current.identifier)

        sampler.setActive(false)
        XCTAssertFalse(sampler.isRunning)
        XCTAssertFalse(frames.started)
        let count = queue.sync { samples.count }
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(queue.sync { samples.count }, count, "stopped")
    }

    func testBackgroundHasNoFps() throws {
        let frames = FakeFrames()
        let sampler = makeSampler(frames: frames, period: 0.2)
        var samples: [Wire.PerfMetrics] = []
        sampler.onSample = { samples.append($0) }
        sampler.setAppState(.background)
        sampler.setActive(true)
        Thread.sleep(forTimeInterval: 0.55)
        let bg = queue.sync { samples }
        XCTAssertGreaterThanOrEqual(bg.count, 2)
        XCTAssertTrue(bg.allSatisfy { $0.fps == nil }, "nothing is drawn in the background")

        sampler.setAppState(.active)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertNotNil(queue.sync { samples }.last?.fps, "fps back once a window passed in the foreground")
        sampler.setActive(false)
    }
}

// MARK: - Over a loopback session

final class CaptureSessionTests: XCTestCase {
    private let queue = DispatchQueue(label: "CaptureTests")
    private let ui = DispatchQueue(label: "CaptureTests.ui")
    private let uiKey = DispatchSpecificKey<Bool>()
    private var dir: URL!
    private var ring: RingStore!
    private var core: SessionCore!
    private var outbox: Outbox!
    private var store: PairingStore!
    private var listener: DebugListener?
    private var port: UInt16 = 0
    private var macs: [FakeMac] = []
    private var warnings: [String] = [] // on queue

    private var sampler: PerformanceSampler!
    private var frames = FakeFrames()
    private var screenshots: ScreenshotService!
    private var commands: CommandHandler!
    private var emitter: HeartbeatEmitter!
    /// Render hook (ui queue): default draws `w × h` scaled.
    private var renderDelay: TimeInterval = 0
    private var renderGate: DispatchSemaphore?
    private var renders = 0 // on ui
    private var encodeChecks: [Bool] = [] // on queue
    private var applied: [CommandHandler.Style] = [] // on ui

    override func setUpWithError() throws {
        ui.setSpecific(key: uiKey, value: true)
        dir = .testRingDirectory()
        let sessionId = UUID()
        ring = try RingStore(directory: dir, capacity: 4 * 1024 * 1024, sessionId: sessionId)
        store = PairingStore(backend: MemoryKeychain())
        core = SessionCore(queue: queue, store: store, sessionId: sessionId,
                           identity: .current(deviceName: "Test Device"))
        core.onWarning = { [unowned self] in warnings.append($0) }
        outbox = Outbox(ring: ring, queue: queue)
        outbox.onWarning = { [unowned self] in warnings.append($0) }
        outbox.attach(core)

        sampler = PerformanceSampler(identity: core.identity, period: 0.3, frames: frames,
                                     stats: { fakeStats }, uiQueue: ui, screen: { fakeScreen })
        sampler.onSample = { [outbox] in outbox!.submit(.perf($0)) }
        sampler.onDeviceInfo = { [outbox] in outbox!.submit(.device($0)) }
        emitter = HeartbeatEmitter(core: core, watchdog: MainWatchdog(probeQueue: DispatchQueue(label: "probe")))
        core.onPeersChanged = { [emitter = emitter!, sampler = sampler!] in
            emitter.setActive(!$0.isEmpty)
            sampler.setActive(!$0.isEmpty)
        }

        let key = uiKey
        screenshots = ScreenshotService(core: core, uiQueue: ui, render: { [unowned self] scale in
            renders += 1
            renderGate?.wait()
            if renderDelay > 0 { Thread.sleep(forTimeInterval: renderDelay) }
            return testImage(width: Int(100 * scale), height: Int(200 * scale))
        }, encode: { [unowned self] image, quality in
            let offUI = DispatchQueue.getSpecific(key: key) == nil && !Thread.isMainThread
            queue.async { self.encodeChecks.append(offUI) }
            return ScreenshotService.jpeg(image, quality: quality)
        })
        screenshots.onWarning = { [unowned self] in warnings.append($0) }
        commands = CommandHandler(core: core, uiQueue: ui, applyAppearance: { [unowned self] style in
            applied.append(style)
        })
        commands.onWarning = { [unowned self] in warnings.append($0) }
        IncomingRouter.install(on: core, commands: commands, screenshots: screenshots)

        let base = UInt16.random(in: 52000 ... 60000)
        let made = DebugListener(ports: base ... base + 7, queue: queue)
        made.onConnection = { [core = core!] in core.accept($0, link: .simulator) }
        let ready = expectation(description: "listener ready")
        made.onEvent = { [unowned self] event in
            if case .ready(let p) = event, port == 0 { port = p; ready.fulfill() }
        }
        made.start()
        listener = made
        wait(for: [ready], timeout: 5)
    }

    override func tearDown() {
        renderGate?.signal()
        macs.forEach { $0.close() }
        macs = []
        listener?.cancel()
        listener = nil
        sampler?.setActive(false)
        queue.sync { emitter?.setActive(false) }
        ring?.close()
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private var secret = Data()
    private var macId = UUID()

    private func liveMac() throws -> FakeMac {
        secret = SessionCrypto.makePairingSecret()
        macId = UUID()
        store.save(secret: secret, macId: macId, macName: "Mac")
        let mac = FakeMac(port: port, queue: queue, macId: macId, macName: "Mac")
        macs.append(mac)
        XCTAssertTrue(mac.waitReady())
        let k0 = SymmetricKey(data: secret)
        try mac.hello(key: k0)
        XCTAssertNotNil(mac.expectHelloAck(k0: k0))
        return mac
    }

    private func mediaMac() throws -> FakeMac {
        let mac = FakeMac(port: port, queue: queue, macId: macId, macName: "Mac")
        macs.append(mac)
        XCTAssertTrue(mac.waitReady())
        let k0 = SymmetricKey(data: secret)
        try mac.hello(key: k0, channel: .media, sessionId: core.sessionId)
        XCTAssertNotNil(mac.expectHelloAck(k0: k0, channel: .media))
        return mac
    }

    private func settle(_ seconds: Double = 0.15) {
        Thread.sleep(forTimeInterval: seconds)
        queue.sync {}
    }

    private func request(_ mac: FakeMac, id: UUID = UUID(), scale: Double = 0.5, quality: Double = 0.6) throws -> UUID {
        try mac.sendLive(.screenshotRequest, body: Wire.encode(Wire.ScreenshotRequest(id: id, quality: quality, scale: scale)))
        return id
    }

    private func chunk(_ mac: FakeMac, _ seconds: Double = 5) throws -> (WireFrame, ScreenshotChunkHeader, Data) {
        let (frame, message) = try XCTUnwrap(mac.nextMessage(seconds), "no screenshotChunk")
        XCTAssertEqual(frame.type, .screenshotChunk)
        let (header, jpeg) = try ScreenshotChunkHeader.decode(message.body)
        return (frame, header, jpeg)
    }

    private func command(_ mac: FakeMac, _ name: String, args: JSONValue? = nil) throws -> Wire.CommandResult {
        let id = UUID()
        try mac.sendLive(.command, body: Wire.encode(Wire.Command(args: args, id: id, name: name)))
        let (frame, message) = try XCTUnwrap(mac.nextMessage(3), "no commandResult")
        XCTAssertEqual(frame.type, .commandResult)
        XCTAssertTrue(frame.flags.contains(.hmac), "signed")
        let result = try Wire.decode(Wire.CommandResult.self, from: message.body)
        XCTAssertEqual(result.id, id)
        return result
    }

    // MARK: AC-25 / AC-17 — perf as ring records

    func testPerfAndDeviceInfoFlowAfterResumeAndStopWhenMacLeaves() throws {
        XCTAssertFalse(sampler.isRunning, "no Mac → idle")
        let mac = try liveMac()
        XCTAssertNil(mac.nextFrame(0.3), "ring data waits for resume")
        try mac.resume(Wire.Resume())

        var perf: [Wire.PerfMetrics] = []
        var info: Wire.DeviceInfo?
        let deadline = Date().addingTimeInterval(3)
        while (perf.count < 2 || info == nil), deadline.timeIntervalSinceNow > 0,
              let (frame, message) = mac.nextMessage(1) {
            switch frame.type {
            case .perfMetrics: perf.append(try Wire.decode(Wire.PerfMetrics.self, from: message.body))
            case .deviceInfo: info = try Wire.decode(Wire.DeviceInfo.self, from: message.body)
            default: XCTFail("unexpected \(frame.type)")
            }
        }
        XCTAssertGreaterThanOrEqual(perf.count, 2)
        XCTAssertNil(perf[0].fps)
        XCTAssertNotNil(perf[1].fps)
        XCTAssertEqual(perf[0].cpu, 12.5)
        let device = try XCTUnwrap(info)
        XCTAssertEqual(device.screen, fakeScreen)
        XCTAssertEqual(device.droppedRecords, queue.sync { ring.current.droppedRecords })
        XCTAssertGreaterThanOrEqual(queue.sync { ring.current.lastSeq }, 3, "stored in the ring")

        mac.close()
        let stop = Date().addingTimeInterval(3)
        while sampler.isRunning, stop.timeIntervalSinceNow > 0 { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertFalse(sampler.isRunning)
        XCTAssertFalse(frames.started)
    }

    // MARK: AC-22 / AC-24 — screenshot

    func testScreenshotOnMediaReturnsJpegEncodedOffUI() throws {
        _ = try liveMac()
        let media = try mediaMac()
        let id = try request(media, scale: 0.5)
        let (frame, header, jpeg) = try chunk(media)
        XCTAssertEqual(header.id, id)
        XCTAssertEqual(header.width, 50)
        XCTAssertEqual(header.height, 100)
        XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8], "JPEG SOI")
        XCTAssertFalse(frame.flags.contains(.deflate), "media is never deflated")
        XCTAssertEqual(queue.sync { encodeChecks }, [true], "encoded off the ui queue and off main")
        XCTAssertEqual(ui.sync { renders }, 1)
    }

    func testScreenshotRequestOnControlIsDropped() throws {
        let mac = try liveMac()
        _ = try request(mac)
        settle(0.3)
        XCTAssertEqual(ui.sync { renders }, 0)
        XCTAssertTrue(queue.sync { warnings }.contains { $0.contains("screenshotRequest on control dropped") })
        XCTAssertNil(mac.nextFrame(0.2))
    }

    func testRequestsWhileBusyCollapseToNewest() throws {
        _ = try liveMac()
        let media = try mediaMac()
        let gate = DispatchSemaphore(value: 0)
        renderGate = gate
        let first = try request(media)
        settle(0.2) // first capture is drawing
        _ = try request(media)
        _ = try request(media)
        let last = try request(media)
        settle(0.2)
        renderGate = nil
        gate.signal()
        let a = try chunk(media)
        let b = try chunk(media)
        XCTAssertEqual(a.1.id, first)
        XCTAssertEqual(b.1.id, last, "the middle requests were replaced")
        XCTAssertNil(media.nextFrame(0.4), "only two captures")
        XCTAssertEqual(ui.sync { renders }, 2)
    }

    func testHeartbeatsKeepFlowingDuringScreenshot() throws {
        let control = try liveMac()
        let media = try mediaMac()
        XCTAssertNotNil(control.nextLiveness(1))
        control.drainLiveness()
        renderDelay = 2.2
        let id = try request(media)
        let start = Date()
        let one = try XCTUnwrap(control.nextLiveness(1.5), "heartbeat while drawing")
        XCTAssertEqual(one.type, .heartbeat)
        XCTAssertNotNil(control.nextLiveness(1.5))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.2, "both beats before the capture ended")
        XCTAssertEqual(try chunk(media, 3).1.id, id)
    }

    // MARK: AC-23 (device side) — commands

    func testCommands() throws {
        let mac = try liveMac()
        let ping = try command(mac, "ping")
        XCTAssertTrue(ping.ok)
        if case .object(let o) = ping.data, case .int(let t) = o["t"] {
            XCTAssertLessThan(abs(t - Wire.nowMs()), 5_000)
        } else {
            XCTFail("ping data {t}")
        }

        let dark = try command(mac, "setAppearance", args: .object(["style": .string("dark")]))
        XCTAssertTrue(dark.ok)
        XCTAssertEqual(dark.data, .object(["style": .string("dark")]))
        XCTAssertEqual(ui.sync { applied }, [.dark], "applied before the result")
        XCTAssertTrue(try command(mac, "setAppearance", args: .object(["style": .string("system")])).ok)
        XCTAssertEqual(ui.sync { applied }, [.dark, .system])

        let bad = try command(mac, "setAppearance", args: .object(["style": .string("purple")]))
        XCTAssertFalse(bad.ok)
        XCTAssertEqual(bad.error, "badArgs")
        XCTAssertEqual(try command(mac, "setAppearance").error, "badArgs")

        let unknown = try command(mac, "reboot")
        XCTAssertFalse(unknown.ok)
        XCTAssertEqual(unknown.error, "unknownCommand")
        XCTAssertEqual(ui.sync { applied }.count, 2)
    }

    func testCommandOnMediaIsDropped() throws {
        _ = try liveMac()
        let media = try mediaMac()
        try media.sendLive(.command, body: Wire.encode(Wire.Command(args: nil, id: UUID(), name: "ping")))
        settle(0.3)
        XCTAssertNil(media.nextFrame(0.2))
        XCTAssertTrue(queue.sync { warnings }.contains { $0.contains("command on media dropped") })
    }

    func testStyleMapping() {
        XCTAssertEqual(CommandHandler.Style.light.uiStyle, .light)
        XCTAssertEqual(CommandHandler.Style.dark.uiStyle, .dark)
        XCTAssertEqual(CommandHandler.Style.system.uiStyle, .unspecified)
        XCTAssertEqual(ScreenshotService.clampQuality(.nan), 0.7)
        XCTAssertEqual(ScreenshotService.clampQuality(5), 1)
        XCTAssertEqual(ScreenshotService.clampScale(0), 0.1)
        XCTAssertEqual(ScreenshotService.clampScale(.infinity), 1)
    }

    /// AC-22 on a real device: encoding must never outrank control (ping, heartbeat).
    func testSessionQueueOutranksWorkQueue() {
        XCTAssertEqual(DebugTransport.sessionQueue.qos.qosClass, .userInitiated)
        XCTAssertEqual(DebugTransport.workQueue.qos.qosClass, .utility)
    }
}
