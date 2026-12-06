//
//  PerformanceSampler.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  CPU / RAM / FPS / threads for the Mac (2-TECH_DESIGN.md §4.1, PROTOCOL.md §10, AC-25).
//  - Runs only while at least one Mac is live (`setActive` from `onPeersChanged`): no Mac →
//    no timer, no display link, nothing sampled (idle CPU stays at 0, §9).
//  - Every `period` (2 s) on the work queue: CPU = sum of the non-idle threads' `cpu_usage`
//    (100 = one core), threads = `task_threads` count, memory = `phys_footprint` (what
//    Xcode's memory gauge shows), FPS = display-link callbacks over the window (nil for the
//    first sample and in the background).
//  - On every activation one `deviceInfo` goes out too (screen read on main).
//  Samples go to the runtime as ring records (`perfMetrics`, `deviceInfo`), so a Mac that
//  reconnects gets what it missed.
//

// Debug builds only: a Release app carries no sampler / screen-capture code (AC-32).
#if canImport(UIKit) && !os(watchOS) && DEBUG
import Foundation
import QuartzCore
import UIKit

// MARK: - Frame counter

/// Counts display frames while started. Thread-safe.
protocol FrameCounting: AnyObject {
    func start()
    func stop()
    /// Frames since the last call (or since `start`).
    func take() -> Int
}

/// `CADisplayLink` on the main run loop, added only while started.
final class DisplayLinkFrameCounter: FrameCounting, @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    private var wanted = false
    /// Main only. The proxy holds this counter weakly: a link left behind by a counter that
    /// went away invalidates itself on its next tick.
    private var link: CADisplayLink?

    func start() {
        lock.locked { wanted = true; frames = 0 }
        onMain { $0.sync() }
    }

    func stop() {
        lock.locked { wanted = false }
        onMain { $0.sync() }
    }

    func take() -> Int {
        lock.locked {
            defer { frames = 0 }
            return frames
        }
    }

    fileprivate func tick() { lock.locked { frames += 1 } }

    private func onMain(_ body: @escaping (DisplayLinkFrameCounter) -> Void) {
        if Thread.isMainThread { return body(self) }
        DispatchQueue.main.async { [weak self] in if let self { body(self) } }
    }

    /// Main: makes the link match `wanted`.
    private func sync() {
        let want = lock.locked { wanted }
        if want, link == nil {
            let made = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick(_:)))
            made.add(to: .main, forMode: .common)
            link = made
        } else if !want, let made = link {
            made.invalidate()
            link = nil
        }
    }
}

/// `CADisplayLink` retains its target; the proxy keeps the counter weak.
private final class DisplayLinkProxy: NSObject {
    weak var owner: DisplayLinkFrameCounter?

    init(_ owner: DisplayLinkFrameCounter) { self.owner = owner }

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else { return link.invalidate() }
        owner.tick()
    }
}

// MARK: - Process stats

struct ProcessStats: Equatable {
    /// Percent; 100 = one core busy.
    var cpu: Double
    var memMB: Int
    var threads: Int

    /// Mach calls on this task. nil when the kernel refuses (never seen in practice).
    static func current() -> ProcessStats? {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return nil }
        defer {
            for i in 0 ..< Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                          vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        }
        var total = 0.0
        let infoCount = MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size
        for i in 0 ..< Int(count) {
            var info = thread_basic_info_data_t()
            var n = mach_msg_type_number_t(infoCount)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: infoCount) {
                    thread_info(list[i], thread_flavor_t(THREAD_BASIC_INFO), $0, &n)
                }
            }
            guard kr == KERN_SUCCESS, info.flags & TH_FLAGS_IDLE == 0 else { continue }
            total += Double(info.cpu_usage) / Double(TH_USAGE_SCALE) * 100
        }
        return ProcessStats(cpu: (total * 10).rounded() / 10, memMB: footprintMB() ?? 0, threads: Int(count))
    }

    /// `task_vm_info.phys_footprint` in MB.
    static func footprintMB() -> Int? {
        var vm = task_vm_info_data_t()
        let infoCount = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        var n = mach_msg_type_number_t(infoCount)
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: infoCount) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return Int((Double(vm.phys_footprint) / 1_048_576).rounded())
    }
}

// MARK: - Sampler

final class PerformanceSampler: @unchecked Sendable {
    /// AC-25: one sample every 2 s while live.
    static let period: TimeInterval = 2.0

    let queue: DispatchQueue
    let period: TimeInterval
    /// A sample (sampler queue).
    var onSample: ((Wire.PerfMetrics) -> Void)?
    /// Device facts, once per activation (sampler queue). `droppedRecords` is filled by the Outbox.
    var onDeviceInfo: ((Wire.DeviceInfo) -> Void)?

    private let frames: FrameCounting
    private let stats: () -> ProcessStats?
    private let clock: () -> TimeInterval
    /// Main in the app; tests pass a plain queue.
    private let uiQueue: DispatchQueue
    /// Read on `uiQueue`.
    private let screen: () -> Wire.DeviceInfo.Screen
    private let model: String
    private let osVersion: String

    // Sampler queue
    private var timer: DispatchSourceTimer?
    private var windowStart: TimeInterval?
    private var inBackground = false

    init(identity: DeviceIdentity,
         queue: DispatchQueue = DebugTransport.workQueue,
         period: TimeInterval = PerformanceSampler.period,
         frames: FrameCounting = DisplayLinkFrameCounter(),
         stats: @escaping () -> ProcessStats? = ProcessStats.current,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         uiQueue: DispatchQueue = .main,
         screen: @escaping () -> Wire.DeviceInfo.Screen = PerformanceSampler.mainScreen) {
        self.queue = queue
        self.period = period
        self.frames = frames
        self.stats = stats
        self.clock = clock
        self.uiQueue = uiQueue
        self.screen = screen
        self.model = identity.model
        self.osVersion = identity.osVersion
    }

    deinit {
        timer?.cancel()
        frames.stop()
    }

    /// True while sampling. Do not call from the sampler queue.
    var isRunning: Bool { queue.sync { timer != nil } }

    /// Starts / stops sampling. Any thread.
    func setActive(_ active: Bool) {
        queue.async { [weak self] in self?.apply(active) }
    }

    /// No FPS in the background (nothing is drawn). Any thread.
    func setAppState(_ state: Wire.AppState) {
        queue.async { [weak self] in
            guard let self else { return }
            self.inBackground = state == .background
            _ = self.frames.take()
            self.windowStart = self.timer == nil ? nil : self.clock()
        }
    }

    private func apply(_ active: Bool) {
        if active, timer == nil {
            frames.start()
            windowStart = nil
            let t = DispatchSource.makeTimerSource(queue: queue)
            // First sample right away: the Mac's charts start at connect time.
            t.schedule(deadline: .now(), repeating: period, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.sample() }
            timer = t
            t.resume()
            sendDeviceInfo()
        } else if !active, let t = timer {
            t.cancel()
            timer = nil
            windowStart = nil
            frames.stop()
        }
    }

    private func sample() {
        let now = clock()
        let count = frames.take()
        var fps: Int?
        // A window shorter than a quarter period (state just changed) is too short to trust.
        if let start = windowStart, !inBackground, now - start >= period / 4 {
            fps = Int((Double(count) / (now - start)).rounded())
        }
        windowStart = now
        guard let s = stats() else { return }
        onSample?(Wire.PerfMetrics(cpu: s.cpu, fps: fps, memMB: s.memMB, threads: s.threads, ts: Wire.nowMs()))
    }

    private func sendDeviceInfo() {
        uiQueue.async { [weak self] in
            guard let self else { return }
            let screen = self.screen()
            self.queue.async { [weak self] in
                guard let self, self.timer != nil else { return }
                self.onDeviceInfo?(Wire.DeviceInfo(droppedRecords: 0, locale: Locale.current.identifier,
                                                   model: self.model, osVersion: self.osVersion, screen: screen))
            }
        }
    }

    /// Main: the foreground scene's screen, in points.
    static func mainScreen() -> Wire.DeviceInfo.Screen {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let screen = scene?.screen ?? UIScreen.main
        return Wire.DeviceInfo.Screen(h: Int(screen.bounds.height.rounded()), scale: Double(screen.scale),
                                      w: Int(screen.bounds.width.rounded()))
    }
}
#endif
