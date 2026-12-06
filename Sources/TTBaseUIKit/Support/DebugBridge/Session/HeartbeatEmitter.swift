//
//  HeartbeatEmitter.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  Liveness from the device (2-TECH_DESIGN.md §5, PROTOCOL.md §8):
//  - `heartbeat {appState, mainLagMs, t}` every 1 s on each live control connection.
//  - `appState {state}` as soon as the app state changes.
//  - Main watchdog: every 250 ms a probe is posted to the main queue; `mainLagMs` is the
//    longest wait seen since the last heartbeat (a probe still waiting counts too).
//
//  The Mac tells the three "quiet" states apart with these:
//  - breakpoint → the whole process stops, no heartbeat, no pong → Paused (AC-11);
//  - main blocked → heartbeats still come, with a big `mainLagMs` → Main thread hang (AC-12);
//  - background → `appState = background` → App in background (AC-13).
//
//  Timers run only while at least one Mac is live (idle CPU stays at 0).
//

#if canImport(UIKit) && !os(watchOS)
import Foundation
import os

// MARK: - Lag meter (pure, tested with a fake clock)

/// Main-queue lag bookkeeping. Not thread-safe; `MainWatchdog` guards it with a lock.
struct LagMeter {
    /// Watchdog tick.
    static let interval: TimeInterval = 0.25
    /// The watchdog's own timer was late by this much → the whole process was stopped
    /// (breakpoint, suspension). That gap is not main-thread lag, so it is thrown away —
    /// otherwise the Mac would flash "Main thread hang" after every Continue.
    static let pauseGap: TimeInterval = 1.0

    private var probe: (id: UInt64, sent: TimeInterval)?
    private var nextId: UInt64 = 0
    private var lastTick: TimeInterval?
    private var windowMax: TimeInterval = 0

    /// One watchdog tick. Returns the id of a new probe to post on main, or nil while the
    /// previous one is still waiting (its wait keeps growing).
    mutating func tick(now: TimeInterval) -> UInt64? {
        defer { lastTick = now }
        if let last = lastTick, now - last > Self.pauseGap { forgetPause() }
        if let p = probe {
            windowMax = max(windowMax, now - p.sent)
            return nil
        }
        nextId &+= 1
        probe = (nextId, now)
        return nextId
    }

    /// The probe ran on main.
    mutating func probeRan(id: UInt64, now: TimeInterval) {
        guard let p = probe, p.id == id else { return } // stale (from before a pause)
        windowMax = max(windowMax, now - p.sent)
        probe = nil
    }

    /// Longest lag since the last call, in ms; starts a new window.
    mutating func takeLagMs(now: TimeInterval) -> Int {
        if let last = lastTick, now - last > Self.pauseGap {
            // The heartbeat timer fired before the watchdog after a pause.
            forgetPause()
            return 0
        }
        var worst = windowMax
        if let p = probe { worst = max(worst, now - p.sent) }
        windowMax = 0
        return Int((max(0, worst) * 1000).rounded())
    }

    mutating func reset() {
        probe = nil
        lastTick = nil
        windowMax = 0
    }

    private mutating func forgetPause() {
        probe = nil
        windowMax = 0
    }
}

// MARK: - Main watchdog

final class MainWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var meter = LagMeter()
    private var timer: DispatchSourceTimer?
    private let queue: DispatchQueue
    /// Main in the app; a plain serial queue in tests.
    private let probeQueue: DispatchQueue
    private let clock: () -> TimeInterval

    init(probeQueue: DispatchQueue = .main,
         queue: DispatchQueue = DispatchQueue(label: "vn.ttbase.debugbridge.watchdog", qos: .userInitiated),
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.probeQueue = probeQueue
        self.queue = queue
        self.clock = clock
    }

    deinit { timer?.cancel() }

    var isRunning: Bool { lock.locked { timer != nil } }

    func start() {
        lock.locked {
            guard timer == nil else { return }
            meter.reset()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: LagMeter.interval, leeway: .milliseconds(20))
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.resume()
        }
    }

    func stop() {
        lock.locked {
            timer?.cancel()
            timer = nil
            meter.reset()
        }
    }

    /// Longest main-queue wait since the last call (ms).
    func takeLagMs() -> Int {
        let now = clock()
        return lock.locked { meter.takeLagMs(now: now) }
    }

    private func tick() {
        let now = clock()
        guard let id = lock.locked({ timer == nil ? nil : meter.tick(now: now) }) else { return }
        probeQueue.async { [weak self] in
            guard let self else { return }
            let ran = self.clock()
            self.lock.locked { self.meter.probeRan(id: id, now: ran) }
        }
    }
}

// MARK: - Heartbeat

/// Sends `heartbeat` / `appState` to every live control connection of one `SessionCore`.
/// Everything except `init` runs on the core's queue.
final class HeartbeatEmitter {
    static let period: TimeInterval = 1.0

    let queue: DispatchQueue
    let watchdog: MainWatchdog
    private weak var core: SessionCore?
    private var timer: DispatchSourceTimer?
    private(set) var appState: Wire.AppState
    private let log = Logger(subsystem: "vn.ttbase.debugbridge", category: "heartbeat")

    init(core: SessionCore, appState: Wire.AppState = .active, watchdog: MainWatchdog = MainWatchdog()) {
        self.core = core
        self.queue = core.queue
        self.appState = appState
        self.watchdog = watchdog
    }

    deinit {
        timer?.cancel()
        watchdog.stop()
    }

    var isRunning: Bool { timer != nil }

    /// Runs the timers while at least one Mac is live (`onPeersChanged`).
    func setActive(_ active: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        if active, timer == nil {
            watchdog.start()
            let t = DispatchSource.makeTimerSource(queue: queue)
            // First beat right away: the Mac's heartbeatAge starts fresh.
            t.schedule(deadline: .now(), repeating: Self.period, leeway: .milliseconds(50))
            t.setEventHandler { [weak self] in self?.beat() }
            timer = t
            t.resume()
        } else if !active, let t = timer {
            t.cancel()
            timer = nil
            watchdog.stop()
        }
    }

    /// App state changed: tell every Mac now, and carry it in the next heartbeats.
    func setAppState(_ state: Wire.AppState) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard state != appState else { return }
        appState = state
        broadcast(.appState, Wire.AppStateMessage(state: state))
    }

    func beat() {
        dispatchPrecondition(condition: .onQueue(queue))
        let hb = Wire.Heartbeat(appState: appState, mainLagMs: watchdog.takeLagMs(), t: Wire.nowMs())
        broadcast(.heartbeat, hb)
    }

    private func broadcast<T: Encodable>(_ type: WireType, _ body: T) {
        guard let core else { return }
        let payload: Data
        do {
            payload = try Wire.encode(body)
        } catch {
            return log.warning("\(type) not encodable: \(String(describing: error), privacy: .public)")
        }
        for link in core.links.values where link.isLive && link.channel == .control {
            core.send(WireMessage(type: type, body: payload), on: link)
        }
    }
}
#endif
