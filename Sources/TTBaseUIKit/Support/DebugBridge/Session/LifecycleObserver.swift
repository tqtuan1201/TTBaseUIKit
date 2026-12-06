//
//  LifecycleObserver.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  App foreground / background for the bridge (2-TECH_DESIGN.md §2.1, AC-13, EC-7):
//  - every change → `onAppState` (`appState` message + heartbeats);
//  - `didEnterBackground` with a Mac live → `beginBackgroundTask`; while it runs the
//    session stays up and heartbeats say `background`. When it expires (or right away if
//    no Mac is live / no task was granted) → `onSuspend`: the runtime says
//    `bye{suspended}` and closes the listener, so the Mac shows "App in background"
//    instead of "Reconnecting";
//  - `willEnterForeground` → ends the task if it still runs; after a suspend → `onResume`
//    (listener opens again, the Mac reconnects and resumes from the ring).
//
//  Notifications come on main; callbacks are called on main.
//

#if canImport(UIKit) && !os(watchOS)
import Foundation
import UIKit

/// `UIApplication` background tasks, injectable for tests.
protocol BackgroundTaskRunner: AnyObject {
    /// nil when the system grants no time.
    func begin(name: String, expiration: @escaping () -> Void) -> Int?
    func end(_ id: Int)
}

final class SystemBackgroundTasks: BackgroundTaskRunner {
    func begin(name: String, expiration: @escaping () -> Void) -> Int? {
        let id = UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expiration)
        return id == .invalid ? nil : id.rawValue
    }

    func end(_ id: Int) {
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: id))
    }
}

/// What `LifecycleObserver` listens to; tests swap in a private center and fake tasks.
struct LifecycleEnvironment {
    var center: NotificationCenter
    var tasks: BackgroundTaskRunner
    /// Read on main when the observer is made.
    var initialState: () -> Wire.AppState

    static var system: LifecycleEnvironment {
        LifecycleEnvironment(center: .default, tasks: SystemBackgroundTasks(),
                             initialState: LifecycleObserver.currentState)
    }
}

final class LifecycleObserver {
    static let taskName = "TTDebugBridge"

    /// App state changed.
    var onAppState: ((Wire.AppState) -> Void)?
    /// Close the sessions and the listener; call `done` once `bye` is queued.
    var onSuspend: ((_ done: @escaping () -> Void) -> Void)?
    /// Open the listener again.
    var onResume: (() -> Void)?
    /// The app is about to terminate normally (clean up files the Mac reads).
    var onTerminate: (() -> Void)?
    /// Whether a Mac is live right now (decides if a background task is worth asking for).
    var hasLivePeer: () -> Bool = { false }

    private let center: NotificationCenter
    private let tasks: BackgroundTaskRunner
    private var tokens: [NSObjectProtocol] = []
    private var task: Int?
    private(set) var state: Wire.AppState
    private(set) var isSuspended = false

    init(center: NotificationCenter = .default,
         tasks: BackgroundTaskRunner = SystemBackgroundTasks(),
         initialState: Wire.AppState) {
        self.center = center
        self.tasks = tasks
        self.state = initialState
        let names: [(Notification.Name, (LifecycleObserver) -> Void)] = [
            (UIApplication.didBecomeActiveNotification, { $0.became(.active) }),
            (UIApplication.willResignActiveNotification, { $0.became(.inactive) }),
            (UIApplication.didEnterBackgroundNotification, { $0.enteredBackground() }),
            (UIApplication.willEnterForegroundNotification, { $0.willEnterForeground() }),
            (UIApplication.willTerminateNotification, { $0.onTerminate?() }),
        ]
        tokens = names.map { name, handle in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                if Thread.isMainThread { handle(self) } else { DispatchQueue.main.async { handle(self) } }
            }
        }
    }

    deinit {
        tokens.forEach(center.removeObserver)
        if let task { tasks.end(task) }
    }

    /// The app's state now. Main thread only (`UIApplication`).
    static func currentState() -> Wire.AppState {
        switch UIApplication.shared.applicationState {
        case .active: return .active
        case .inactive: return .inactive
        case .background: return .background
        @unknown default: return .active
        }
    }

    // MARK: Events (main)

    private func became(_ new: Wire.AppState) {
        // `willResignActive` alone (Control Center, a call) is `inactive`; only a real
        // `didEnterBackground` counts as background.
        guard new != state else { return }
        state = new
        onAppState?(new)
    }

    private func enteredBackground() {
        became(.background)
        guard !isSuspended, task == nil else { return }
        if hasLivePeer(), let id = tasks.begin(name: Self.taskName, expiration: { [weak self] in self?.expired() }) {
            task = id
        } else {
            suspend()
        }
    }

    private func willEnterForeground() {
        endTask()
        if isSuspended {
            isSuspended = false
            onResume?()
        }
        became(.inactive) // `didBecomeActive` follows
    }

    private func expired() {
        guard task != nil else { return } // already ended (back in the foreground)
        suspend()
    }

    private func suspend() {
        guard !isSuspended else { return endTask() }
        isSuspended = true
        guard let onSuspend else { return endTask() }
        onSuspend { [weak self] in
            DispatchQueue.main.async { self?.endTask() }
        }
    }

    private func endTask() {
        guard let id = task else { return }
        task = nil
        tasks.end(id)
    }
}
#endif
