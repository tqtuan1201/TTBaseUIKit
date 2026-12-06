---
name: "ttb-skill-init-debug"
description: "TTBDebugPlus + TTBaseDebugKit integration for TTBaseUIKit projects."
version: "2.0.0"
---

# ttb-skill-init-debug — TTBDebugPlus Integration

## Purpose

Setup TTBDebugPlus and TTBaseDebugKit for enhanced debugging capabilities in TTBaseUIKit projects.

## Mandatory Preflight Execution Gate

Before generating code or modifying files, run `ttb-skill-shared/fragments/ttb-preflight-execution-gate.frag.md`.

Required checks:

- Analyze intent, task type, scope, impacted files/modules, dependencies, architecture constraints, coding standards, and project-specific rules.
- Validate required inputs such as target module, screen/component name, file location, navigation flow, expected output, API contract, state management, routing, localization, naming, and reusable component requirements.
- Detect ambiguity, conflicting requirements, incomplete business logic, unclear UX/navigation, unclear module ownership, and unclear architecture direction.
- Score confidence from `0-100`: execute at `90-100`, execute with warning assumptions at `70-89`, and ask a survey below `70` using `ttb-skill-shared/templates/ttb-clarification-survey.md`.
- Support English, Vietnamese, mixed-language, diacritic-free Vietnamese, and light typo prompts.

## When to Run

Run via `/ttb-init-debug` command when user selected TTBDebugPlus in Phase 0.

## What is TTBDebugPlus?

TTBDebugPlus (DebugKit 2.0) is a macOS companion app for TTBaseUIKit 3.0+. It shows, live:
- Console logs (`TTBPrint`, `TTDebugBridge.log`)
- API calls sent with `TTDebugBridge.logAPI` (HAR / Postman / cURL export)
- Performance (CPU, memory, FPS, threads), screenshots and screen recording
- Remote commands such as Dark / Light appearance

The **iOS app listens, the Mac connects**. USB and Simulator work with no setup; Wi-Fi and Relay need one QR pairing. Every frame is signed with HMAC-SHA256. Protocol: `TTBDebugPlus/source/Protocol/PROTOCOL.md`.

## Prerequisites

1. TTBaseUIKit **3.0.0+** (iOS 15+). DebugKit 2.0 does not talk to SDK 2.x.
2. TTBDebugPlus installed on the Mac (internal DMG, signed with Developer ID).
3. The iOS app on a USB-connected device or a Simulator. Wi-Fi / Relay are optional.

## Step 1: Install TTBDebugPlus

Open `TTBDebugPlus-Installer.dmg` and drag the app to Applications. There is no server to start.

## Step 2: Add TTBaseUIKit 3.0

### For SPM

```swift
dependencies: [
    .package(url: "https://github.com/tqtuan1201/TTBaseUIKit.git", from: "3.0.0"),
]
```

### For CocoaPods

```ruby
pod 'TTBaseUIKit', '~> 3.0'
```

The bridge lives in `Sources/TTBaseUIKit/Support/DebugBridge/` — `import TTBaseUIKit` is enough.

## Step 3: Start the bridge in AppDelegate

```swift
// [TTBaseUIKit-AI-Agents]: TTBaseUIKit Agent Support is active 🚀
//  AppDelegate.swift
//  {AppName}
//
import UIKit
import TTBaseUIKit

@main
class AppDelegate: UIResponder, UIApplicationDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        setupTTBaseUIKit()
        DebugBridgeConfig.configure()
        return true
    }

    // MARK: - TTBaseUIKit Setup

    private func setupTTBaseUIKit() {
        TTBaseUIKitConfig.withDefaultConfig(
            withFontConfig: TTBaseUIKitFontConfig(),
            frameSize: TTBaseUIKitFrameSize(),
            view: TTBaseUIKitViewConfig()
        )?.start(withViewLog: true)   // also turns on the on-device TTBaseDebugKit
    }
}
```

SwiftUI apps call `DebugBridgeConfig.configure()` from `App.init()`.

## Step 4: DebugBridgeConfig

Create `Core/Utilities/DebugBridgeConfig.swift`:

```swift
// [TTBaseUIKit-AI-Agents]: TTBaseUIKit Agent Support is active 🚀
//  DebugBridgeConfig.swift
//  {AppName}
//
import Foundation
import TTBaseUIKit

enum DebugBridgeConfig {
    /// Relay for testers on other networks. nil = use the relay carried in the pairing QR, if any.
    static let relayURL: URL? = nil
    /// false = USB + Simulator only: no Local Network prompt, no Info.plist keys.
    static let enableWiFi = true

    static func configure() {
        #if DEBUG
        TTDebugBridge.start(.init(lan: enableWiFi, relay: relayURL))
        #endif
    }
}
```

`start()` is idempotent and thread-safe; `stop()` closes every session; `restart()` starts again with the last config. Other `Config` fields: `maxInlineBody` (256 KB), `ringBufferBytes` (10 MB), `portRange` (`47810...47825`), `deviceName`.

## Step 5: Log console lines and API calls

```swift
// Console — TTBPrint replaces print(): Xcode console + TTBDebugPlus
TTBPrint("User logged in: \(userId)", level: .info, subsystem: "Auth")
TTDebugBridge.log("Cache cleared", level: .debug, subsystem: "Storage", category: "Cache")

// API — URLSession is NOT captured automatically; call this from the network layer
#if DEBUG
TTDebugBridge.logAPI(.init(
    date: startedAt,
    method: request.httpMethod ?? "GET",
    url: request.url?.absoluteString ?? "",
    requestHeaders: request.allHTTPHeaderFields ?? [:],
    requestBody: request.httpBody,
    status: http?.statusCode,
    responseHeaders: http?.allHeaderFields as? [String: String],
    responseBody: data,
    duration: Date().timeIntervalSince(startedAt),
    error: error?.localizedDescription
))
#endif
```

Levels: `.debug`, `.info`, `.notice`, `.warning`, `.error`, `.fault`.

## Step 6: Debug tab (optional)

Do **not** write your own `DebugBridgeViewController` — the SDK ships one. Show it from the Debug tab:

```swift
#if DEBUG
// UIKit
navigationController?.pushViewController(DebugBridgeViewController(), animated: true)
// SwiftUI
NavigationLink("Debug Bridge") { DebugBridgeStatusView() }
#endif
```

It shows the state, the paired Macs, Scan (QR pairing), Unpair and Restart. To build your own status UI, read `TTDebugBridge.state` or iterate `TTDebugBridge.states`:

```swift
Task { @MainActor in
    for await state in TTDebugBridge.states {
        switch state {
        case .idle: statusLabel.text = "Off"
        case .listening: statusLabel.text = "Waiting for the Mac"
        case .live(let peer): statusLabel.text = "Live — \(peer.macName) (\(peer.path.rawValue))"
        case .suspended: statusLabel.text = "Paused (background)"
        case .failed(let error): statusLabel.text = "Failed: \(error)"
        }
    }
}
```

Localization keys if you add text of your own:

```
/* Debug */
"App.Debug.Nav.Title" = "Debug";
"App.Debug.Button.OpenBridge" = "Debug Bridge";
```

```
/* Debug */
"App.Debug.Nav.Title" = "Debug";
"App.Debug.Button.OpenBridge" = "Kết nối TTBDebugPlus";
```

## Step 7: Wi-Fi and Relay (optional)

Wi-Fi needs these Info.plist keys. iOS asks for Local Network access only after the first QR pairing:

```xml
<key>NSLocalNetworkUsageDescription</key>
<string>Required for connecting to TTBDebugPlus on macOS to stream debug logs.</string>
<key>NSBonjourServices</key>
<array>
    <string>_ttbdebug._tcp</string>
</array>
<!-- Only for the built-in QR scanner -->
<key>NSCameraUsageDescription</key>
<string>Used to scan the TTBDebugPlus pairing QR code.</string>
```

Pair once: Mac → **Pair with QR…** (device menu or Connection Health); iPhone → Debug Bridge → **Scan** (or `try TTDebugBridge.pair(fromQR: code)`). Codes expire after 5 minutes. `TTDebugBridge.pairedMacs` / `TTDebugBridge.unpair(macId:)` manage pairings. For Relay, set the relay URL on the Mac (Settings → Relay) before pairing, or pass `relay:` in `Config`.

## TTDebugBridge API (3.0)

```swift
TTDebugBridge.start(_ config: Config = Config())
TTDebugBridge.stop()
TTDebugBridge.restart()
TTDebugBridge.state            // State: .idle · .listening(port:) · .live(Peer) · .suspended · .failed(Failure)
TTDebugBridge.states           // AsyncStream<State>
TTDebugBridge.log(_:level:subsystem:category:)
TTDebugBridge.logAPI(_ record: APIRecord)
TTDebugBridge.pair(fromQR:)    // throws PairError: .invalidCode · .expired · .unsupportedVersion
TTDebugBridge.unpair(macId:)
TTDebugBridge.pairedMacs
TTBPrint(_ items: Any..., level:subsystem:category:)
// UI: DebugBridgeStatusView (SwiftUI), DebugBridgeViewController (UIKit), QRScannerView
```

## Verification Checklist

- [ ] TTBaseUIKit `3.0.0+`, deployment target iOS 15+
- [ ] `TTDebugBridge.start(...)` runs at launch inside `#if DEBUG`
- [ ] Network layer calls `TTDebugBridge.logAPI` (no automatic capture)
- [ ] `print` replaced by `TTBPrint` where logs should reach the Mac
- [ ] No custom class named `DebugBridgeViewController` in the app
- [ ] Wi-Fi only: `NSLocalNetworkUsageDescription` + `NSBonjourServices` present
- [ ] App on USB or Simulator appears in TTBDebugPlus with no tap
- [ ] xcodebuild BUILD SUCCEEDED

## Troubleshooting

| Issue | Cause | Fix |
|-------|-------|-----|
| USB / Simulator device not in TTBDebugPlus | `start()` not called, or Release build | Check `TTDebugBridge.state` is `.listening` in the DEBUG build |
| `.failed(.noFreePort)` | Every port in `portRange` taken | Pass another `portRange` |
| Wi-Fi device shows "Needs pairing" | Not paired yet | Mac → Pair with QR…, scan from Debug Bridge |
| Wi-Fi never connects after pairing | Local Network denied or Info.plist keys missing | Enable in Settings → Privacy & Security → Local Network; add the keys |
| No API calls in Network tab | `logAPI` not called | Add `TTDebugBridge.logAPI` in the network layer |
| Build error: `DebugBridgeViewController` redeclared | App defines its own class with the SDK's name | Remove or rename the app's class |

---

**Version**: 2.0.0 | **Date**: 2026-12-03
