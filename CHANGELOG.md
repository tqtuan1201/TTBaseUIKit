# Changelog

All notable changes to TTBaseUIKit. Versions before 3.0.0 are listed on the
[GitHub tags page](https://github.com/tqtuan1201/TTBaseUIKit/tags).

## [3.0.0] — Unreleased

A major release. **It raises the minimum OS versions and replaces the DebugBridge API.**
Apps that call `TTDebugBridge`, `LogInterceptor` or `TTBPrint(level: "...")` need code
changes. See [MIGRATION-3.0.md](MIGRATION-3.0.md) for the step-by-step guide.

### Breaking

- **Minimum iOS 15.0** (was 14.0), **tvOS 15.0** (was 14.0), **macOS 12.0** (was 10.15).
  watchOS stays at 8.0. An app that targets iOS 14 will not resolve or build against 3.0.0.
  Stay on 2.x for those apps.
- **Swift tools 5.9** (was 5.6): you need **Xcode 15 or later**.
- **`TTDebugBridge` is now a static API** (`public enum`). `TTDebugBridge.shared` and its
  instance methods are gone. Use `TTDebugBridge.start(_:)`, `stop()`, `restart()`,
  `state`, `states`, `log(_:level:)`, `logAPI(_:)`, `pair(fromQR:)`, `unpair(macId:)`,
  `pairedMacs`.
- **Removed types:** `LogInterceptor`, `ConnectionDiagnostics`, `NetworkDiagnosticUtils`,
  `DebugProtocol`, `RelayPairingInfo`, `PairingQRResult`, `TTDebugBridge.BridgeState`,
  `TTDebugBridge.Config` (old fields) and `Notification.Name.ttDebugBridgeStateDidChange`.
- **`TTBPrint(level:)`** takes `TTDebugBridge.LogLevel` (`.debug`, `.info`, `.notice`,
  `.warning`, `.error`, `.fault`) instead of a `String`. `subsystem` is now optional, and a
  new `category` parameter was added.
- **`DebugBridgeViewController`** is now a `final` `UIHostingController`. It can no longer
  be subclassed. Presenting it works as before.
- **New wire protocol (Wire v1).** SDK 3.0 talks only to **DebugKit 2.0 (TTBDebugPlus)** on
  the Mac. Older Mac app builds cannot connect. SDK 2.x apps cannot connect to DebugKit 2.0.

### Added

- **USB and Simulator connect with no setup.** No Info.plist key and no permission prompt.
  The Mac pairs automatically over USB.
- **Wi-Fi (LAN) and relay after one QR pairing.** iOS asks for Local Network access only
  after the first pairing. `Config(lan: false)` turns Wi-Fi off and never asks.
- **Records survive disconnects.** Logs and API records are kept in an on-disk ring buffer
  (10 MB by default) until the Mac confirms them. After a reconnect the Mac gets what it
  missed, without duplicates.
- **Live status on the Mac.** Live, background, paused at a breakpoint, hang, reconnecting
  and app-exited are reported separately.
- `TTDebugBridge.logAPI(.init(...))` for HTTP exchanges. Bodies over
  `Config.maxInlineBody` (256 KB by default) are cut and marked as truncated.
- CPU, memory, thread and FPS samples every 2 s while a Mac is connected. Screenshots on
  request from the Mac.
- `PrivacyInfo.xcprivacy` privacy manifest, shipped with both SPM and CocoaPods.

### Changed

- Pairing secrets are stored in the **Keychain**. On the first `start()` after the upgrade,
  the 2.x `UserDefaults` keys that start with `TTDebugBridge.` are removed once. One of
  them held a relay secret in clear text.
- **The QR scanner and camera code exist only in DEBUG builds.** In Release builds,
  `LogViewHelper` has no "Scan QR" menu item and the binary does not link `AVCapture`.
- The bridge starts only when your app calls `TTDebugBridge.start()`. Wrap that call in
  `#if DEBUG`.
- **Performance samples and screenshots exist only in DEBUG builds.** In a build without the
  `DEBUG` flag (Release, or a custom "Staging" configuration), the bridge still sends logs
  and API records, but no CPU/memory/FPS samples and no screenshots.
- **Relay URLs:** `wss://` works for any host. `ws://` works only for a relay on the same
  machine or the local network (`localhost`, `*.local`, 10/8, 172.16/12, 192.168/16,
  169.254/16, 100.64/10, IPv6 ULA and link-local). Wire v1 frames are signed but not
  encrypted, so a public relay must use TLS. A pairing QR with a public `ws://` relay is
  rejected.
- **Simulator pairs on its own.** An app in the iOS Simulator reaches the Mac over
  loopback, and the Mac accepts it without a QR code. Only the same Mac can reach that
  port, so this is not a remote entry point. Wi-Fi and relay still need a QR pairing.
- `QRScannerView` and `TTBaseDebugKit` moved to `Support/DebugBridge/UI/`. Their public
  names did not change.

### Tested

- iPhone 7 Plus on iOS 15.8.8 (the lowest supported iOS), connected over USB to DebugKit
  2.0.0 (build 15) on macOS: the Example app installs, runs and streams to the Mac.
- iOS Simulator on iOS 18.0: the SDK test suite.

### Tooling

- `scripts/check-release-symbols.sh` builds the Example app in Release and checks that no
  debug-only code is left in the binary: QR scanner types, the camera import, and private
  debug selectors. The list of checks is in `scripts/release-denylist.txt`.
  Run `scripts/check-release-symbols.sh --help` for usage. This tooling is not part of the
  package, so it has no effect on apps that use TTBaseUIKit.

### Unchanged

- UIKit and SwiftUI components, `TTBaseUIKitConfig`, design tokens, `LogViewHelper` and
  the other helpers keep the same public API.
