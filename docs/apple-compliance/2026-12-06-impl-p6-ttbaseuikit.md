# Apple Compliance Scan — /Volumes/DataStore/S.JOB/J.PROJECT/P.BUILD_LIB/TTBaseUIKit

- Commit: ff4194e
- Stage: impl
- Platforms: ios
- Distribution: app-store
- Catalog edition: 2026-10-16  (verified 2026-11-22)  (assumed distribution ['app-store'] (no profile distribution declared, default: app-store for iOS, mac-app-store for macOS))
- Date: 2026-12-06

**GATE: PASS (exit 0)**

## Counts
- NEEDS-REVIEW: 11
- ADVISORY: 1
- DECIDED(not-applicable): 1

## Capabilities
- account_creation: not detected in code
- account_deletion: not detected in code
- account_login: detected (.#login)
- ai_services: not detected in code
- att: not detected in code
- digital_goods_external_payment: not detected in code
- health: not detected in code
- iap: not detected in code
- kids_category: unknown
- license_key_unlock: not detected in code
- location: not detected in code
- location_always: not detected in code
- login_item: not detected in code
- macos_developer_id: not detected in code
- macos_mas: not detected in code
- privileged_helper: detected (Sources/TTBaseUIKit/Support/Utilities/JailbreakDetector.swift:33)
- push: not detected in code
- regulated_domain: unknown
- restore_purchases: not detected in code
- self_updater: not detected in code
- sign_in_with_apple: not detected in code
- subscriptions: not detected in code
- third_party_login: not detected in code
- tracking_ads: not detected in code
- ugc: detected (TTBaseUIKitExample/TTBaseUIKitExample/Features/DebugBridge/DebugBridgeDemoView.swift:138; TTBaseUIKitExample/TTBaseUIKitExample/Features/DebugBridge/DebugBridgeDemoView.swift:190; TTBaseUIKitExample/TTBaseUIKitExample/Features/DebugBridge/DebugBridgeDemoView.swift:596)
- vpn: not detected in code
- web_wrapper: not detected in code

## Findings
### F-1 · NEEDS-REVIEW · MUST · 1.2 User-generated content: filter, report, block, contact  (Confidence: MEDIUM)
**Evidence:**
- TTBaseUIKitExample/TTBaseUIKitExample/Features/DebugBridge/DebugBridgeDemoView.swift:138
- TTBaseUIKitExample/TTBaseUIKitExample/Features/DebugBridge/DebugBridgeDemoView.swift:190
**Rule:** 1.2 (2026-10-16): apps that let users create, generate, upload, share or otherwise contribute content — including social media, UGC platforms and AI content creation apps — must filter objectionable material, let users report content and block abusive users with timely responses, and publish contact information. Named risks include IP infringement, nonconsensual intimate imagery and bullying. Random/anonymous chat is covered; the developer must remove violating content, and failing to remediate after notice may breach the Developer Code of Conduct. — https://developer.apple.com/app-store/review/guidelines/#1.2
> 1.2 User-Generated Content Apps that enable users to create, generate, upload, share, or otherwise contribute content present particular challenges, including intellectual property infringement, nonconsensual intimate imagery, and anonymous bullying. This includes social media, user-generated conten
**Cause:** 1.2 (2026-10-16): apps that let users create, generate, upload, share or otherwise contribute content — including social media, UGC platforms and AI content creation apps — must filter objectionable material, let users report content and block abusive users with timely responses, and publish contact information. Named risks include IP infringement, nonconsensual intimate imagery and bullying. Random/anonymous chat is covered; the developer must remove violating content, and failing to remediate after notice may breach the Developer Code of Conduct.
**Ask:** Can users create or generate content (including with AI), upload it, or see content other users posted? Is there report, block, filtering and a published contact?
| # | Option | Trade-off |
|---|---|---|
| A | Report + block + keyword/ML filter + moderation queue + contact info | Ongoing moderation cost |
| B | Restrict UGC to private sharing between known contacts | Changes the product; the user's decision |
**Decision:** _(user)_
`fingerprint: 34e2c231a2df`

### F-2 · NEEDS-REVIEW · RISK · profile Capabilities the code cannot show  (Confidence: MEDIUM)
**Evidence:** (capability-level; no single file:line)
**Rule:** Business facts the scanner cannot read from code decide which rules apply.
**Cause:** 1 capability question(s)
**Ask:** Answer in .apple-compliance.json `capabilities` (true/false); until then the rules they gate stay unchecked: extensions: Ships app extensions (keyboard, Safari, widgets, share, …)? (decides extensions)
**Decision:** _(user)_
`fingerprint: 5e6bd83199f8`

### F-3 · ADVISORY · SHOULD · EXPORT Export compliance declared in Info.plist  (Confidence: HIGH)
**Evidence:**
- .#ITSAppUsesNonExemptEncryption missing
**Rule:** Without ITSAppUsesNonExemptEncryption, App Store Connect asks the export-compliance questions on every build and holds it for TestFlight until answered. — https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations
**Cause:** ITSAppUsesNonExemptEncryption not declared
| # | Option | Trade-off |
|---|---|---|
| A | Set ITSAppUsesNonExemptEncryption = NO when only exempt encryption (HTTPS) is used | Must be true |
**Decision:** _(user)_
`fingerprint: c98b54deba0c`

### F-4 · DECIDED(not-applicable) · RISK · ATS App Transport Security disabled globally  (Confidence: HIGH)
**Evidence:**
- Sources/TTBaseUIKit/Info.plist#NSAllowsArbitraryLoads=true
**Rule:** NSAllowsArbitraryLoads disables ATS for all connections; reviewers may ask for a justification. Also a security issue (1.6 data security). — https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity
**Cause:** NSAppTransportSecurity.NSAllowsArbitraryLoads is true
| # | Option | Trade-off |
|---|---|---|
| A | Use per-domain exceptions (NSExceptionDomains) only where needed | List the domains |
| B | Keep, with a written justification | Reviewer judgement |
**Decision:** not-applicable — Sources/TTBaseUIKit/Info.plist is excluded from the package target (Package.swift exclude: ["Info.plist"]) and is not in the podspec resource_bundle, so it never reaches an app bundle; host apps keep their own ATS settings. Decided earlier (AC-C3); recorded here 2026-12-06. (by agent, 2026-12-06)
`fingerprint: a9bd63476659`

## Manual review checklist (9) — NEEDS-REVIEW, apply to every app at this stage
Answer each with evidence in `.apple-compliance.json` `answers` (by key), or leave it open.

- [ ] **5.1.1(iv) Respect a denied permission; offer an alternative** (`permission-fallback`, MUST) — If the user denies each permission, can they still use the rest of the app (no dead end, no forced re-prompt loop)?
- [ ] **5.6.1 Use the system review prompt, not a custom one** (`review-prompt`, MUST) — Does the app show its own 'Rate us' dialog instead of the system prompt?
- [ ] **2.5.14 Consent and visible indicator when recording** (`recording-indicator`, MUST) — Does the app record camera, microphone, screen or input activity, and is there a visible indicator while it does?
- [ ] **4.2.3 Works on its own; disclose large first-launch downloads** (`standalone`, MUST) — Does the app need another app, or download large resources on first launch without asking?
- [ ] **2.5.6 Web browsing uses WebKit** (`webkit`, MUST) — Does the app embed a non-WebKit browser engine?
- [ ] **2.4.4 No forced restarts or unrelated system-setting changes** (`no-restart`, MUST) — Does onboarding ask users to restart or change unrelated system settings?
- [ ] **2.4.1 iPhone apps should run on iPad** (`ipad`, SHOULD) — Is the app usable (not broken) when run on iPad?
- [ ] **2.5.13 Face authentication via LocalAuthentication** (`face-auth`, MUST) — Is any custom face-recognition login implemented?
- [ ] **1.6 Appropriate security for user data** (`data-security`, MUST) — Are credentials/tokens in the Keychain, and all traffic over TLS?

## NOT checked
- URLS-REACHABLE — only runs with --check-urls
- assumed distribution ['app-store'] (no profile distribution declared, default: app-store for iOS, mac-app-store for macOS)
- App Review is performed by people on a running app; this scan reads files.
