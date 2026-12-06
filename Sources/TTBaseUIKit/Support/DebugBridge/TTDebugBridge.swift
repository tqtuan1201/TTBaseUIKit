//
//  TTDebugBridge.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  Public facade of the bridge to the TTBDebugPlus Mac app (2-TECH_DESIGN.md §8).
//  Every call is safe from any thread. Transport, session, ring buffer and pairing
//  storage live behind this file (Transport/, Session/, Storage/, Capture/).
//
//  Status: B8 — API surface is final. `start()` opens the loopback listener; connections go
//  to `SessionCore` (handshake, USB pairing, HMAC, seq). State: `.listening` → `.live(peer)`
//  once a Mac finished `hello`. Pairing secrets live in the Keychain (`PairingStore`).
//  Records go to `Outbox`: batched, written to `current.ring`, sent to every Mac after its
//  `resume` (resend from the ring on reconnect, `prev.ring` replay after a crash).
//  B6: `HeartbeatEmitter` (heartbeat + main watchdog, 1 s while a Mac is live) and
//  `LifecycleObserver` (background → `bye{suspended}`, listener closed → `.suspended`;
//  foreground → listener opens again).
//  B7: in the Simulator the bound port is published in a rendezvous file on the Mac
//  (`SimulatorRendezvous`); removed when the listener closes.
//  B8: `PerformanceSampler` (perfMetrics every 2 s + deviceInfo while a Mac is live),
//  `ScreenshotService` (media: drawn on main, JPEG off main) and `CommandHandler`
//  (`ping`, `setAppearance`), routed from `SessionCore.onMessage` by `IncomingRouter`.
//  B9: `RemotePaths` — LAN listener on every interface + Bonjour `_ttbdebug._tcp` once a Mac
//  was paired by QR, and one `RelayLink` per paired Mac with a relay URL. `start()` is
//  idempotent and serialised (`controlLock`, EC-15) and removes the 2.x defaults once
//  (`LegacyCleanup`, AC-37).
//

#if canImport(UIKit) && !os(watchOS)
import Foundation
import UIKit
import os

public enum TTDebugBridge {
    // MARK: Types

    /// How the device reaches the Mac.
    public enum Path: String, Equatable, Sendable, CaseIterable {
        case usb, simulator, lan, relay
    }

    /// The Mac on the other end of a live session.
    public struct Peer: Equatable, Sendable {
        public var macId: UUID?
        public var macName: String
        public var path: Path

        public init(macId: UUID?, macName: String, path: Path) {
            self.macId = macId
            self.macName = macName
            self.path = path
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        /// Every port in `Config.portRange` is taken (EC-3).
        case noFreePort(ClosedRange<UInt16>)
    }

    public enum State: Equatable, Sendable {
        /// `start()` not called, or `stop()` called.
        case idle
        /// Listener open, no Mac yet.
        case listening(port: UInt16)
        case live(Peer)
        /// The app went to the background: every Mac heard `bye{suspended}` and the listener
        /// is closed until the app comes back (AC-13, EC-7).
        case suspended
        case failed(Failure)
    }

    public enum LogLevel: String, Equatable, Sendable, CaseIterable {
        case debug, info, notice, warning, error, fault
    }

    /// One HTTP exchange for `logAPI(_:)`. Bodies are cut at `Config.maxInlineBody`.
    public struct APIRecord: Sendable {
        public var id: UUID
        public var date: Date
        public var method: String
        public var url: String
        public var requestHeaders: [String: String]
        public var requestBody: Data?
        public var status: Int?
        public var responseHeaders: [String: String]?
        public var responseBody: Data?
        public var duration: TimeInterval?
        public var error: String?

        public init(id: UUID = UUID(),
                    date: Date = Date(),
                    method: String,
                    url: String,
                    requestHeaders: [String: String] = [:],
                    requestBody: Data? = nil,
                    status: Int? = nil,
                    responseHeaders: [String: String]? = nil,
                    responseBody: Data? = nil,
                    duration: TimeInterval? = nil,
                    error: String? = nil) {
            self.id = id
            self.date = date
            self.method = method
            self.url = url
            self.requestHeaders = requestHeaders
            self.requestBody = requestBody
            self.status = status
            self.responseHeaders = responseHeaders
            self.responseBody = responseBody
            self.duration = duration
            self.error = error
        }
    }

    /// A Mac this device trusts (paired by QR or over USB).
    public struct PairedMac: Equatable, Sendable, Identifiable {
        public var id: UUID { macId }
        public var macId: UUID
        public var macName: String
        public var pairedAt: Date

        // Written out: the module's global `==(Date, Date)` (Date+Config.swift) makes the
        // synthesized one ambiguous and crashes SILGen.
        public static func == (lhs: PairedMac, rhs: PairedMac) -> Bool {
            lhs.macId == rhs.macId && lhs.macName == rhs.macName
                && lhs.pairedAt.compare(rhs.pairedAt) == .orderedSame
        }
    }

    public enum PairError: Error, Equatable, Sendable {
        /// Not a `ttbdebug://pair?...` code, or a field is missing / malformed.
        case invalidCode
        /// The code is older than 5 minutes — ask the Mac for a new one.
        case expired
        /// The Mac speaks a newer pairing version than this SDK.
        case unsupportedVersion
    }

    // MARK: Lifecycle

    /// Opens the bridge. Calling it again with the same config does nothing; with a different
    /// config it restarts. Safe to call from several threads at once (EC-15).
    public static func start(_ config: Config = Config()) {
        BridgeRuntime.shared.start(config)
    }

    /// Closes the bridge and every session. State goes back to `.idle`.
    public static func stop() {
        BridgeRuntime.shared.stop()
    }

    /// Stops, then starts again with the last config (the default one if `start` was never
    /// called). The status screen's Start / Retry: `start` with the same config is a no-op,
    /// so it cannot leave `.failed` on its own.
    public static func restart() {
        BridgeRuntime.shared.restart()
    }

    /// Latest state.
    public static var state: State { BridgeRuntime.shared.state }

    /// Current state first, then every change. Each access returns a new stream;
    /// it ends when the consuming task is cancelled.
    public static var states: AsyncStream<State> { BridgeRuntime.shared.makeStateStream() }

    // MARK: Logging

    /// Sends one console line to the Mac. Cheap on the calling thread (AC-24).
    public static func log(_ message: String,
                           level: LogLevel = .debug,
                           subsystem: String? = nil,
                           category: String? = nil,
                           file: String = #fileID,
                           line: Int = #line) {
        ConsoleCapture.record(message, level: level, subsystem: subsystem, category: category,
                              file: file, line: line)
    }

    /// Sends one HTTP exchange to the Mac (AC-17, AC-24).
    public static func logAPI(_ record: APIRecord) {
        let config = BridgeRuntime.shared.config
        APICapture.record(record, maxInlineBody: config.maxInlineBody, redactedHeaders: config.redactedHeaders)
    }

    // MARK: Pairing

    /// Pairs with the Mac whose QR (`ttbdebug://pair?...`) was scanned.
    @discardableResult
    public static func pair(fromQR code: String) throws -> PairedMac {
        try BridgeRuntime.shared.pair(fromQR: code)
    }

    /// Forgets a Mac. Its next connection over LAN/relay needs a new QR.
    public static func unpair(macId: UUID) {
        BridgeRuntime.shared.unpair(macId: macId)
    }

    public static var pairedMacs: [PairedMac] { BridgeRuntime.shared.pairedMacs }
}

// MARK: - Runtime

/// Shared mutable state behind the facade. Guarded by one lock; never blocks on I/O.
final class BridgeRuntime: @unchecked Sendable {
    static let shared = BridgeRuntime()

    /// A finished capture, before batching/encoding (the session batches console lines, B5).
    enum Record: Sendable {
        case console(Wire.ConsoleRecord)
        case api(Wire.APILog)
        /// B8: `PerformanceSampler`, every 2 s while a Mac is live.
        case perf(Wire.PerfMetrics)
        /// B8: once per activation; the Outbox fills `droppedRecords` from the ring.
        case device(Wire.DeviceInfo)
    }

    /// Where finished records go. `start()` installs the `Outbox`; tests may install their own.
    /// `nil` (ring could not be opened, or a facade test) → records are dropped.
    typealias Sink = @Sendable (Record) -> Void

    private let lock = NSLock()
    private var _state: TTDebugBridge.State = .idle
    private var _config = TTDebugBridge.Config()
    private var _started = false
    private var _sink: Sink?
    private var _port: UInt16?
    private var _peers: [TTDebugBridge.Peer] = []
    private var continuations: [UUID: AsyncStream<TTDebugBridge.State>.Continuation] = [:]
    private var listener: DebugListener?
    private var connectionHandler: ((DebugConnection) -> Void)?
    private var core: SessionCore?
    /// Ring + sender, made on the first `start()` and kept for the app run (one session).
    private var outbox: Outbox?
    /// Heartbeats of the current core (B6).
    private var emitter: HeartbeatEmitter?
    #if DEBUG
    /// CPU / RAM / FPS of the current core (B8), running while a Mac is live. DEBUG-only.
    private var sampler: PerformanceSampler?
    #else
    private var sampler: AnyObject?
    #endif
    /// Foreground / background. Made on main by `start()`, dropped by `stop()`.
    private var lifecycle: LifecycleObserver?
    private var _appState: Wire.AppState = .active
    /// In the background: sessions said `bye{suspended}`, listener closed.
    private var _suspended = false
    /// nil = no lifecycle handling (facade tests).
    private let lifecycleEnvironment: LifecycleEnvironment?
    /// Simulator only (B7): where the Mac learns the port. nil on a device / in facade tests.
    /// Used on the session queue.
    let rendezvous: SimulatorRendezvous?
    /// `false` keeps unit tests of the facade off the network.
    private let opensListener: Bool
    /// Where `current.ring` / `prev.ring` live (tests use a temporary folder).
    let ringDirectory: URL
    let store: PairingStore
    /// One per app run; the Mac resumes against it (PROTOCOL.md §7.2).
    let sessionId = UUID()
    /// LAN + relay (B9). nil in facade tests.
    let remote: RemotePaths?
    /// Serialises start / stop / background / foreground so concurrent calls cannot interleave
    /// (EC-15). Recursive: `resetForTesting` may run inside a test's `start`. Never held while
    /// waiting on the session queue or main.
    private let controlLock = NSRecursiveLock()
    /// Shown when a Mac pairs over USB / Simulator (AC-26). Tests set it to nil.
    var toastPresenter: ((TTDebugBridge.PairedMac) -> Void)? = { PairToast.show(macName: $0.macName) }

    init(opensListener: Bool = true, store: PairingStore = .shared,
         ringDirectory: URL = RingStore.defaultDirectory,
         lifecycle: LifecycleEnvironment? = .system,
         rendezvousEnvironment: [String: String]? = BridgeRuntime.simulatorEnvironment,
         advertisesLAN: Bool = true) {
        self.opensListener = opensListener
        remote = opensListener ? RemotePaths(advertises: advertisesLAN, deviceId: { [store] in store.deviceId }) : nil
        self.lifecycleEnvironment = opensListener ? lifecycle : nil
        self.store = store
        self.ringDirectory = ringDirectory
        if opensListener, let env = rendezvousEnvironment {
            rendezvous = SimulatorRendezvous.fromEnvironment(env, deviceId: { [store] in store.deviceId })
        } else {
            rendezvous = nil
        }
    }

    /// The process environment in the Simulator, nil on a device.
    static var simulatorEnvironment: [String: String]? {
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.environment
        #else
        return nil
        #endif
    }

    /// A listener on the configured range. With a rendezvous file the port does not have to be
    /// in the range, so a full range falls back to a system-picked port.
    private func makeListener(_ config: TTDebugBridge.Config) -> DebugListener {
        DebugListener(ports: config.portRange, anyPortWhenFull: rendezvous != nil)
    }

    /// Removes the rendezvous file once the listener is gone (session queue, after any event
    /// already being handled).
    private func withdrawRendezvous() {
        guard let rendezvous else { return }
        DebugTransport.sessionQueue.async { rendezvous.withdraw() }
    }

    var state: TTDebugBridge.State { lock.locked { _state } }
    var config: TTDebugBridge.Config { lock.locked { _config } }
    var isStarted: Bool { lock.locked { _started } }

    func start(_ config: TTDebugBridge.Config) {
        controlLock.lock()
        defer { controlLock.unlock() }
        if lock.locked({ _started && _config == config }) { return } // EC-15: same config = no-op
        if opensListener { LegacyCleanup.run() }
        let made = opensListener ? makeListener(config) : nil
        let newCore = opensListener ? makeCore(config) : nil
        let box = opensListener ? makeOutbox(config) : nil
        if let newCore { box?.attach(newCore) }
        let (old, oldCore): (DebugListener?, SessionCore?) = lock.locked {
            _config = config
            _started = true
            _suspended = false
            _port = nil
            _peers = []
            // A ring that failed to open must not leave the old (closed) outbox as the sink.
            if opensListener { _sink = box.map { b in { b.submit($0) } } }
            defer { listener = made; core = newCore }
            return (listener, core)
        }
        if let oldCore { oldCore.queue.async { oldCore.closeAll(reason: .stopped) } }
        old?.cancel()
        refreshRemote()
        guard let made else { return }
        wire(made)
        installLifecycle()
    }

    /// Events + connections of a new listener, then opens it.
    private func wire(_ made: DebugListener) {
        made.onEvent = { [weak self, weak made] event in
            guard let self, let made else { return }
            // Checked under the same lock as the write, so a late event cannot undo stop().
            var current = false
            self.updateState { () -> TTDebugBridge.State? in
                guard self.listener === made, self._started else { return nil }
                current = true
                switch event {
                case .ready(let port):
                    self._port = port
                    return self.derivedState
                case .failed(let failure):
                    self._port = nil
                    return .failed(failure)
                }
            }
            // On the session queue: a `stop()` racing this queues its withdraw after it.
            guard current, let rendezvous = self.rendezvous else { return }
            switch event {
            case .ready(let port): rendezvous.publish(port: port)
            case .failed: rendezvous.withdraw()
            }
        }
        made.onConnection = { [weak self] connection in
            guard let handler = self?.lock.locked({ self?.connectionHandler }) else {
                connection.cancel() // nobody to talk to: the Mac is turned away
                return
            }
            handler(connection)
        }
        made.start()
    }

    /// The app run's ring + sender. Made once: a second `start()` keeps the same session and
    /// ring (a new `ringBufferBytes` applies on the next launch). Nil when the ring cannot be
    /// opened — the bridge still pairs and talks, records are dropped.
    private func makeOutbox(_ config: TTDebugBridge.Config) -> Outbox? {
        if let existing = lock.locked({ outbox }) { return existing }
        do {
            let ring = try RingStore(directory: ringDirectory, capacity: config.ringBufferBytes, sessionId: sessionId)
            let made = Outbox(ring: ring)
            lock.locked { outbox = made }
            return made
        } catch {
            Logger(subsystem: "vn.ttbase.debugbridge", category: "runtime")
                .warning("ring buffer not opened, records are dropped: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// The session behind one `start()`. Its callbacks come on the session queue.
    private func makeCore(_ config: TTDebugBridge.Config) -> SessionCore {
        let core = SessionCore(store: store, sessionId: sessionId,
                               identity: .current(deviceName: config.deviceName))
        #if targetEnvironment(simulator)
        let link: WireLink = .simulator
        #else
        let link: WireLink = .usb // loopback on a device = usbmuxd tunnel from the Mac
        #endif
        let appState = lock.locked { _appState }
        let beats = HeartbeatEmitter(core: core, appState: appState)
        #if DEBUG
        let perf = PerformanceSampler(identity: core.identity)
        perf.onSample = { [weak self] in self?.submit(.perf($0)) }
        perf.onDeviceInfo = { [weak self] in self?.submit(.device($0)) }
        perf.setAppState(appState)
        // B8: Mac → device `command` (control) and `screenshotRequest` (media).
        IncomingRouter.install(on: core, commands: CommandHandler(core: core),
                               screenshots: ScreenshotService(core: core))
        #else
        let perf: AnyObject? = nil
        IncomingRouter.install(on: core, commands: CommandHandler(core: core))
        #endif
        core.onPeersChanged = { [weak self, weak core] peers in
            beats.setActive(!peers.isEmpty)
            #if DEBUG
            perf.setActive(!peers.isEmpty)
            #endif
            guard let self else { return }
            self.updateState { () -> TTDebugBridge.State? in
                guard self.core === core, self._started else { return nil }
                self._peers = peers
                return self.derivedState
            }
        }
        core.onPaired = { [weak self] mac in self?.toastPresenter?(mac) }
        lock.locked {
            emitter = beats
            sampler = perf
            connectionHandler = { [weak core] connection in
                guard let core else { return connection.cancel() }
                core.accept(connection, link: link)
            }
        }
        #if !targetEnvironment(simulator)
        if config.deviceName == nil {
            // UIDevice is main-thread only; the model name is used until this lands.
            DispatchQueue.main.async { [weak core] in
                let name = UIDevice.current.name
                core?.queue.async { core?.identity.deviceName = name }
            }
        }
        #endif
        return core
    }

    func stop() {
        controlLock.lock()
        defer { controlLock.unlock() }
        let (old, oldCore, box, observer): (DebugListener?, SessionCore?, Outbox?, LifecycleObserver?) = lock.locked {
            _started = false
            _suspended = false
            _port = nil
            _peers = []
            connectionHandler = nil
            defer { listener = nil; core = nil; emitter = nil; sampler = nil; lifecycle = nil }
            return (listener, core, outbox, lifecycle)
        }
        release(observer)
        withdrawRendezvous()
        // The pending console batch goes to the ring before the Macs hear `bye`.
        if let box { box.queue.async { box.flush() } }
        // §7.5: every Mac hears `bye{stopped}` so it does not retry.
        if let oldCore { oldCore.queue.async { oldCore.closeAll(reason: .stopped) } }
        refreshRemote() // after the byes on the session queue: relay sockets close last
        old?.cancel()
        setState(.idle)
    }

    /// `stop()` + `start(lastConfig)` under one control lock (E1).
    func restart() {
        controlLock.lock()
        defer { controlLock.unlock() }
        let last = config
        stop()
        start(last)
    }

    // MARK: Remote paths (B9)

    /// Makes LAN + relay match the current state, store and config. The snapshot is read on
    /// the session queue, so calls land in order behind any `closeAll` queued before them.
    func refreshRemote() {
        guard let remote else { return }
        remote.queue.async { [weak self, store] in
            guard let self else { return }
            let (active, config, core): (Bool, TTDebugBridge.Config, SessionCore?) = self.lock.locked {
                (self._started && !self._suspended, self._config, self.core)
            }
            let plan = RemotePaths.plan(active: active && core != nil, config: config, entries: store.entries)
            remote.apply(plan, core: active ? core : nil)
        }
    }

    /// Port the listener is bound to, if any (tests, rendezvous file).
    var listeningPort: UInt16? { lock.locked { _port } }

    /// Live peers, first one shown in `State.live` (tests).
    var peers: [TTDebugBridge.Peer] { lock.locked { _peers } }

    /// Lock held.
    private var derivedState: TTDebugBridge.State {
        if _suspended { return .suspended }
        if let first = _peers.first { return .live(first) }
        if let port = _port { return .listening(port: port) }
        return _started ? _state : .idle
    }

    /// Where accepted connections go (`start()` installs the session; tests may replace it).
    /// Called on the session queue.
    func install(connectionHandler: ((DebugConnection) -> Void)?) {
        lock.locked { self.connectionHandler = connectionHandler }
    }

    func setState(_ new: TTDebugBridge.State, when condition: () -> Bool = { true }) {
        updateState { condition() ? new : nil }
    }

    /// `compute` runs under the lock; `nil` = no change. Yields under the same lock so two
    /// racing updates reach every subscriber in the order `_state` took them
    /// (`yield` never blocks and never calls `onTermination`).
    private func updateState(_ compute: () -> TTDebugBridge.State?) {
        lock.locked {
            guard let new = compute(), _state != new else { return }
            _state = new
            for c in continuations.values { c.yield(new) }
        }
    }

    func makeStateStream() -> AsyncStream<TTDebugBridge.State> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            lock.locked {
                continuations[id] = continuation
                continuation.yield(_state)
            }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.locked { _ = self.continuations.removeValue(forKey: id) }
            }
        }
    }

    // MARK: Lifecycle (B6)

    /// Watches foreground / background once per `start()` run. The first state is read on main.
    private func installLifecycle() {
        guard let env = lifecycleEnvironment else { return }
        let make = { [weak self] in
            guard let self, self.lock.locked({ self._started && self.lifecycle == nil }) else { return }
            let observer = LifecycleObserver(center: env.center, tasks: env.tasks, initialState: env.initialState())
            observer.onAppState = { [weak self] in self?.appStateChanged($0) }
            observer.onSuspend = { [weak self] done in
                guard let self else { return done() }
                self.suspendForBackground(done: done)
            }
            observer.onResume = { [weak self] in self?.resumeFromBackground() }
            observer.hasLivePeer = { [weak self] in !(self?.peers.isEmpty ?? true) }
            observer.onTerminate = { [weak self] in
                // The process ends right after this returns: remove the file now.
                guard let rendezvous = self?.rendezvous else { return }
                DebugTransport.sessionQueue.sync { rendezvous.withdraw() }
            }
            let stale: Bool = self.lock.locked {
                guard self._started, self.lifecycle == nil else { return true }
                self.lifecycle = observer
                return false
            }
            if stale { return }
            self.appStateChanged(observer.state)
        }
        if Thread.isMainThread { make() } else { DispatchQueue.main.async(execute: make) }
    }

    /// The observer is main-only: it is let go there.
    private func release(_ observer: LifecycleObserver?) {
        guard let observer else { return }
        DispatchQueue.main.async { withExtendedLifetime(observer) {} }
    }

    func appStateChanged(_ state: Wire.AppState) {
        let (beats, perf) = lock.locked {
            _appState = state
            return (emitter, sampler)
        }
        #if DEBUG
        perf?.setAppState(state)
        #else
        _ = perf
        #endif
        guard let beats else { return }
        beats.queue.async { beats.setAppState(state) }
    }

    /// Background time is over (or no Mac was live): every Mac hears `bye{suspended}`, the
    /// listener closes. `done` runs once the byes had a moment to go out.
    func suspendForBackground(done: @escaping () -> Void) {
        controlLock.lock()
        defer { controlLock.unlock() }
        let taken: (DebugListener?, SessionCore?, Outbox?)? = lock.locked {
            guard _started, !_suspended else { return nil }
            _suspended = true
            _port = nil
            defer { listener = nil }
            return (listener, core, outbox)
        }
        guard case let (old, oldCore, box)? = taken else { return done() }
        if let box { box.queue.async { box.flush() } }
        old?.cancel()
        withdrawRendezvous()
        updateState { derivedState }
        guard let oldCore else {
            refreshRemote()
            return done()
        }
        oldCore.queue.async {
            oldCore.closeAll(reason: .suspended)
            oldCore.queue.asyncAfter(deadline: .now() + Self.byeGrace, execute: done)
        }
        refreshRemote() // queued after `closeAll`: LAN closes, relay sockets close after the byes
    }

    /// Time for `bye{suspended}` to leave before the background task ends.
    static let byeGrace: TimeInterval = 0.3

    /// Back in the foreground after a suspend: the listener opens again (maybe on another
    /// port of the range); the Mac reconnects and resumes from the ring.
    func resumeFromBackground() {
        controlLock.lock()
        defer { controlLock.unlock() }
        let config: TTDebugBridge.Config? = lock.locked {
            guard _started, _suspended else { return nil }
            _suspended = false
            return _config
        }
        guard let config else { return }
        let made = makeListener(config)
        lock.locked { listener = made }
        wire(made) // `.ready` → `.listening(port)`
        refreshRemote()
    }

    // MARK: Records

    func install(sink: Sink?) { lock.locked { _sink = sink } }

    /// Hands a finished record to the session. No-op when stopped or not wired yet.
    func submit(_ record: Record) {
        let sink: Sink? = lock.locked { _started ? _sink : nil }
        sink?(record)
    }

    /// True when a record would actually go somewhere — lets capture skip encoding.
    var acceptsRecords: Bool { lock.locked { _started && _sink != nil } }

    // MARK: Pairing (Keychain, `PairingStore`)

    func pair(fromQR code: String, now: Date = Date()) throws -> TTDebugBridge.PairedMac {
        let uri: PairingURI
        do {
            uri = try PairingURI.parse(code.trimmingCharacters(in: .whitespacesAndNewlines), now: now)
        } catch PairingURI.ParseError.expired {
            throw TTDebugBridge.PairError.expired
        } catch PairingURI.ParseError.unsupportedVersion {
            throw TTDebugBridge.PairError.unsupportedVersion
        } catch {
            throw TTDebugBridge.PairError.invalidCode
        }
        // Keychain locked (EC-14) → kept in RAM and written on a later call.
        // `viaQR` opens LAN for this Mac (AC-7); the QR's relay URL is kept for `RelayLink`.
        let mac = store.save(secret: uri.secret, macId: uri.macId, macName: uri.macName, now: now,
                             viaQR: true, relay: uri.relay).pairedMac
        refreshRemote()
        return mac
    }

    /// Forgets the secret. A session already live with that Mac keeps running until it ends.
    func unpair(macId: UUID) {
        store.remove(macId: macId)
        refreshRemote() // no QR Mac left → LAN closes; its relay link stops dialling
    }

    var pairedMacs: [TTDebugBridge.PairedMac] { store.entries.map(\.pairedMac) }

    /// Tests only.
    func resetForTesting() {
        controlLock.lock()
        defer { controlLock.unlock() }
        let (old, oldCore, box, observer): (DebugListener?, SessionCore?, Outbox?, LifecycleObserver?) = lock.locked {
            defer { listener = nil; core = nil; outbox = nil; emitter = nil; sampler = nil; lifecycle = nil }
            return (listener, core, outbox, lifecycle)
        }
        release(observer)
        withdrawRendezvous()
        if let oldCore { oldCore.queue.async { oldCore.closeAll(reason: .stopped) } }
        if let box { box.queue.async { box.flush(); box.ring.close() } }
        old?.cancel()
        store.removeAllForTesting()
        let targets: [AsyncStream<TTDebugBridge.State>.Continuation] = lock.locked {
            _state = .idle
            _config = TTDebugBridge.Config()
            _started = false
            _suspended = false
            _appState = .active
            _sink = nil
            connectionHandler = nil
            _port = nil
            _peers = []
            defer { continuations = [:] }
            return Array(continuations.values)
        }
        for c in targets { c.finish() }
        refreshRemote()
    }
}

// MARK: - Lock helper

extension NSLock {
    /// `NSLocking.withLock` needs iOS 16; this is the iOS 15 equivalent.
    @inline(__always)
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
#endif
