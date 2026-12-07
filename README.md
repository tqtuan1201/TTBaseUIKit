<p align="center">
  <img src="https://tqtuan1201.github.io/images/TTBaseUIKit-Info-BG-1x.png" alt="TTBaseUIKit Banner" width="100%"/>
</p>

<h1 align="center">TTBaseUIKit</h1>

<p align="center">
  <strong>Build iOS Apps Faster — 100+ Production-Ready Base Views for UIKit & SwiftUI</strong>
</p>

<p align="center">
  <a href="https://github.com/tqtuan1201/TTBaseUIKit/releases"><img src="https://img.shields.io/badge/version-3.0.0-blue.svg" alt="Version"></a>
  <a href="https://swift.org"><img src="https://img.shields.io/badge/Swift-5.0+-orange.svg" alt="Swift"></a>
  <a href="https://developer.apple.com/ios/"><img src="https://img.shields.io/badge/iOS-14%2B-green.svg" alt="iOS"></a>
  <a href="https://github.com/tqtuan1201/TTBaseUIKit/blob/master/LICENSE"><img src="https://img.shields.io/badge/license-MIT-lightgrey.svg" alt="License"></a>
  <a href="https://cocoapods.org/pods/TTBaseUIKit"><img src="https://img.shields.io/badge/CocoaPods-compatible-red.svg" alt="CocoaPods"></a>
  <a href="https://swift.org/package-manager"><img src="https://img.shields.io/badge/SPM-compatible-brightgreen.svg" alt="SPM"></a>
</p>

<p align="center">
  <a href="https://tqtuan1201.github.io/public/docs/ttbaseuikit/">📖 Documentation</a> •
  <a href="https://tqtuan1201.github.io/public/docs/ttbaseuikit/getting-started.html">🚀 Getting Started</a> •
  <a href="https://tqtuan1201.github.io/public/docs/ttbaseuikit/best-practice.html">🎯 Best Practice</a> •
  <a href="https://tqtuan1201.github.io/public/docs/ttbaseuikit/ttbdebugplus.html">🛠 TTBDebugPlus</a> •
  <a href="https://tqtuan1201.github.io/public/docs/ttbaseuikit/showcase.html">📱 Showcase</a> •
  <a href="https://tqtuan1201.github.io/public/docs/ttbaseuikit/blog.html">📝 Blog</a>
</p>

---

## Overview

TTBaseUIKit is an enterprise-grade iOS framework that eliminates boilerplate and accelerates development by providing **100+ production-ready base views** for both **UIKit** (programmatic) and **SwiftUI** (declarative). Ship production UI in hours, not days.

<p align="center">
  <img src="https://tqtuan1201.github.io/images/ttbaseuikit_compress_2.gif" width="80%" alt="TTBaseUIKit Demo" />
</p>

### Key Numbers

| Metric | Count |
|--------|-------|
| UIKit Components | 72+ |
| SwiftUI Views | 51+ |
| AI Agent Skills | 17 |
| Production Apps Shipped | 36+ |
| Users Reached | 5M+ |

## Features

### 🧱 UIKit Foundation
Production-ready programmatic views with **zero Storyboard/XIB** dependency:
- `TTBaseUIViewController`, `TTBaseUITableViewController`, `TTBaseUICollectionViewController`
- `TTBaseUIView`, `TTBaseUILabel`, `TTBaseUIButton`, `TTBaseUITextField`, `TTBaseUITextView`
- `TTBaseUIImageView`, `TTBaseUIStackView`, `TTBaseUIScrollView`
- `ViewCodable` protocol — structured lifecycle: `setupData → makeUI → makeConstraints → bindViewModel`
- Popup, Notification, Skeleton Loading, Segmented Control, PIN Input, and more
- Programmatic Auto Layout helpers — chainable, clean constraint syntax

### 🎨 SwiftUI Modernity (v2.3.0+)
Full SwiftUI support targeting iOS 15+:
- `BaseSUIView`, `BaseSUIText`, `BaseSUIButton`, `BaseSUIImage`
- `BaseSUIList`, `BaseSUIGroup`, `BaseSUITabView`, `BaseSUINavLink`
- `BaseSUISlider`, `BaseSUIToggle`, `BaseSUITextField`, `BaseSUIProgress`
- View modifiers: `ttFont()`, `ttShadow()`, `ttPadding()`
- Built-in Shimmer / Skeleton loading animations

### 🛠 Built-in UI Debug Kit (v2.2.1+)
Activate with a single line — no additional dependencies:
- **Triple-tap Layout Inspector** — visualize constraints and view hierarchy
- **API Response Log Viewer** — inspect request/response data in-app
- **Screen Capture** — annotate screenshots and share with team
- **Developer Settings Panel** — toggle environments, feature flags

```swift
LogViewHelper.share.config(
    withDes: "Debug Panel",
    isStartAppToShow: false,
    passCode: ""
).onShow()
// Long-press any screen to open | Triple-tap to inspect layout
```

<p align="center">
  <img src="https://tqtuan1201.github.io/images/TTBaseUIKit-DebugKit.gif" width="80%" alt="UI Debug Kit" />
</p>

### 🖥 TTBDebugPlus — macOS Companion Debugger

A **professional-grade native macOS app** for debugging iOS applications in real-time. Built entirely with SwiftUI.

> ⚠️ **Requires TTBaseUIKit `v3.0.0` or later (iOS 15+).** DebugKit 2.0 uses the new Wire v1 protocol and does not talk to SDK 2.x.

| Feature | Description |
|---------|-------------|
| 📋 Live Console | Real-time log streaming with level filtering & JSON inspector |
| 🌐 Network Inspector | Full HTTP inspection, JSON Tree Viewer, cURL & Postman export |
| 📱 Device Control | Remote screenshot, dark mode toggle, app lifecycle management |
| 📊 Performance Monitor | CPU, Memory, FPS charts, bandwidth monitoring, API analytics |
| 💬 Feedback Reporter | Structured bug reports with annotated screenshots |
| 📤 Export & Share | HAR, Postman Collection v2.1, cURL, session files (.ttbsession) |

**Architecture:** the iOS app listens, the Mac connects — USB and Simulator with zero setup, Wi-Fi (Bonjour) and Relay after one QR pairing. Wire v1 protocol, HMAC-SHA256 on every frame, records resent from an on-device ring buffer after a drop.

<table>
<tr>
<td align="center" width="50%">
<strong>🚀 iOS SDK Integration Guide</strong><br/>
<img src="https://tqtuan1201.github.io/public/docs/ttbaseuikit/images/ttbdebugplus-guide.png" alt="TTBDebugPlus Integration Guide" width="100%"/>
</td>
<td align="center" width="50%">
<strong>📱 Device Control & Screenshot</strong><br/>
<img src="https://tqtuan1201.github.io/public/docs/ttbaseuikit/images/ttbdebugplus-device.png" alt="TTBDebugPlus Device Control" width="100%"/>
</td>
</tr>
<tr>
<td align="center" width="50%">
<strong>✏️ Screenshot Annotation</strong><br/>
<img src="https://tqtuan1201.github.io/public/docs/ttbaseuikit/images/ttbdebugplus-annotation.png" alt="TTBDebugPlus Annotation" width="100%"/>
</td>
<td align="center" width="50%">
<strong>🛠 Dev Tools — JSON Editor</strong><br/>
<img src="https://tqtuan1201.github.io/public/docs/ttbaseuikit/images/ttbdebugplus-devtools.png" alt="TTBDebugPlus Dev Tools" width="100%"/>
</td>
</tr>
</table>

> **[📥 Download TTBDebugPlus for macOS](https://github.com/tqtuan1201/TTBDebugPlus/blob/dev/apps-build-dmg/TTBDebugPlus-Installer.dmg)** (always latest on `dev` · macOS 14+)

> **DebugKit 2.0 (TTBaseUIKit 3.0):** call `TTDebugBridge.start()` inside `#if DEBUG`. A USB-connected iPhone or a Simulator app appears in TTBDebugPlus with no Info.plist key and no prompt. Log with `TTBPrint(...)` / `TTDebugBridge.log(...)` and `TTDebugBridge.logAPI(.init(...))` (URLSession is not captured automatically).
> For **Wi-Fi**, add these 2 keys and pair once with a QR (Mac: *Pair with QR…*; iPhone: `DebugBridgeViewController()` → Scan). iOS asks for Local Network access only after pairing:
> ```xml
> <key>NSLocalNetworkUsageDescription</key>
> <string>Required for connecting to TTBDebugPlus on macOS to stream debug logs.</string>
> <key>NSBonjourServices</key>
> <array>
>     <string>_ttbdebug._tcp</string>
> </array>
> ```
> Full steps + troubleshooting: see "iOS SDK Integration" in the TTBDebugPlus companion project's README, or the hosted guide below.

> 📖 [Full documentation & SDK integration guide →](https://tqtuan1201.github.io/public/docs/ttbaseuikit/ttbdebugplus.html)

### 🤖 AI Agent Ready
Pre-configured for modern AI coding assistants:
- **GitHub Copilot** — custom instructions & workspace prompts
- **Claude Code** — CLAUDE.md with project context
- **Xcode Agent Skills** — 17 custom agent skills
- **Google Gemini** — GEMINI.md configuration
- **OpenAI Codex** — codex.md setup

> 📖 [Explore AI Agent Skills →](https://tqtuan1201.github.io/public/docs/ttbaseuikit/ai-agents/index.html)

### 🎨 Configurable Design System
Control every aspect of your app's appearance globally:

```swift
let view = ViewConfig()
view.viewBgNavColor = .systemBlue
view.buttonBgDef    = .systemBlue
view.viewBgColor    = .white

let size = SizeConfig()
size.H_BUTTON = 44.0
size.H_SEG    = 50.0

let font = FontConfig()
font.HEADER_H       = 16
font.TITLE_H        = 14
font.SUB_TITLE_H    = 12

TTBaseUIKitConfig.withDefaultConfig(
    withFontConfig: font,
    frameSize: size,
    view: view
)?.start(withViewLog: true)
```

| Config | Purpose | Reference |
|--------|---------|-----------|
| [`ViewConfig`](https://github.com/tqtuan1201/TTBaseUIKit/blob/master/Sources/TTBaseUIKit/BaseConfig/ViewConfig.swift) | Colors for buttons, labels, backgrounds, navigation | Global theme |
| [`SizeConfig`](https://github.com/tqtuan1201/TTBaseUIKit/blob/master/Sources/TTBaseUIKit/BaseConfig/SizeConfig.swift) | Heights, corner radius, icon sizes, spacing | Layout system |
| [`FontConfig`](https://github.com/tqtuan1201/TTBaseUIKit/blob/master/Sources/TTBaseUIKit/BaseConfig/FontConfig.swift) | Typography scale: header, title, subtitle, body | Type system |

## Installation

> **Upgrading from 2.x?** 3.0.0 needs iOS 15+ and Xcode 15+, and replaces the `TTDebugBridge` API. Apps that still target iOS 14 should stay on 2.x. See [MIGRATION-3.0.md](MIGRATION-3.0.md) and [CHANGELOG.md](CHANGELOG.md).

### Swift Package Manager (Recommended)

**Via Xcode:**
1. File → Add Package Dependencies...
2. Enter URL: `https://github.com/tqtuan1201/TTBaseUIKit.git`
3. Select "Up to Next Major" from `3.0.0`

**Via `Package.swift`:**
```swift
dependencies: [
    .package(url: "https://github.com/tqtuan1201/TTBaseUIKit.git", from: "3.0.0")
]
```

### CocoaPods

```ruby
platform :ios, '15.0'
pod 'TTBaseUIKit', '~> 3.0'
```

### Carthage

```ruby
github "tqtuan1201/TTBaseUIKit"
```

### Manual

1. Clone or download the repository
2. Add `TTBaseUIKit.xcodeproj` to your project
3. Add `TTBaseUIKit.framework` as an embedded binary (General tab) and target dependency (Build Phases tab)

## Quick Start

```swift
import UIKit
import TTBaseUIKit

@main
class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {

        // 1. Configure design system
        let view = ViewConfig()
        let size = SizeConfig()
        let font = FontConfig()
        
        TTBaseUIKitConfig.withDefaultConfig(
            withFontConfig: font,
            frameSize: size,
            view: view
        )?.start(withViewLog: true)

        // 2. (Optional) Enable debug bridge for TTBDebugPlus macOS
        #if DEBUG
        TTDebugBridge.start()   // USB + Simulator need no setup; Wi-Fi needs one QR pairing
        #endif

        // 3. Set root view controller
        window = UIWindow(frame: UIScreen.main.bounds)
        window?.rootViewController = UINavigationController(
            rootViewController: HomeViewController()
        )
        window?.makeKeyAndVisible()
        
        return true
    }
}
```

## Usage Examples

### UIKit — Custom ViewController

```swift
import TTBaseUIKit

class HomeViewController: TTBaseUIViewController<TTBaseUIView> {

    let titleLabel = TTBaseUILabel()
    let actionButton = TTBaseUIButton()

    override func viewDidLoad() {
        super.viewDidLoad()
    }
}

extension HomeViewController: TTViewCodable {

    func setupStyles() {
        titleLabel.setText(text: "Welcome")
        actionButton.setText(text: "Get Started")
    }

    func setupCustomView() {
        view.addSubview(titleLabel)
        view.addSubview(actionButton)
    }

    func setupConstraints() {
        titleLabel.setTopAnchor(constant: 20)
        titleLabel.setCenterXAnchor(constant: 0)
        actionButton.setTopAnchor(titleLabel, constant: 16)
        actionButton.setCenterXAnchor(constant: 0)
    }
}
```

### SwiftUI — Declarative View

```swift
import TTBaseUIKit

struct HomeView: BaseSUIView {
    var body: some View {
        VStack(spacing: 16) {
            BaseSUIText("Welcome to TTBaseUIKit")
                .ttFont(type: .HEADER_H)
                .foregroundColor(.primary)

            BaseSUIButton(title: "Get Started") {
                // action
            }
            .ttButtonStyle(.filled)

            BaseSUIList(items: viewModel.items) { item in
                ItemRowView(item: item)
            }
        }
        .baseSUIPadding()
    }
}
```

### Auto Layout Helpers

```swift
// Chainable programmatic constraints
myView.setTopAnchor(constant: 16)
myView.setLeadingAnchor(constant: 20)
myView.setTrailingAnchor(constant: 20)
myView.setBottomAnchor(constant: 16)
myView.setCenterXAnchor(constant: 0)
myView.setcenterYAnchor(constant: 0)
```

### UI Components

```swift
// Notification banner
let noti = TTBaseNotificationViewConfig(with: window)
noti.setText(with: "Success!", subTitle: "Operation completed")
noti.notifiType = .SUCCESS
noti.onShow()

// Popup dialog
let popup = TTPopupViewController(
    title: "Confirm",
    subTitle: "Are you sure?",
    isAllowTouchPanel: true
)
present(popup, animated: true)

// Empty state for table view
tableView.setStaticBgNoData(
    title: "No Data",
    des: "Nothing to show yet"
) {
    print("Retry tapped")
}
```

## Project Structure

```
TTBaseUIKit/
├── Sources/TTBaseUIKit/
│   ├── BaseConfig/          # ViewConfig, SizeConfig, FontConfig
│   ├── Coordinators/        # Navigation coordination
│   ├── CustomView/          # 72+ UIKit base views
│   │   ├── BaseUIView/
│   │   ├── BaseUILabel/
│   │   ├── BaseUIButton/
│   │   ├── BaseUITextField/
│   │   ├── BaseUITableView/
│   │   ├── BaseUICollectionView/
│   │   ├── ViewCodable/
│   │   └── ...
│   ├── SwiftUIView/         # 51+ SwiftUI views
│   │   ├── BaseSUIView/
│   │   ├── BaseSUIText/
│   │   ├── BaseSUIButton/
│   │   └── ...
│   ├── Extensions/          # String, Date, JSON, Device utilities
│   └── Support/
│       ├── DebugBridge/     # TTBDebugPlus iOS SDK
│       └── Resources/      # Fonts, Images
├── TTBaseUIKitExample/      # Official sample project
├── TTBDebugPlus/            # macOS companion app (Xcode project)
├── Agents/                  # AI agent configurations
├── docs/                    # Documentation website
├── Package.swift
├── TTBaseUIKit.podspec
└── LICENSE
```

## 🎯 Best Practice — Run First, Read Code Later

> **The fastest way to learn TTBaseUIKit:** Clone the example project, run it first, explore all features in action — *then* study the code. Developers who run examples first learn frameworks 10x faster.

📖 [**Full Best Practice Guide →**](https://tqtuan1201.github.io/public/docs/ttbaseuikit/best-practice.html)

### Quick Start (60 seconds)

```bash
git clone https://github.com/tqtuan1201/TTBaseUIKit.git
open TTBaseUIKit.xcodeproj
# Select TTBaseUIKitExample target → Run (⌘R)
```

### What's Inside TTBaseUIKitExample

The [`TTBaseUIKitExample`](https://github.com/tqtuan1201/TTBaseUIKit/tree/master/TTBaseUIKitExample) is a full-featured sample app with **5 tabs**:

| Tab | Description | Tech |
|-----|-------------|------|
| 📋 **Menu** | Framework overview, theme config, base components showcase | UIKit |
| ✨ **Demos** | 7 real-world demos — Recipe Book, Product Catalog, User Directory, Social Feed, Quotes Wall, Todo Manager, Photo Gallery | SwiftUI + API |
| 🔗 **DebugBridge** | DebugKit 2.0 (TTBDebugPlus) macOS companion — real-time logs, network inspector, remote screenshots | v3.0.0+ |
| 🔍 **UI Debug** | Built-in TTBaseDebugKit — layout inspector, API logger, screen capture | v2.2.1+ |
| 👤 **Contact** | Author info and portfolio links | UIKit |

### Example Screenshots

<table>
<tr>
<td align="center" width="25%">
<strong>📋 Menu</strong><br/>
<img src="https://tqtuan1201.github.io/public/docs/ttbaseuikit/images/sample/iOS_sam_01.jpeg" alt="Menu Tab" width="100%"/>
</td>
<td align="center" width="25%">
<strong>✨ Demos</strong><br/>
<img src="https://tqtuan1201.github.io/public/docs/ttbaseuikit/images/sample/iOS_sam_02.jpeg" alt="Demos Tab" width="100%"/>
</td>
<td align="center" width="25%">
<strong>🔗 DebugBridge</strong><br/>
<img src="https://tqtuan1201.github.io/public/docs/ttbaseuikit/images/sample/iOS_sam_03.jpeg" alt="DebugBridge Tab" width="100%"/>
</td>
<td align="center" width="25%">
<strong>🔍 UI Debug</strong><br/>
<img src="https://tqtuan1201.github.io/public/docs/ttbaseuikit/images/sample/iOS_sam_04.jpeg" alt="UI Debug Tab" width="100%"/>
</td>
</tr>
</table>

### Code Architecture

The example follows a clean architecture pattern:

```
AppDelegate (Config) → AppCoordinator (TabBar) → ViewControllers (ViewCodable)
```

- **AppDelegate** — Configure `ViewConfig`, `SizeConfig`, `FontConfig`, `StyleConfig`, `ParamConfig` + start `TTDebugBridge`
- **AppCoordinator** — Setup `UITabBarController` with 5 tabs using Coordinator pattern
- **ViewControllers** — Implement `ViewCodable` protocol: `setupData → makeUI → makeConstraints → bindViewModel`

### UIKit Demo Categories

The Menu tab includes **11 UIKit demo categories**:

| Demo | What It Shows |
|------|---------------|
| Auto Layout | Programmatic constraints with chainable helpers |
| Calendar | Custom calendar view implementation |
| Cell Types | Table/Collection cell patterns |
| CollectionView | BaseUICollectionViewController demos |
| Components | Buttons, labels, text fields, images |
| Empty Table | Empty state + retry pattern |
| Message | Notification banners & alerts |
| Popup | Modal dialogs & bottom sheets |
| Skeleton | Loading placeholder animations |
| TableView | BaseUITableViewController patterns |
| ViewController | ViewCodable lifecycle demos |

## Apps Built with TTBaseUIKit

<table>
<tr>
<td align="center" width="25%">
<strong>12Bay iOS</strong><br/>
<em>✈️ Travel • #20 App Store VN</em><br/>
<sub>UIKit + SwiftUI • MVVM/VIPER</sub>
</td>
<td align="center" width="25%">
<strong>Aihealth - Truedoc</strong><br/>
<em>🏥 Healthcare • Pre-Series A</em><br/>
<sub>UIKit • AI Diagnostics</sub>
</td>
<td align="center" width="25%">
<strong>TMS Mobile</strong><br/>
<em>🚛 Logistics</em><br/>
<sub>UIKit • Real-time GPS</sub>
</td>
<td align="center" width="25%">
<strong>WECARE 247</strong><br/>
<em>🫶 Care Management</em><br/>
<sub>UIKit + SwiftUI</sub>
</td>
</tr>
<tr>
<td align="center" width="25%">
<strong>12Bay macOS</strong><br/>
<em>🖥️ Mac Catalyst</em><br/>
<sub>Shared codebase with iOS</sub>
</td>
<td align="center" width="25%">
<strong>AiDoctor</strong><br/>
<em>⚕️ Telemedicine</em><br/>
<sub>UIKit • Video Consult</sub>
</td>
<td align="center" width="25%">
<strong>AiPharmacy</strong><br/>
<em>💊 Pharmacy</em><br/>
<sub>UIKit • Order Management</sub>
</td>
<td align="center" width="25%">
<strong>Contacts Plus</strong><br/>
<em>👤 Productivity</em><br/>
<sub>UIKit • App Store</sub>
</td>
</tr>
</table>

> **36+ production apps** shipped across Travel, Healthcare, Logistics, Education, and more.
> See full showcase → [Apps Showcase](https://tqtuan1201.github.io/public/docs/ttbaseuikit/showcase.html)

## Documentation

| Resource | Link |
|----------|------|
| 📖 Full Documentation | [tqtuan1201.github.io/public/docs/ttbaseuikit](https://tqtuan1201.github.io/public/docs/ttbaseuikit/) |
| 🚀 Getting Started | [Installation & Setup Guide](https://tqtuan1201.github.io/public/docs/ttbaseuikit/getting-started.html) |
| 🧱 UIKit Components | [72+ Component Docs](https://tqtuan1201.github.io/public/docs/ttbaseuikit/uikit/index.html) |
| 🎨 SwiftUI Views | [51+ View Docs](https://tqtuan1201.github.io/public/docs/ttbaseuikit/swiftui/index.html) |
| 🛠 TTBDebugPlus | [macOS Debugger & SDK Guide](https://tqtuan1201.github.io/public/docs/ttbaseuikit/ttbdebugplus.html) |
| 🤖 AI Agent Skills | [17 Agent Configurations](https://tqtuan1201.github.io/public/docs/ttbaseuikit/ai-agents/index.html) |
| 🎯 Best Practice | [Run First, Read Code Later](https://tqtuan1201.github.io/public/docs/ttbaseuikit/best-practice.html) |
| 🎬 Project Demo | [TTBaseUIKitExample Demo](https://tqtuan1201.github.io/public/docs/ttbaseuikit/demo.html) |
| 📱 Apps Showcase | [36+ Production Apps](https://tqtuan1201.github.io/public/docs/ttbaseuikit/showcase.html) |
| 📝 Author's Blog | [Technical Articles](https://tqtuan1201.github.io/public/docs/ttbaseuikit/blog.html) |

## Requirements

| Requirement | Minimum |
|-------------|---------|
| iOS | 15.0+ |
| macOS | 12.0+ |
| Swift | 5.9+ |
| Xcode | 15.0+ (Swift tools 5.9) |
| TTBDebugPlus (macOS) | macOS 14+ |

## Contributing

Contributions are welcome! Feel free to:

1. Fork the repository
2. Create a feature branch (`git checkout -b feature/amazing-feature`)
3. Commit your changes (`git commit -m 'Add amazing feature'`)
4. Push to the branch (`git push origin feature/amazing-feature`)
5. Open a Pull Request

If you find TTBaseUIKit useful, please consider giving it a ⭐ — it helps others discover the project.

## Author

**Truong Quang Tuan** — Mobile Lead & Framework Author

- 🌐 Website: [tqtuan1201.github.io](https://tqtuan1201.github.io/)
- 📧 Email: [truongquangtuanit@gmail.com](mailto:truongquangtuanit@gmail.com)
- 👤 Portfolio: [tqtuan1201.github.io/portfolio](https://tqtuan1201.github.io/portfolio/)
- 👥 Meet the Team: [Our Team](https://tqtuan1201.github.io/posts/job/cv/ourteam/)

We build high-quality apps. [Get in touch](https://tqtuan1201.github.io/) if you need help with a project.

## License

TTBaseUIKit is available under the **MIT License**. See the [LICENSE](LICENSE) file for details.

```
MIT License — Copyright (c) 2019 Quang Tuan
```
