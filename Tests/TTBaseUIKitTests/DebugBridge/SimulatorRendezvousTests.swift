//
//  SimulatorRendezvousTests.swift
//  TTBaseUIKitTests/DebugBridge — B7: Simulator rendezvous file (PROTOCOL.md §2.2, AC-5, AC-6, EC-10).
//
//  The file goes to a temporary "host home", never to the real
//  ~/Library/Application Support/TTBDebugPlus/Rendezvous the Mac app watches.
//

import CryptoKit
import Foundation
import UIKit
import XCTest
@testable import TTBaseUIKit

final class SimulatorRendezvousTests: XCTestCase {
    private var home: URL!
    private let deviceId = UUID()

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: home)
        super.tearDown()
    }

    private var folder: URL { home.appendingPathComponent(Wire.Rendezvous.folder, isDirectory: true) }

    private func make(udid: String = "SIM-A", pid: Int32 = 4242, alive: Set<Int32> = []) -> SimulatorRendezvous {
        SimulatorRendezvous(directory: folder, simUDID: udid, simName: "iPhone A", pid: pid,
                            bundleId: "vn.example.app", deviceId: { [deviceId] in deviceId },
                            isAlive: { alive.contains($0) })
    }

    private func read(_ url: URL) throws -> Wire.Rendezvous {
        try Wire.decode(Wire.Rendezvous.self, from: Data(contentsOf: url))
    }

    // MARK: Environment

    func testOnlyInsideTheSimulatorEnvironment() throws {
        XCTAssertNil(SimulatorRendezvous.fromEnvironment([:], deviceId: { UUID() }))
        XCTAssertNil(SimulatorRendezvous.fromEnvironment(["SIMULATOR_HOST_HOME": home.path], deviceId: { UUID() }),
                     "no SIMULATOR_UDID")
        let rv = try XCTUnwrap(SimulatorRendezvous.fromEnvironment(
            ["SIMULATOR_HOST_HOME": home.path, "SIMULATOR_UDID": "A1E0", "SIMULATOR_DEVICE_NAME": "iPhone 17 Pro Max"],
            pid: 20648, bundleId: "vn.example.app", deviceId: { UUID() }))
        XCTAssertEqual(rv.fileURL.path,
                       home.path + "/Library/Application Support/TTBDebugPlus/Rendezvous/A1E0-20648.json")
        XCTAssertEqual(rv.simName, "iPhone 17 Pro Max")
    }

    /// The example of PROTOCOL.md §2.2 decodes, and encodes back to the same bytes (sorted keys).
    func testProtocolExampleRoundTrips() throws {
        let text = #"{"bundleId":"vn.example.app","deviceId":"6B1F2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D","pid":20648,"port":47810,"protoVer":1,"simName":"iPhone 17 Pro Max","simUDID":"A1E0","ts":1796196754413}"#
        let value = try Wire.decode(Wire.Rendezvous.self, from: Data(text.utf8))
        XCTAssertEqual(value.port, 47810)
        XCTAssertEqual(value.pid, 20648)
        XCTAssertEqual(String(decoding: try Wire.encode(value), as: UTF8.self), text)
    }

    // MARK: Publish / withdraw

    func testPublishRewriteWithdraw() throws {
        let rv = make()
        XCTAssertTrue(rv.publish(port: 47811, now: Date(timeIntervalSince1970: 1)))
        var file = try read(rv.fileURL)
        XCTAssertEqual(file, Wire.Rendezvous(bundleId: "vn.example.app", deviceId: deviceId, pid: 4242, port: 47811,
                                             protoVer: Wire.protoVer, simName: "iPhone A", simUDID: "SIM-A", ts: 1000))
        XCTAssertEqual(rv.publishedPort, 47811)

        XCTAssertTrue(rv.publish(port: 50001))
        file = try read(rv.fileURL)
        XCTAssertEqual(file.port, 50001, "new port → same file rewritten")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [rv.fileURL.lastPathComponent])

        rv.withdraw()
        XCTAssertFalse(FileManager.default.fileExists(atPath: rv.fileURL.path))
        XCTAssertNil(rv.publishedPort)
        rv.withdraw() // nothing there: no-op
    }

    func testDeadFilesOfThisSimulatorAreRemoved() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dead = folder.appendingPathComponent("SIM-A-111.json")
        let alive = folder.appendingPathComponent("SIM-A-222.json")
        let otherSim = folder.appendingPathComponent("SIM-B-111.json") // another Simulator's Mac-side job
        for url in [dead, alive, otherSim] { try Data("{}".utf8).write(to: url) }

        let rv = make(alive: [222])
        XCTAssertTrue(rv.publish(port: 47810))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dead.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: alive.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherSim.path))
    }

    /// EC-10: the folder cannot be made → nothing published, no crash; the Mac scans ports.
    func testUnwritableFolderReportsFalse() throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        // A plain file where the "Library" folder should be.
        try Data().write(to: home.appendingPathComponent("Library"))
        let rv = make()
        XCTAssertFalse(rv.publish(port: 47810))
        XCTAssertNil(rv.publishedPort)
        rv.withdraw()
    }

    func testKillZeroSeesThisProcess() {
        XCTAssertTrue(SimulatorRendezvous.processIsAlive(ProcessInfo.processInfo.processIdentifier))
    }
}

// MARK: - Runtime (AC-5, AC-6)

final class RendezvousRuntimeTests: XCTestCase {
    private var home: URL!
    private var runtimes: [BridgeRuntime] = []

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        runtimes.forEach { $0.resetForTesting() }
        runtimes = []
        DebugTransport.sessionQueue.sync {}
        try? FileManager.default.removeItem(at: home)
        super.tearDown()
    }

    private func makeRuntime(udid: String, center: NotificationCenter = NotificationCenter(),
                             tasks: FakeBackgroundTasks = FakeBackgroundTasks()) -> BridgeRuntime {
        let runtime = BridgeRuntime(
            opensListener: true, store: PairingStore(backend: MemoryKeychain()),
            ringDirectory: .testRingDirectory(),
            lifecycle: LifecycleEnvironment(center: center, tasks: tasks, initialState: { .active }),
            rendezvousEnvironment: ["SIMULATOR_HOST_HOME": home.path, "SIMULATOR_UDID": udid,
                                    "SIMULATOR_DEVICE_NAME": "iPhone \(udid)"])
        runtime.toastPresenter = nil
        runtimes.append(runtime)
        return runtime
    }

    /// The file on "the Mac" for this runtime, once it says `port`.
    private func waitFile(_ runtime: BridgeRuntime, port: UInt16?) -> Wire.Rendezvous? {
        guard let url = runtime.rendezvous?.fileURL else { return nil }
        let deadline = Date().addingTimeInterval(5)
        repeat {
            DebugTransport.sessionQueue.sync {}
            let file = (try? Data(contentsOf: url)).flatMap { try? Wire.decode(Wire.Rendezvous.self, from: $0) }
            if let file, port == nil || file.port == port { return file }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        } while deadline.timeIntervalSinceNow > 0
        return nil
    }

    private func fileGone(_ runtime: BridgeRuntime) -> Bool {
        guard let url = runtime.rendezvous?.fileURL else { return false }
        let deadline = Date().addingTimeInterval(5)
        repeat {
            DebugTransport.sessionQueue.sync {}
            if !FileManager.default.fileExists(atPath: url.path) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        } while deadline.timeIntervalSinceNow > 0
        return false
    }

    private func waitPort(_ runtime: BridgeRuntime) -> UInt16? {
        let deadline = Date().addingTimeInterval(5)
        while runtime.listeningPort == nil, deadline.timeIntervalSinceNow > 0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return runtime.listeningPort
    }

    /// A paired Mac reading the port from the file; returns its `helloAck`.
    private func connect(_ runtime: BridgeRuntime, port: UInt16) throws -> (FakeMac, Wire.HelloAck) {
        let secret = SessionCrypto.makePairingSecret()
        let macId = UUID()
        runtime.store.save(secret: secret, macId: macId, macName: "Mac")
        let k0 = SymmetricKey(data: secret)
        let mac = FakeMac(port: port, queue: DebugTransport.sessionQueue, macId: macId, macName: "Mac").ignoresPerf()
        XCTAssertTrue(mac.waitReady())
        try mac.hello(key: k0)
        return (mac, try XCTUnwrap(mac.expectHelloAck(k0: k0)))
    }

    /// AC-5: the Mac finds the app through the file; the file follows suspend / resume / stop.
    func testFileFollowsTheListener() throws {
        let center = NotificationCenter()
        let runtime = makeRuntime(udid: "SIM-A", center: center)
        let base = UInt16.random(in: 52000 ... 60000)
        runtime.start(TTDebugBridge.Config(portRange: base ... base + 7))
        let port = try XCTUnwrap(waitPort(runtime))
        let file = try XCTUnwrap(waitFile(runtime, port: port))
        XCTAssertEqual(file.simUDID, "SIM-A")
        XCTAssertEqual(file.simName, "iPhone SIM-A")
        XCTAssertEqual(file.pid, ProcessInfo.processInfo.processIdentifier)
        XCTAssertEqual(file.deviceId, runtime.store.deviceId)
        XCTAssertEqual(file.protoVer, Wire.protoVer)

        let (mac, ack) = try connect(runtime, port: file.port)
        XCTAssertEqual(ack.deviceId, file.deviceId, "the Mac can merge the file row with the session")
        mac.close()
        let gone = Date().addingTimeInterval(5) // the runtime sees the Mac leave
        while case .live = runtime.state, gone.timeIntervalSinceNow > 0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }

        // Background with no Mac → suspended, listener closed → the file goes.
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(runtime.state, .suspended)
        XCTAssertTrue(fileGone(runtime))

        // Foreground → listener again → file again, with the new port.
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        let port2 = try XCTUnwrap(waitPort(runtime))
        XCTAssertNotNil(waitFile(runtime, port: port2))

        runtime.stop()
        XCTAssertTrue(fileGone(runtime))
    }

    func testTerminateRemovesFile() throws {
        let center = NotificationCenter()
        let runtime = makeRuntime(udid: "SIM-T", center: center)
        let base = UInt16.random(in: 52000 ... 60000)
        runtime.start(TTDebugBridge.Config(portRange: base ... base + 7))
        XCTAssertNotNil(waitFile(runtime, port: try XCTUnwrap(waitPort(runtime))))
        // The observer is installed on main by start(); let it land.
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        center.post(name: UIApplication.willTerminateNotification, object: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(runtime.rendezvous?.fileURL).path),
                       "removed before willTerminate returns")
    }

    /// AC-6: three Simulators on one Mac share the loopback. Two take the range, the third
    /// (range full) gets a system port — it is still found through its file. Three files,
    /// three ports, three sessions.
    func testThreeSimulatorsThreeRows() throws {
        let base = UInt16.random(in: 52000 ... 60000)
        let config = TTDebugBridge.Config(portRange: base ... base + 1)
        var found: [Wire.Rendezvous] = []
        for udid in ["SIM-1", "SIM-2", "SIM-3"] {
            let runtime = makeRuntime(udid: udid)
            runtime.start(config)
            let port = try XCTUnwrap(waitPort(runtime), udid)
            found.append(try XCTUnwrap(waitFile(runtime, port: port), udid))
        }
        XCTAssertEqual(Set(found.map(\.port)).count, 3, "no port clash")
        XCTAssertTrue(config.portRange.contains(found[0].port))
        XCTAssertTrue(config.portRange.contains(found[1].port))
        XCTAssertFalse(config.portRange.contains(found[2].port), "range full → system port")
        let files = try FileManager.default.contentsOfDirectory(
            atPath: home.appendingPathComponent(Wire.Rendezvous.folder).path)
        XCTAssertEqual(Set(files), ["SIM-1", "SIM-2", "SIM-3"].map { "\($0)-\(ProcessInfo.processInfo.processIdentifier).json" }.reduce(into: Set<String>()) { $0.insert($1) })

        var sessions: Set<UUID> = []
        for (runtime, file) in zip(runtimes, found) {
            let (mac, ack) = try connect(runtime, port: file.port)
            XCTAssertEqual(ack.sessionId, runtime.sessionId, "each port leads to its own app")
            sessions.insert(ack.sessionId)
            mac.close()
        }
        XCTAssertEqual(sessions.count, 3)
    }

    /// Without a rendezvous (a device, EC-10) a full range is still an error: the Mac could
    /// not find a system-picked port.
    func testFullRangeWithoutRendezvousStillFails() throws {
        let base = UInt16.random(in: 52000 ... 60000)
        let holder = DebugListener(ports: base ... base, queue: DispatchQueue(label: "holder"))
        let ready = expectation(description: "holder ready")
        holder.onEvent = { if case .ready = $0 { ready.fulfill() } }
        holder.start()
        wait(for: [ready], timeout: 5)
        defer { holder.cancel() }

        let other = DebugListener(ports: base ... base, queue: DispatchQueue(label: "other"))
        let failed = expectation(description: "no free port")
        other.onEvent = { if case .failed(.noFreePort) = $0 { failed.fulfill() } }
        other.start()
        wait(for: [failed], timeout: 5)
        other.cancel()
    }
}
