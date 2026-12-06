//
//  ConsoleCapture.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  `TTBPrint` and `TTDebugBridge.log` → `Wire.ConsoleRecord`. Runs on the calling
//  thread: builds the record only when it has somewhere to go, then hands it off.
//  Batching (LogBatcher, 50 ms / 64 KB) happens in the session layer (B5).
//

#if canImport(UIKit) && !os(watchOS)
import Foundation

enum ConsoleCapture {
    static func record(_ message: String,
                       level: TTDebugBridge.LogLevel,
                       subsystem: String?,
                       category: String?,
                       file: String,
                       line: Int,
                       runtime: BridgeRuntime = .shared,
                       now: Date = Date()) {
        guard runtime.acceptsRecords else { return }
        runtime.submit(.console(makeRecord(message, level: level, subsystem: subsystem, category: category,
                                           file: file, line: line, now: now)))
    }

    static func makeRecord(_ message: String,
                           level: TTDebugBridge.LogLevel,
                           subsystem: String?,
                           category: String?,
                           file: String,
                           line: Int,
                           now: Date = Date()) -> Wire.ConsoleRecord {
        Wire.ConsoleRecord(category: category,
                           file: (file as NSString).lastPathComponent,
                           level: Wire.ConsoleRecord.Level(rawValue: level.rawValue) ?? .debug,
                           line: line,
                           message: message,
                           subsystem: subsystem,
                           ts: Wire.nowMs(now))
    }
}

// MARK: - TTBPrint

/// Drop-in for `print(...)`: prints to the Xcode console, then sends the line to TTBDebugPlus.
public func TTBPrint(_ items: Any...,
                     level: TTDebugBridge.LogLevel = .debug,
                     subsystem: String? = nil,
                     category: String? = nil,
                     separator: String = " ",
                     terminator: String = "\n",
                     file: String = #fileID,
                     line: Int = #line) {
    let message = items.map { "\($0)" }.joined(separator: separator)
    print(message, terminator: terminator)
    TTDebugBridge.log(message, level: level, subsystem: subsystem, category: category,
                      file: file, line: line)
}
#endif
