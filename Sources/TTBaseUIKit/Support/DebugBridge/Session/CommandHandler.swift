//
//  CommandHandler.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  Mac → device `command` on the control connection (PROTOCOL.md §10, AC-23 device side).
//  Every command gets one signed `commandResult {id, ok, data?, error?}`:
//  - `ping` → `ok`, `data {t}` (device clock, ms) — the Mac measures the round trip;
//  - `setAppearance {style: light|dark|system}` → every window of every connected scene
//    gets `overrideUserInterfaceStyle` on main; the result goes out once it is applied;
//  - anything else → `ok: false, error: "unknownCommand"`; bad args → `"badArgs"`.
//  The HMAC was checked by `SessionCore` before the command gets here.
//
//  `IncomingRouter` sends the live messages `SessionCore` does not handle itself
//  (`command`, `screenshotRequest`) to their handler.
//

#if canImport(UIKit) && !os(watchOS)
import Foundation
import os
import UIKit

final class CommandHandler {
    enum Style: String, Sendable {
        case light, dark, system

        var uiStyle: UIUserInterfaceStyle {
            switch self {
            case .light: return .light
            case .dark: return .dark
            case .system: return .unspecified
            }
        }
    }

    /// Applies the style app-wide. Runs on `uiQueue` (main).
    typealias AppearanceApplier = (Style) -> Void

    let queue: DispatchQueue
    private weak var core: SessionCore?
    private let uiQueue: DispatchQueue
    private let applyAppearance: AppearanceApplier
    private let clock: () -> Date
    private let log = Logger(subsystem: "vn.ttbase.debugbridge", category: "command")
    var onWarning: ((String) -> Void)?

    init(core: SessionCore,
         uiQueue: DispatchQueue = .main,
         applyAppearance: @escaping AppearanceApplier = CommandHandler.applyToAllWindows,
         clock: @escaping () -> Date = Date.init) {
        self.core = core
        self.queue = core.queue
        self.uiQueue = uiQueue
        self.applyAppearance = applyAppearance
        self.clock = clock
    }

    /// A verified `command` (session queue).
    func handle(_ message: WireMessage, on link: SessionLink) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard link.channel == .control else { return warn("command on media dropped") }
        guard let command = try? Wire.decode(Wire.Command.self, from: message.body) else {
            return warn("unreadable command")
        }
        switch command.name {
        case "ping":
            reply(.init(data: .object(["t": .int(Wire.nowMs(clock()))]), id: command.id, ok: true), to: Weak(link))
        case "setAppearance":
            guard let raw = command.args?["style"]?.stringValue, let style = Style(rawValue: raw) else {
                return reply(.init(error: "badArgs", id: command.id, ok: false), to: Weak(link))
            }
            let target = Weak(link)
            let apply = applyAppearance
            uiQueue.async { [weak self] in
                apply(style)
                self?.queue.async {
                    self?.reply(.init(data: .object(["style": .string(style.rawValue)]), id: command.id, ok: true),
                                to: target)
                }
            }
        default:
            reply(.init(error: "unknownCommand", id: command.id, ok: false), to: Weak(link))
        }
    }

    private func reply(_ result: Wire.CommandResult, to link: Weak<SessionLink>) {
        guard let core, let target = link.value, target.isLive else { return }
        do {
            core.send(WireMessage(type: .commandResult, body: try Wire.encode(result)), on: target)
        } catch {
            warn("commandResult not encodable: \(error)")
        }
    }

    private func warn(_ text: String) {
        log.warning("\(text, privacy: .public)")
        onWarning?(text)
    }

    /// Main: every window of every connected scene. A window made later keeps its own style.
    static func applyToAllWindows(_ style: Style) {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { window.overrideUserInterfaceStyle = style.uiStyle }
        }
    }
}

/// A weak reference that can sit in a tuple / closure.
struct Weak<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
}

/// Routes `SessionCore.onMessage` (session queue).
enum IncomingRouter {
    #if DEBUG
    static func install(on core: SessionCore, commands: CommandHandler, screenshots: ScreenshotService) {
        core.onMessage = { link, message in
            switch message.type {
            case .command: commands.handle(message, on: link)
            case .screenshotRequest: screenshots.handle(message, on: link)
            default: break // heartbeatAck and types this build does not act on
            }
        }
    }
    #else
    /// Release: no screenshots (`ScreenshotService` is DEBUG-only); commands still work.
    static func install(on core: SessionCore, commands: CommandHandler) {
        core.onMessage = { link, message in
            if message.type == .command { commands.handle(message, on: link) }
        }
    }
    #endif
}
#endif
