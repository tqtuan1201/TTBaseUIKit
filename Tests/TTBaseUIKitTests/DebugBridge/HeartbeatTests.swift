//
//  HeartbeatTests.swift
//  TTBaseUIKitTests/DebugBridge — B6: main watchdog lag (AC-11/AC-12), heartbeat + appState
//  over a loopback session (PROTOCOL.md §8), lifecycle → `bye{suspended}` / reopen (AC-13, EC-7).
//

import CryptoKit
import Foundation
import UIKit
import XCTest
@testable import TTBaseUIKit

// MARK: - Lag meter (fake clock)

final class LagMeterTests: XCTestCase {
    func testQuickProbesReportSmallLag() {
        var m = LagMeter()
        var now = 0.0
        for _ in 0 ..< 4 {
            let id = m.tick(now: now)!
            m.probeRan(id: id, now: now + 0.004)
            now += 0.25
        }
        XCTAssertEqual(m.takeLagMs(now: now), 4)
        XCTAssertEqual(m.takeLagMs(now: now), 0, "a new window starts")
    }

    func testBlockedMainGrowsWhileProbePending() {
        var m = LagMeter()
        XCTAssertNotNil(m.tick(now: 0))
        XCTAssertNil(m.tick(now: 0.25), "no second probe while the first waits")
        XCTAssertNil(m.tick(now: 0.5))
        XCTAssertNil(m.tick(now: 0.75))
        XCTAssertEqual(m.takeLagMs(now: 0.8), 800, "the pending probe counts")
        m.probeRan(id: 1, now: 1.2)
        XCTAssertEqual(m.takeLagMs(now: 1.25), 1200)
    }

    func testProcessPauseIsNotLag() {
        var m = LagMeter()
        XCTAssertNotNil(m.tick(now: 0))
        // Breakpoint: nothing runs for 5 s, then the watchdog ticks again.
        let id = m.tick(now: 5)
        XCTAssertNotNil(id, "the old probe is forgotten, a fresh one goes out")
        m.probeRan(id: 1, now: 5.01) // stale probe from before the pause
        m.probeRan(id: id!, now: 5.01)
        XCTAssertEqual(m.takeLagMs(now: 5.2), 10)
    }

    func testHeartbeatFirstAfterPauseReportsZero() {
        var m = LagMeter()
        XCTAssertNotNil(m.tick(now: 0))
        XCTAssertEqual(m.takeLagMs(now: 4), 0, "heartbeat timer fired before the watchdog")
        XCTAssertNotNil(m.tick(now: 4.01), "pending probe dropped")
    }
}

// MARK: - Main watchdog

final class MainWatchdogTests: XCTestCase {
    func testBlockedProbeQueueReportsLag() {
        let probe = DispatchQueue(label: "fake-main")
        let dog = MainWatchdog(probeQueue: probe)
        dog.start()
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertLessThan(dog.takeLagMs(), 100, "idle queue")

        probe.async { Thread.sleep(forTimeInterval: 0.9) }
        Thread.sleep(forTimeInterval: 0.95)
        let lag = dog.takeLagMs()
        XCTAssertGreaterThanOrEqual(lag, 600)
        XCTAssertLessThan(lag, 1_000, "under the pause gap: real lag, not a pause")
        dog.stop()
        XCTAssertFalse(dog.isRunning)
    }
}

// MARK: - Heartbeat over a loopback session

final class HeartbeatEmitterTests: XCTestCase {
    private let queue = DispatchQueue(label: "HeartbeatTests")
    private var core: SessionCore!
    private var emitter: HeartbeatEmitter!
    private var store: PairingStore!
    private var listener: DebugListener?
    private var port: UInt16 = 0
    private var macs: [FakeMac] = []

    override func setUpWithError() throws {
        store = PairingStore(backend: MemoryKeychain())
        core = SessionCore(queue: queue, store: store, sessionId: UUID(),
                           identity: .current(deviceName: "Test Device"))
        emitter = HeartbeatEmitter(core: core, watchdog: MainWatchdog(probeQueue: DispatchQueue(label: "probe")))
        core.onPeersChanged = { [emitter = emitter!] in emitter.setActive(!$0.isEmpty) }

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
        macs.forEach { $0.close() }
        macs = []
        listener?.cancel()
        queue.sync { emitter?.setActive(false) }
        super.tearDown()
    }

    private func liveMac() throws -> FakeMac {
        let secret = SessionCrypto.makePairingSecret()
        let macId = UUID()
        store.save(secret: secret, macId: macId, macName: "Mac")
        let mac = FakeMac(port: port, queue: queue, macId: macId, macName: "Mac")
        macs.append(mac)
        XCTAssertTrue(mac.waitReady())
        let k0 = SymmetricKey(data: secret)
        try mac.hello(key: k0)
        XCTAssertNotNil(mac.expectHelloAck(k0: k0))
        return mac
    }

    func testHeartbeatEverySecondOnControlWithConnectionSeq() throws {
        XCTAssertFalse(queue.sync { emitter.isRunning }, "idle: no timer")
        let mac = try liveMac()
        let start = Date()
        let first = try XCTUnwrap(mac.nextLiveness(1), "first beat right away")
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        XCTAssertEqual(first.type, .heartbeat)
        let hb = try Wire.decode(Wire.Heartbeat.self, from: first.payload)
        XCTAssertEqual(hb.appState, .active)
        XCTAssertLessThan(hb.mainLagMs, 500)
        XCTAssertLessThan(abs(hb.t - Wire.nowMs()), 2_000)

        let second = try XCTUnwrap(mac.nextLiveness(2))
        let gap = Date().timeIntervalSince(start)
        XCTAssertGreaterThan(gap, 0.8)
        XCTAssertLessThan(gap, 1.6)
        XCTAssertEqual(second.seq, first.seq + 1, "connection-scope seq, control lane")
        XCTAssertNil(mac.nextFrame(0.2), "nothing else: no data before resume")
    }

    func testAppStateSentAtOnceAndCarriedInHeartbeats() throws {
        let mac = try liveMac()
        XCTAssertNotNil(mac.nextLiveness(1))
        queue.async { [emitter] in emitter!.setAppState(.background) }
        let msg = try XCTUnwrap(mac.nextLiveness(0.5))
        XCTAssertEqual(msg.type, .appState)
        XCTAssertEqual(try Wire.decode(Wire.AppStateMessage.self, from: msg.payload).state, .background)
        let next = try XCTUnwrap(mac.nextLiveness(2))
        XCTAssertEqual(try Wire.decode(Wire.Heartbeat.self, from: next.payload).appState, .background)

        queue.async { [emitter] in emitter!.setAppState(.background) }
        let again = try XCTUnwrap(mac.nextLiveness(2))
        XCTAssertEqual(again.type, .heartbeat, "same state: no new appState")
    }

    func testTimersStopWhenLastMacLeaves() throws {
        let mac = try liveMac()
        XCTAssertNotNil(mac.nextLiveness(1))
        XCTAssertTrue(queue.sync { emitter.isRunning && emitter.watchdog.isRunning })
        mac.close()
        let deadline = Date().addingTimeInterval(3)
        while queue.sync(execute: { emitter.isRunning }), deadline.timeIntervalSinceNow > 0 {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertFalse(queue.sync { emitter.isRunning })
        XCTAssertFalse(emitter.watchdog.isRunning)
    }
}

// MARK: - Lifecycle

final class FakeBackgroundTasks: BackgroundTaskRunner {
    // The observer ends tasks on the main queue while tests poll from other
    // threads, so every access goes through one lock.
    private let lock = NSLock()
    private var _grant = true
    private var _begun: [(id: Int, expire: () -> Void)] = []
    private var _ended: [Int] = []

    var grant: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _grant }
        set { lock.lock(); _grant = newValue; lock.unlock() }
    }
    var begun: [(id: Int, expire: () -> Void)] { lock.lock(); defer { lock.unlock() }; return _begun }
    var ended: [Int] { lock.lock(); defer { lock.unlock() }; return _ended }

    func begin(name: String, expiration: @escaping () -> Void) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard _grant else { return nil }
        _begun.append((_begun.count + 1, expiration))
        return _begun.count
    }

    func end(_ id: Int) { lock.lock(); _ended.append(id); lock.unlock() }
}

final class LifecycleObserverTests: XCTestCase {
    private let center = NotificationCenter()
    private let tasks = FakeBackgroundTasks()
    private var states: [Wire.AppState] = []
    private var suspends = 0
    private var resumes = 0
    private var live = true
    private var observer: LifecycleObserver?

    private func make() -> LifecycleObserver {
        let o = LifecycleObserver(center: center, tasks: tasks, initialState: .active)
        o.onAppState = { [unowned self] in states.append($0) }
        o.onSuspend = { [unowned self] done in suspends += 1; done() }
        o.onResume = { [unowned self] in resumes += 1 }
        o.hasLivePeer = { [unowned self] in live }
        observer = o
        return o
    }

    private func post(_ name: Notification.Name) { center.post(name: name, object: nil) }

    private func spin() { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }

    func testBackgroundWithMacKeepsSessionUntilExpiry() {
        let o = make()
        post(UIApplication.willResignActiveNotification)
        post(UIApplication.didEnterBackgroundNotification)
        XCTAssertEqual(states, [.inactive, .background])
        XCTAssertEqual(tasks.begun.count, 1)
        XCTAssertEqual(suspends, 0, "background task running: session stays")

        tasks.begun[0].expire()
        XCTAssertEqual(suspends, 1)
        XCTAssertTrue(o.isSuspended)
        spin()
        XCTAssertEqual(tasks.ended, [1], "task ended once bye was queued")

        post(UIApplication.willEnterForegroundNotification)
        post(UIApplication.didBecomeActiveNotification)
        XCTAssertEqual(resumes, 1)
        XCTAssertFalse(o.isSuspended)
        XCTAssertEqual(states, [.inactive, .background, .inactive, .active])
    }

    func testBackgroundWithoutMacSuspendsAtOnce() {
        live = false
        let o = make()
        post(UIApplication.didEnterBackgroundNotification)
        XCTAssertEqual(suspends, 1)
        XCTAssertTrue(tasks.begun.isEmpty)
        XCTAssertTrue(o.isSuspended)
    }

    func testNoBackgroundTimeSuspendsAtOnce() {
        tasks.grant = false
        _ = make()
        post(UIApplication.didEnterBackgroundNotification)
        XCTAssertEqual(suspends, 1)
    }

    func testQuickReturnEndsTaskWithoutSuspend() {
        _ = make()
        post(UIApplication.didEnterBackgroundNotification)
        post(UIApplication.willEnterForegroundNotification)
        post(UIApplication.didBecomeActiveNotification)
        XCTAssertEqual(tasks.ended, [1])
        XCTAssertEqual(suspends, 0)
        XCTAssertEqual(resumes, 0)
        tasks.begun[0].expire() // late expiry after the task ended: nothing happens to the session
        XCTAssertEqual(suspends, 0)
    }

    func testControlCenterIsInactiveNotBackground() {
        _ = make()
        post(UIApplication.willResignActiveNotification)
        post(UIApplication.didBecomeActiveNotification)
        XCTAssertEqual(states, [.inactive, .active])
        XCTAssertTrue(tasks.begun.isEmpty)
    }
}

// MARK: - Runtime: background → bye{suspended} → foreground → reconnect

final class LifecycleRuntimeTests: XCTestCase {
    func testBackgroundExpirySuspendsAndForegroundReopens() throws {
        let center = NotificationCenter()
        let tasks = FakeBackgroundTasks()
        let env = LifecycleEnvironment(center: center, tasks: tasks, initialState: { .active })
        let runtime = BridgeRuntime(opensListener: true, store: PairingStore(backend: MemoryKeychain()),
                                    ringDirectory: .testRingDirectory(), lifecycle: env,
                                    rendezvousEnvironment: nil)
        runtime.toastPresenter = nil
        defer { runtime.resetForTesting() }
        let base = UInt16.random(in: 52000 ... 60000)
        runtime.start(TTDebugBridge.Config(portRange: base ... base + 7))
        let port = try XCTUnwrap(waitPort(runtime))

        let secret = SessionCrypto.makePairingSecret()
        let macId = UUID()
        runtime.store.save(secret: secret, macId: macId, macName: "Mac")
        let k0 = SymmetricKey(data: secret)
        let mac = FakeMac(port: port, queue: DebugTransport.sessionQueue, macId: macId, macName: "Mac").ignoresPerf()
        XCTAssertTrue(mac.waitReady())
        try mac.hello(key: k0)
        XCTAssertNotNil(mac.expectHelloAck(k0: k0))
        try mac.resume(Wire.Resume())
        let beat = try XCTUnwrap(mac.nextLiveness(1))
        XCTAssertEqual(try Wire.decode(Wire.Heartbeat.self, from: beat.payload).appState, .active)
        XCTAssertTrue(waitState(runtime) { if case .live = $0 { return true } else { return false } })

        // Background: appState goes out at once, the session stays while the task runs.
        mac.drainLiveness()
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        var sawBackground = false
        for _ in 0 ..< 3 {
            guard let f = mac.nextLiveness(1.5) else { break }
            if f.type == .appState {
                XCTAssertEqual(try Wire.decode(Wire.AppStateMessage.self, from: f.payload).state, .background)
                sawBackground = true
                break
            }
        }
        XCTAssertTrue(sawBackground, "appState{background} sent at once")
        XCTAssertNotEqual(runtime.state, .suspended, "the task still runs")
        XCTAssertEqual(tasks.begun.count, 1)

        // Expiry: every Mac hears bye{suspended}, the listener closes.
        tasks.begun[0].expire()
        mac.expectBye(.suspended, key: mac.sessionKey)
        XCTAssertEqual(runtime.state, .suspended)
        XCTAssertNil(runtime.listeningPort)
        let ended = expectation(description: "task ended")
        DispatchQueue.global().async {
            while tasks.ended.isEmpty { Thread.sleep(forTimeInterval: 0.02) }
            ended.fulfill()
        }
        // 0.3 s bye grace plus two queue hops; allow headroom on a busy machine.
        wait(for: [ended], timeout: 10)
        XCTAssertEqual(tasks.ended, [1])

        // Foreground: the listener opens again and a Mac can resume.
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let port2 = try XCTUnwrap(waitPort(runtime))
        XCTAssertTrue(waitState(runtime) { if case .listening = $0 { return true } else { return false } })
        let mac2 = FakeMac(port: port2, queue: DebugTransport.sessionQueue, macId: macId, macName: "Mac").ignoresPerf()
        XCTAssertTrue(mac2.waitReady())
        try mac2.hello(key: k0)
        XCTAssertNotNil(mac2.expectHelloAck(k0: k0))
        let beat2 = try XCTUnwrap(mac2.nextLiveness(1))
        XCTAssertEqual(try Wire.decode(Wire.Heartbeat.self, from: beat2.payload).appState, .active)

        runtime.stop()
        mac2.expectBye(.stopped, key: mac2.sessionKey)
    }

    func testBackgroundWithNoMacSuspendsAtOnce() throws {
        let center = NotificationCenter()
        let tasks = FakeBackgroundTasks()
        let runtime = BridgeRuntime(opensListener: true, store: PairingStore(backend: MemoryKeychain()),
                                    ringDirectory: .testRingDirectory(),
                                    lifecycle: LifecycleEnvironment(center: center, tasks: tasks, initialState: { .active }),
                                    rendezvousEnvironment: nil)
        defer { runtime.resetForTesting() }
        let base = UInt16.random(in: 52000 ... 60000)
        runtime.start(TTDebugBridge.Config(portRange: base ... base + 7))
        XCTAssertNotNil(waitPort(runtime))
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(runtime.state, .suspended)
        XCTAssertTrue(tasks.begun.isEmpty)
        runtime.stop()
        XCTAssertEqual(runtime.state, .idle)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertNil(runtime.listeningPort, "stopped: foreground does not reopen")
    }

    private func waitPort(_ runtime: BridgeRuntime) -> UInt16? {
        let deadline = Date().addingTimeInterval(5)
        while runtime.listeningPort == nil, deadline.timeIntervalSinceNow > 0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return runtime.listeningPort
    }

    private func waitState(_ runtime: BridgeRuntime, _ match: (TTDebugBridge.State) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while !match(runtime.state), deadline.timeIntervalSinceNow > 0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return match(runtime.state)
    }
}
