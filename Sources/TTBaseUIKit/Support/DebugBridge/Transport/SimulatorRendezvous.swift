//
//  SimulatorRendezvous.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  How the Mac finds an app running in the Simulator (PROTOCOL.md §2.2, 2-TECH_DESIGN §2.3,
//  AC-5, AC-6, EC-10). A Simulator app is a Mac process: `SIMULATOR_HOST_HOME` is the Mac
//  user's home and the loopback is shared. So once the listener is ready the app writes
//
//      $SIMULATOR_HOST_HOME/Library/Application Support/TTBDebugPlus/Rendezvous/<simUDID>-<pid>.json
//
//  and TTBDebugPlus, watching that folder, connects straight to `127.0.0.1:<port>`.
//  - One file per app process → 3 Simulators (or 2 apps in one) are 3 rows on the Mac (AC-6).
//  - Written atomically after `.ready`; rewritten when the port changes; removed on `stop()`,
//    on suspend (listener closed) and when the app terminates normally.
//  - A killed app leaves its file behind; the Mac drops files whose pid is gone (A0.1). The
//    app also drops dead files of its own Simulator when it publishes.
//  - No `SIMULATOR_HOST_HOME`, or the folder cannot be written → nothing published; the Mac
//    falls back to scanning the port range (EC-10).
//
//  Not thread-safe: the runtime calls it on the session queue.
//

#if canImport(UIKit) && !os(watchOS)
import Foundation
import os

final class SimulatorRendezvous {
    let directory: URL
    let simUDID: String
    let simName: String
    let pid: Int32
    let bundleId: String
    /// Read lazily: `PairingStore.deviceId` may touch the Keychain.
    private let deviceId: () -> UUID
    private let isAlive: (Int32) -> Bool
    private(set) var publishedPort: UInt16?
    private let log = Logger(subsystem: "vn.ttbase.debugbridge", category: "rendezvous")

    var fileURL: URL {
        directory.appendingPathComponent(Wire.Rendezvous.fileName(simUDID: simUDID, pid: pid))
    }

    init(directory: URL, simUDID: String, simName: String, pid: Int32, bundleId: String,
         deviceId: @escaping () -> UUID,
         isAlive: @escaping (Int32) -> Bool = SimulatorRendezvous.processIsAlive) {
        self.directory = directory
        self.simUDID = simUDID
        self.simName = simName
        self.pid = pid
        self.bundleId = bundleId
        self.deviceId = deviceId
        self.isAlive = isAlive
    }

    /// nil outside the Simulator (no `SIMULATOR_HOST_HOME` / `SIMULATOR_UDID`).
    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment,
                                pid: Int32 = ProcessInfo.processInfo.processIdentifier,
                                bundleId: String = Bundle.main.bundleIdentifier ?? "",
                                deviceId: @escaping () -> UUID) -> SimulatorRendezvous? {
        guard let home = env["SIMULATOR_HOST_HOME"], !home.isEmpty,
              let udid = env["SIMULATOR_UDID"], !udid.isEmpty else { return nil }
        let dir = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(Wire.Rendezvous.folder, isDirectory: true)
        return SimulatorRendezvous(directory: dir, simUDID: udid,
                                   simName: env["SIMULATOR_DEVICE_NAME"] ?? udid,
                                   pid: pid, bundleId: bundleId, deviceId: deviceId)
    }

    /// `kill(pid, 0)`: a Simulator app can see other Mac processes of the same user.
    static func processIsAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// Writes (or rewrites) the file for `port`. False when it could not be written (EC-10).
    @discardableResult
    func publish(port: UInt16, now: Date = Date()) -> Bool {
        let body = Wire.Rendezvous(bundleId: bundleId, deviceId: deviceId(), pid: pid, port: port,
                                   protoVer: Wire.protoVer, simName: simName, simUDID: simUDID,
                                   ts: Wire.nowMs(now))
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Wire.encode(body).write(to: fileURL, options: .atomic)
        } catch {
            log.warning("rendezvous not written, the Mac falls back to a port scan: \(String(describing: error), privacy: .public)")
            publishedPort = nil
            return false
        }
        if publishedPort == nil { removeDeadSiblings() }
        publishedPort = port
        return true
    }

    /// Removes the file (listener closed). Safe to call when nothing was published.
    func withdraw() {
        publishedPort = nil
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Files of this Simulator left by app runs that were killed (`simctl terminate`, Xcode stop).
    private func removeDeadSiblings() {
        let prefix = "\(simUDID)-"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".json") {
            let pidText = name.dropFirst(prefix.count).dropLast(".json".count)
            guard let other = Int32(pidText), other != pid, !isAlive(other) else { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
#endif
