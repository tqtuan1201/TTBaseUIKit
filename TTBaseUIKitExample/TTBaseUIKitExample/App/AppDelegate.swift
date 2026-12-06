//
//  AppDelegate.swift
//  TTBaseUIKitExample
//
//  Created by Truong Quang Tuan on 4/6/19.
//  Copyright © 2019 Truong Quang Tuan. All rights reserved.
//

import UIKit
import TTBaseUIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        
        
        // Default Language
        TTLanguageManager.shared.defaultLanguage = .en
        
        // The design system, the window and AppCoordinator start in SceneDelegate: SizeConfig
        // reads the status-bar height, which exists only once a window scene is connected.
        
        #if DEBUG
        // TTBDebugPlus bridge — USB and Simulator need no config and no Info.plist keys.
        // Menu: "SCAN QR CODE" pairs a Mac for Wi-Fi/relay · "DEBUG BRIDGE" shows the status.
        TTDebugBridge.start()
        SoakTicker.startIfRequested()
        #endif
        
        return true
    }

    // MARK: - Configure TTBaseUIKit Design System
    /// Runs once, from the first scene, after its window exists.
    private static var isConfigured = false
    static func configureDesignSystem() {
        guard !isConfigured else { return }
        isConfigured = true
        let view = ViewConfig()
        view.viewBgNavColor = UIColor.getColorFromHex(netHex: 0x4DA0DC)
        view.viewBgLoadingColor = UIColor.red
        view.buttonBgDef = UIColor.getColorFromHex(netHex: 0x4DA0DC)
        view.buttonBgWar = UIColor.getColorFromHex(netHex: 0xC41F53)
        view.buttonBgDis = UIColor.gray.withAlphaComponent(0.4)
        view.labelBgDef = UIColor.getColorFromHex(netHex: 0x4DA0DC)
        view.labelBgWar = UIColor.getColorFromHex(netHex: 0xC41F53)
        view.lineDefColor = UIColor.getColorFromHex(netHex: 0xEDEDED)
        view.lineActiveColor = UIColor.getColorFromHex(netHex: 0x1F47D6)
        view.iconRightTextFieldColor = XView.buttonBgWar
        view.viewBgCellColor = UIColor.white
        view.textWarringColor = UIColor.getColorFromHex(netHex: 0xEF4C23)

        let fontConfig = FontConfig()
        if Device.size() <= .screen5_8Inch {
            fontConfig.HEADER_SUPER_H = 24; fontConfig.HEADER_H = 18
            fontConfig.TITLE_H = 14; fontConfig.SUB_TITLE_H = 12; fontConfig.SUB_SUB_TITLE_H = 10
        } else {
            fontConfig.HEADER_SUPER_H = 24; fontConfig.HEADER_H = 18
            fontConfig.TITLE_H = 16; fontConfig.SUB_TITLE_H = 14; fontConfig.SUB_SUB_TITLE_H = 12
        }
      
        let sizeConfig = SizeConfig()
        sizeConfig.W_BUTTON = 147.0; sizeConfig.H_TEXTFIELD = 50.0
        sizeConfig.H_BUTTON = 50.0; sizeConfig.H_SEARCH_BAR = 46.0
        sizeConfig.CORNER_RADIUS = 8.0; sizeConfig.CORNER_BUTTON = 8.0; sizeConfig.H_SMALL_ICON = 26.0
        
        let styleConfig = StyleConfig()
        styleConfig.dismissKeyboardType = .TEXT
        
        let paramsConfig = ParamConfig()
        paramsConfig.forceUpdateNewVersion = false
        
        TTBaseUIKitConfig.withDefaultConfig(withFontConfig: fontConfig, frameSize: sizeConfig, view: view, style: styleConfig, params: paramsConfig)?.start(withViewLog: true)
    }

    // MARK: - Scene lifecycle
    // iOS 27 traps apps that do not adopt the scene lifecycle. Info.plist has no
    // UIApplicationSceneManifest, so the scene delegate is chosen here in code.
    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }
}

// MARK: - SceneDelegate

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?
    private var appCoordinator: AppCoordinator?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        self.window = window
        AppDelegate.configureDesignSystem()
        let coordinator = AppCoordinator(window: window)
        self.appCoordinator = coordinator
        coordinator.start()
    }
}

#if DEBUG
/// Headless soak driver for the real-device run (5-TEST_PLAN F1): launched with
/// `TTB_SOAK_TICK=1` it logs a numbered line 10 times a second, so the Mac can count drops
/// and duplicates by number, and blocks the main thread for 2 s every 5 minutes (PRD G1).
/// The running total goes to the system log as `TTBSOAK sent=<n>` for idevicesyslog.
private enum SoakTicker {
    private static var timer: DispatchSourceTimer?
    private static let queue = DispatchQueue(label: "TTBaseUIKitExample.soakTicker", qos: .utility)

    private static var floodTimer: DispatchSourceTimer?

    static func startIfRequested() {
        let env = ProcessInfo.processInfo.environment
        // F3 (AC-18): `TTB_SOAK_FLOOD=<delay s>` logs "soak flood #n" 1,000 times a second for 60 s.
        if let delay = env["TTB_SOAK_FLOOD"].flatMap(Double.init) { startFlood(after: delay) }
        // F3 (AC-17): `TTB_SOAK_HUGE=<delay s>` sends one API record with a 50 MB response body.
        if let delay = env["TTB_SOAK_HUGE"].flatMap(Double.init) {
            queue.asyncAfter(deadline: .now() + delay) {
                let body = Data(repeating: 0x41, count: 50 * 1_024 * 1_024)
                NSLog("TTBSOAK huge body start")
                TTDebugBridge.logAPI(.init(method: "GET", url: "https://example.com/soak/50mb",
                                           requestHeaders: ["Accept": "*/*"], status: 200,
                                           responseHeaders: ["Content-Type": "application/octet-stream"],
                                           responseBody: body, duration: 0.5))
                NSLog("TTBSOAK huge body sent")
            }
        }
        guard env["TTB_SOAK_TICK"] == "1", timer == nil else { return }
        var sent = 0
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: .milliseconds(100), leeway: .milliseconds(10))
        t.setEventHandler {
            sent += 1
            TTDebugBridge.log("soak tick #\(sent)", level: .info, subsystem: "Soak", category: "tick")
            if sent % 100 == 0 { NSLog("TTBSOAK sent=%d", sent) }
            if sent % 3_000 == 0 {
                NSLog("TTBSOAK freeze main 2s at sent=%d", sent)
                DispatchQueue.main.async { Thread.sleep(forTimeInterval: 2) }
            }
        }
        timer = t
        t.resume()
        // A 30-minute run must not hit Auto-Lock (a locked phone suspends the app).
        DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = true }
        NSLog("TTBSOAK ticker started")
    }

    private static func startFlood(after delay: Double) {
        guard floodTimer == nil else { return }
        var sent = 0
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "TTBaseUIKitExample.soakFlood", qos: .utility))
        t.schedule(deadline: .now() + delay, repeating: .milliseconds(10), leeway: .milliseconds(1))
        t.setEventHandler {
            for _ in 0 ..< 10 where sent < 60_000 {
                sent += 1
                TTDebugBridge.log("soak flood #\(sent)", level: .debug, subsystem: "Soak", category: "flood")
            }
            if sent % 10_000 == 0 { NSLog("TTBSOAK flood sent=%d", sent) }
            if sent >= 60_000 { floodTimer?.cancel(); floodTimer = nil; NSLog("TTBSOAK flood done") }
        }
        floodTimer = t
        t.resume()
        NSLog("TTBSOAK flood scheduled in %.0fs", delay)
    }
}
#endif
