# Migrating to TTBaseUIKit 3.0

This guide is for apps that use TTBaseUIKit 2.x. It covers what you must change to build
against 3.0.0. The full list of changes is in [CHANGELOG.md](CHANGELOG.md).

**Short version:**

- If your app targets **iOS 15 or later** and **does not call any DebugBridge API**, you
  only need to change the version number.
- If your app targets **iOS 14**, stay on 2.x.
- If your app calls `TTDebugBridge`, `LogInterceptor` or `TTBPrint(level: "...")`, follow
  step 3.

## 1. Check your tools and OS targets

| | 2.x | 3.0 |
|---|---|---|
| iOS | 14.0 | **15.0** |
| tvOS | 14.0 | **15.0** |
| macOS | 10.15 | **12.0** |
| watchOS | 8.0 | 8.0 |
| Xcode | 13.3+ | **15.0+** (Swift tools 5.9) |
| Mac debugger | TTBDebugPlus 1.x | **DebugKit 2.0 (TTBDebugPlus)** |

Raise your app's deployment target to iOS 15.0 (or tvOS 15.0 / macOS 12.0) before you
update. If you do not, Swift Package Manager or CocoaPods will refuse the new version, or
the build will fail with a deployment target error.

## 2. Update the dependency

**Swift Package Manager:**

```swift
.package(url: "https://github.com/tqtuan1201/TTBaseUIKit.git", from: "3.0.0")
```

In Xcode, open *Package Dependencies*, select TTBaseUIKit and set
*Up to Next Major Version* from `3.0.0`.

**CocoaPods:**

```ruby
platform :ios, '15.0'
pod 'TTBaseUIKit', '~> 3.0'
```

Then run `pod update TTBaseUIKit`.

## 3. Replace the DebugBridge calls

`TTDebugBridge` is now a set of static functions. There is no `shared` instance.
Search your project for `TTDebugBridge.shared`, `LogInterceptor` and `TTBPrint(` and
replace them using this table.

| 2.x | 3.0 |
|---|---|
| `TTDebugBridge.shared.start()` | `TTDebugBridge.start()` |
| `TTDebugBridge.shared.config.isEnabled = false` | Do not call `start()` (or call `TTDebugBridge.stop()`) |
| `TTDebugBridge.shared.config.relayHost` / `relayPort` | `TTDebugBridge.start(.init(relay: URL(string: "wss://…")))`, or let the pairing QR carry it. `ws://` is accepted only for a relay on the local network. |
| `serviceType`, `heartbeatInterval`, `reconnectMaxDelay`, `maxBufferedMessages`, `showStateNotice` | Removed. The defaults handle these. |
| `TTDebugBridge.shared.stop()` | `TTDebugBridge.stop()` |
| `TTDebugBridge.shared.state` | `TTDebugBridge.state` (new `State` enum, see below) |
| `onStateChange`, `addStateObserver`, `.ttDebugBridgeStateDidChange` | `for await s in TTDebugBridge.states { … }` |
| `LogInterceptor.shared.install()` | Remove it. Nothing to install. |
| `LogInterceptor.shared.interceptConsoleLog(message:level:…)` | `TTDebugBridge.log(message, level: .info)` |
| `LogInterceptor.shared.interceptAPILog(log, statusCode:method:url:durationMs:)` | `TTDebugBridge.logAPI(.init(method:url:…))` (see below) |
| `TTBPrint("x", level: "error")` | `TTBPrint("x", level: .error)` |
| `handlePairingQRPayload(code)`, `applyRelayConfig(fromQRPayload:)`, `connectManually(pairingString:)` | `try TTDebugBridge.pair(fromQR: code)` |
| `connectManually(host:port:)` | Removed. USB and Simulator connect on their own. For Wi-Fi, pair with a QR. |
| `printDiagnosticReport()`, `getDiagnosticSnapshot()`, `checkInfoPlistConfiguration()` | Removed. The Mac app's *Connection Health* panel shows the link state. |
| `primeLocalNetworkPermission()` | Removed. iOS asks for Local Network only after the first QR pairing. |

### Start the bridge

```swift
#if DEBUG
TTDebugBridge.start()                     // USB + Simulator + Wi-Fi after pairing
// TTDebugBridge.start(.init(lan: false)) // USB + Simulator only, never asks for Local Network
#endif
```

Always wrap `start()` in `#if DEBUG`. The bridge only runs if your app starts it.

### Log API calls

The old `interceptAPILog` took a `LogViewModel` and string bodies. `logAPI` takes the raw
values. Bodies are `Data`, and `duration` is in **seconds** (the old `durationMs` was in
milliseconds).

```swift
#if DEBUG
TTDebugBridge.logAPI(.init(
    method: request.httpMethod ?? "GET",
    url: request.url?.absoluteString ?? "",
    requestHeaders: request.allHTTPHeaderFields ?? [:],
    requestBody: request.httpBody,
    status: (response as? HTTPURLResponse)?.statusCode,
    responseBody: data,
    duration: Date().timeIntervalSince(startedAt),
    error: error?.localizedDescription
))
#endif
```

You can keep calling `LogViewHelper.share.add(withLog:)` for the on-device log viewer.
It did not change.

### Watch the state

The 2.x states (`browsing`, `connecting`, `connected`, `disconnected`, `permissionDenied`)
are replaced by:

```swift
switch TTDebugBridge.state {
case .idle:                    break // start() not called, or stop() called
case .listening(let port):     break // waiting for a Mac
case .live(let peer):          break // peer.macName, peer.path (.usb / .simulator / .lan / .relay)
case .suspended:               break // app in the background
case .failed(let failure):     break // e.g. .noFreePort
}
```

To react to changes:

```swift
Task {
    for await state in TTDebugBridge.states {
        // update your UI
    }
}
```

### Subclasses of DebugBridgeViewController

`DebugBridgeViewController` is now `final`. If you subclassed it, present
`DebugBridgeViewController()` as is, or embed `DebugBridgeStatusView()` in your own screen.

## 4. Info.plist (only for Wi-Fi)

USB and Simulator need no keys. For Wi-Fi, add:

```xml
<key>NSLocalNetworkUsageDescription</key>
<string>Required for connecting to TTBDebugPlus on macOS to stream debug logs.</string>
<key>NSBonjourServices</key>
<array>
    <string>_ttbdebug._tcp</string>
</array>
```

If you used `Config(lan: false)`, you can remove these keys.

## 5. Update the Mac app

Install **DebugKit 2.0 (TTBDebugPlus)**. It speaks the new protocol (Wire v1). The two
sides do not work across versions:

- an older Mac app cannot connect to an app built with SDK 3.0;
- DebugKit 2.0 cannot connect to an app built with SDK 2.x.

## 6. What happens on first launch

- The first `start()` removes the 2.x `UserDefaults` keys that start with `TTDebugBridge.`.
  Pairing secrets now live in the Keychain. You need to pair Wi-Fi Macs again, once.
- In Release builds, the QR scanner and camera code are compiled out. `LogViewHelper` shows
  no "Scan QR" item.
- Performance samples and screenshots also exist only in builds with the `DEBUG` flag. If
  you run the bridge in a custom configuration (for example "Staging"), logs and API
  records still reach the Mac, but the Performance and Screen tabs stay empty.
- An app in the iOS Simulator pairs with the Mac it runs on without a QR code. A real
  device pairs automatically over USB. Wi-Fi and relay need one QR pairing.

## Checklist

- [ ] Deployment target is iOS 15.0 or later (tvOS 15.0, macOS 12.0).
- [ ] Xcode 15 or later.
- [ ] Dependency points to `3.0.0`.
- [ ] No `TTDebugBridge.shared`, `LogInterceptor` or `TTBPrint(level: "…")` left in the project.
- [ ] `TTDebugBridge.start()` is inside `#if DEBUG`.
- [ ] Info.plist has the two keys if you use Wi-Fi.
- [ ] DebugKit 2.0 is installed on the Mac.
- [ ] The app builds in both Debug and Release.
