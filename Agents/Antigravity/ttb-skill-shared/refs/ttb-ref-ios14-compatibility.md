---
name: "ttb-ref-ios14-compatibility"
description: "Strict iOS 15+ compatibility guide for TTBaseUIKit apps: SwiftUI and UIKit APIs (iOS 16+/17+) to avoid, replacements, and verification commands."
version: "2.0.0"
---

# ttb-ref-ios14-compatibility — iOS 15+ Compatibility Guide

Strict iOS 15+ compatibility requirements for TTBaseUIKit apps (TTBaseUIKit 3.0 minimum: iOS 15 / tvOS 15 / macOS 12). iOS 15 APIs are allowed; iOS 16+/17+ APIs require `@available`.

> The file name keeps the historical `ios14` suffix for link stability.

## SwiftUI Compatibility

### Navigation

| ❌ Do Not Use | ✅ Use Instead (iOS 15+) |
|---|---|
| `NavigationStack { }` (iOS 16+) | `SUIBaseView(backType:title:type:isHiddenTabbar:backAction:)` |
| `NavigationLink(value:)` (iOS 16+) | `TTBaseNavigationLink(destination:label:isAnimation:)` |
| `navigationDestination(for:)` (iOS 16+) | `TTBaseNavigationLink` with closure-based destination |
| `.topBarLeading` (iOS 17+) | `.navigationBarLeading` (iOS 13+) |
| `.topBarTrailing` (iOS 17+) | `.navigationBarTrailing` (iOS 13+) |

### Text & Fonts

| ❌ Do Not Use | ✅ Use Instead (iOS 15+) |
|---|---|
| `.fontWeight(.semibold)` on non-`Text` views (iOS 16+) | `.font(.system(size:weight:))` |
| `.font(.title.bold())` (iOS 16+) | `.font(.system(size:weight: .bold))` |
| `.font(.system(.body, design: .rounded))` (iOS 16+) | `.font(.system(size:))` |

### Modifiers

| ❌ Do Not Use | ✅ Use Instead (iOS 15+) |
|---|---|
| `.backgroundStyle()` (iOS 16+) | `.background()` |
| `.clipShape(.rect(cornerRadius:))` (iOS 16+) | `.clipShape(RoundedRectangle(cornerRadius:))` |
| `.contentShape(.rect)` (iOS 17+) | `.contentShape(Rectangle())` |
| `.scrollIndicators(.hidden)` (iOS 16+) | `ScrollView(showsIndicators: false)` |

### Layout

| ❌ Do Not Use | ✅ Use Instead (iOS 15+) |
|---|---|
| `.layoutPriority(Double)` | Available since iOS 13; safe on the iOS 15 minimum, no fallback needed |
| `.containerRelativeFrame()` (iOS 17+) | `GeometryReader` or `.frame()` |
| `.grid(columnAlignment:)` (iOS 16+) | `LazyVGrid` or custom layout |
| `.layout` (iOS 16+) | VStack/HStack |

### Animation & Transitions

| ❌ Do Not Use | ✅ Use Instead (iOS 15+) |
|---|---|
| `.contentTransition()` (iOS 16+) | `.animation(.default, value:)` |
| `.sensoryFeedback()` (iOS 17+) | `UIImpactFeedbackGenerator` |
| `.animation(.interactiveSpring())` (iOS 17+) | `.animation(.spring())` |
| `.transition(.asymmetric(...))` (iOS 16+) | `.transition(.scale)` |

### Lifecycle

| ❌ Do Not Use | ✅ Use Instead (iOS 15+) |
|---|---|
| `.onChange(of:)` (0-param / 2-param, iOS 17+) | `.onChange(of:perform:)` / `.onChange(of:) { newValue in }` |
| `.taskBarItem()` (iOS 17+) | Not available |

### Data & State

| ❌ Do Not Use | ✅ Use Instead (iOS 15+) |
|---|---|
| `@Observable` (iOS 17+) | `ObservableObject` + `@Published` |
| `@Bindable` (iOS 17+) | `@StateObject` / `@ObservedObject` |

### Previews

| ❌ Do Not Use | ✅ Use Instead (iOS 15+) |
|---|---|
| `#Preview { }` (iOS 17+) | `PreviewProvider` protocol |
| `#Preview("Name") { }` (iOS 17+) | `static var previews: some View` |

### Overlays & Sheets

| ❌ Do Not Use | ✅ Use Instead (iOS 15+) |
|---|---|
| `.presentationDetents()` (iOS 16+) | `.sheet(isPresented:)` / `.sheet(item:)` or `presentDef` via TTBaseUIKit |

## UIKit Compatibility

### Views

| ❌ Do Not Use | ✅ Use Instead (iOS 15+) |
|---|---|
| `UIContentUnavailableConfiguration` (iOS 17+) | Custom empty-state view built with TTBaseUIKit |

## Verification Commands

```bash
# Check for iOS 16+ APIs in generated code
grep -rn "NavigationStack" Sources/
grep -rn "#Preview" Sources/
grep -rn "\.clipShape(.rect" Sources/
grep -rn "\.scrollIndicators" Sources/
grep -rn "@Observable" Sources/

# Check for iOS 17+ APIs
grep -rn "#Preview {" Sources/
grep -rn "sensoryFeedback" Sources/
```

## Quick Check

Before shipping any feature:
1. Search generated code for iOS 16+/17+ patterns above
2. Build on iOS 15 simulator to catch runtime issues
3. Use Availability checks where iOS 16+ is truly necessary

---

**Version**: 2.0.0 | **Date**: 2026-05-19
**Changelog**: v2.0.0 — Version bump to align with shared resources v2.0.0.
