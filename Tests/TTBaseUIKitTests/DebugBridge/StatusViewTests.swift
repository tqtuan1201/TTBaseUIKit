//
//  StatusViewTests.swift
//  TTBaseUIKitTests/DebugBridge — E1: what DebugBridgeStatusView shows (AC-30, AC-27)
//

#if canImport(UIKit) && canImport(SwiftUI) && !os(watchOS)
import Foundation
import XCTest
@testable import TTBaseUIKit

final class StatusViewTests: XCTestCase {
    private typealias Model = DebugBridgeStatusModel

    func testEachStateHasChipIconTextAndAction() {
        let idle = Model(state: .idle)
        XCTAssertEqual(idle.chip, "Off")
        XCTAssertEqual(idle.action, .start)
        XCTAssertFalse(idle.canStop)

        let listening = Model(state: .listening(port: 47810))
        XCTAssertEqual(listening.chip, "Waiting for Mac")
        XCTAssertEqual(listening.tone, .waiting)
        XCTAssertEqual(listening.rows, [.init(label: "Port", value: "47810", style: .mono)])
        XCTAssertNil(listening.action)
        XCTAssertTrue(listening.canStop)

        let failed = Model(state: .failed(.noFreePort(47810 ... 47825)))
        XCTAssertEqual(failed.chip, "No free port")
        XCTAssertEqual(failed.action, .retry)
        XCTAssertTrue(failed.footer?.contains("47810–47825") == true)
        XCTAssertNotNil(failed.announcement)

        let suspended = Model(state: .suspended)
        XCTAssertEqual(suspended.tone, .paused)
        XCTAssertTrue(suspended.rows.isEmpty)
    }

    func testLiveShowsPathAndMacName() {
        for path in TTDebugBridge.Path.allCases {
            let model = Model(state: .live(.init(macId: UUID(), macName: "Dev-MacBook-Pro", path: path)))
            XCTAssertEqual(model.chip, "Live")
            XCTAssertEqual(model.rows.map(\.label), ["Path", "Mac"])
            XCTAssertEqual(model.rows[0].value, path.displayName)
            XCTAssertEqual(model.rows[0].style, .badge)
            XCTAssertEqual(model.rows[1].value, "Dev-MacBook-Pro")
            XCTAssertEqual(model.announcement, "Live with Dev-MacBook-Pro over \(path.displayName)")
            XCTAssertTrue(model.canStop, "AC-30: a disconnect button while live")
        }
        XCTAssertEqual(TTDebugBridge.Path.lan.displayName, "Wi-Fi")
    }

    func testPairedRowsNewestFirstAndMarkTheLiveMac() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = TTDebugBridge.PairedMac(macId: UUID(), macName: "Build-Mini", pairedAt: now.addingTimeInterval(-3 * 86_400))
        let new = TTDebugBridge.PairedMac(macId: UUID(), macName: "Dev-MacBook-Pro", pairedAt: now.addingTimeInterval(-60))

        let live = TTDebugBridge.State.live(.init(macId: new.macId, macName: new.macName, path: .lan))
        let rows = Model.pairedRows([old, new], state: live, now: now)
        XCTAssertEqual(rows.map(\.name), ["Dev-MacBook-Pro", "Build-Mini"])
        XCTAssertTrue(rows[0].isLive)
        XCTAssertEqual(rows[0].detail, "✓ this Mac")
        XCTAssertFalse(rows[1].isLive)
        XCTAssertNotEqual(rows[1].detail, "✓ this Mac")

        // A USB peer without a pairing id marks nobody.
        let usb = TTDebugBridge.State.live(.init(macId: nil, macName: "X", path: .usb))
        XCTAssertFalse(Model.pairedRows([old, new], state: usb, now: now).contains(where: \.isLive))
    }

    func testPairOutcomeMessages() {
        let mac = TTDebugBridge.PairedMac(macId: UUID(), macName: "Dev-MacBook-Pro", pairedAt: Date())
        let ok = Model.pairOutcome(for: "x") { _ in mac }
        XCTAssertTrue(ok.success)
        XCTAssertTrue(ok.message.contains("Dev-MacBook-Pro"))

        let expired = Model.pairOutcome(for: "x") { _ in throw TTDebugBridge.PairError.expired }
        XCTAssertFalse(expired.success)
        XCTAssertEqual(expired.message, "This code has expired. Open a new one on the Mac.")

        let junk = Model.pairOutcome(for: "hello") { _ in throw NSError(domain: "x", code: 1) }
        XCTAssertEqual(junk.message, "This is not a TTBDebugPlus pairing code.")
    }

    func testRestartLeavesFailedWithTheLastConfig() {
        let runtime = BridgeRuntime(opensListener: false, store: PairingStore(backend: MemoryKeychain()))
        runtime.toastPresenter = nil
        let config = TTDebugBridge.Config(lan: false, portRange: 47_900 ... 47_901)
        runtime.start(config)
        runtime.setState(.failed(.noFreePort(config.portRange)))

        runtime.start(config) // same config: no-op, still failed (EC-15)
        XCTAssertEqual(runtime.state, .failed(.noFreePort(config.portRange)))

        runtime.restart()
        XCTAssertTrue(runtime.isStarted)
        XCTAssertEqual(runtime.config, config)
        XCTAssertNotEqual(runtime.state, .failed(.noFreePort(config.portRange)))
        runtime.stop()
    }

    func testStatusViewReadsStatesNotNotificationCenter() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/TTBaseUIKit/Support/DebugBridge/UI/DebugBridgeStatusView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(source.contains("TTDebugBridge.states"))
        XCTAssertFalse(source.contains("NotificationCenter.default"))
        XCTAssertLessThan(source.components(separatedBy: "\n").count, 400, "AC-30: < 400 lines")
    }
}
#endif
