//
//  DebugBridgeStatusView.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  In-app status of the bridge (7-DESIGN-AUDIT.md §3.5, option board 3 · A, AC-30):
//  an inset grouped list — Status chip (+ Port / Path · Mac rows), Paired Macs (swipe to
//  Unpair, "this Mac" on the live one), Scan QR, Stop. Reads `TTDebugBridge.states`
//  (AsyncStream); no NotificationCenter.
//
//  What to show is computed by `DebugBridgeStatusModel` (pure, unit-tested); the view only
//  lays it out. Motion: the chip crossfades in 0.15 s; rows slide in only without Reduce
//  Motion. VoiceOver hears "Live" / the failure when they happen.
//

#if canImport(UIKit) && canImport(SwiftUI) && !os(watchOS)
import SwiftUI
import UIKit

// MARK: - Model

/// Everything the status screen shows for one bridge state. Pure.
struct DebugBridgeStatusModel: Equatable {
    enum Tone: Equatable { case off, waiting, live, paused, error }
    enum Action: Equatable { case start, retry }

    struct Row: Equatable {
        var label: String
        var value: String
        /// Port numbers in SF Mono; the path as a small badge.
        var style: Style = .plain
        enum Style: Equatable { case plain, mono, badge }
    }

    struct PairedRow: Equatable, Identifiable {
        var id: UUID
        var name: String
        /// "✓ this Mac" when it is the live peer, else "3 days ago".
        var detail: String
        var isLive: Bool
    }

    var chip: String
    var tone: Tone
    var rows: [Row]
    var footer: String?
    var action: Action?
    var canStop: Bool
    /// Said by VoiceOver when this state arrives (`nil` = stay quiet).
    var announcement: String?

    init(state: TTDebugBridge.State) {
        switch state {
        case .idle:
            self.init(chip: "Off", tone: .off, rows: [],
                      footer: "The bridge is not running. Start it here or call TTDebugBridge.start().",
                      action: .start, canStop: false, announcement: nil)
        case .listening(let port):
            self.init(chip: "Waiting for Mac", tone: .waiting,
                      rows: [Row(label: "Port", value: String(port), style: .mono)],
                      footer: "Open TTBDebugPlus on your Mac. USB and Simulator connect on their own.",
                      action: nil, canStop: true, announcement: nil)
        case .live(let peer):
            self.init(chip: "Live", tone: .live,
                      rows: [Row(label: "Path", value: peer.path.displayName, style: .badge),
                             Row(label: "Mac", value: peer.macName)],
                      footer: nil, action: nil, canStop: true,
                      announcement: "Live with \(peer.macName) over \(peer.path.displayName)")
        case .suspended:
            self.init(chip: "In background", tone: .paused, rows: [],
                      footer: "Paused while the app is in the background. Reconnects when you open it.",
                      action: nil, canStop: true, announcement: nil)
        case .failed(.noFreePort(let range)):
            self.init(chip: "No free port", tone: .error, rows: [],
                      footer: "Ports \(range.lowerBound)–\(range.upperBound) are all in use. Close other debug apps and retry.",
                      action: .retry, canStop: true, announcement: "Debug bridge: no free port")
        }
    }

    private init(chip: String, tone: Tone, rows: [Row], footer: String?, action: Action?,
                 canStop: Bool, announcement: String?) {
        self.chip = chip
        self.tone = tone
        self.rows = rows
        self.footer = footer
        self.action = action
        self.canStop = canStop
        self.announcement = announcement
    }

    /// Paired Macs, newest first; the live one says so.
    static func pairedRows(_ macs: [TTDebugBridge.PairedMac], state: TTDebugBridge.State,
                           now: Date = Date()) -> [PairedRow] {
        let liveId: UUID? = { if case .live(let peer) = state { return peer.macId } else { return nil } }()
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return macs.sorted { $0.pairedAt.compare($1.pairedAt) == .orderedDescending }.map { mac in
            let isLive = mac.macId == liveId
            return PairedRow(id: mac.macId, name: mac.macName,
                             detail: isLive ? "✓ this Mac" : formatter.localizedString(for: mac.pairedAt, relativeTo: now),
                             isLive: isLive)
        }
    }

    // MARK: Pairing (shared with LogViewHelper's quick scan)

    struct PairOutcome: Equatable {
        var success: Bool
        var title: String
        var message: String
    }

    static func pairOutcome(for code: String, pair: (String) throws -> TTDebugBridge.PairedMac = TTDebugBridge.pair(fromQR:)) -> PairOutcome {
        do {
            let mac = try pair(code)
            return PairOutcome(success: true, title: "Paired",
                               message: "This device now trusts \(mac.macName) over Wi-Fi and relay.")
        } catch {
            return PairOutcome(success: false, title: "Pairing failed", message: message(for: error))
        }
    }

    static func message(for error: Error) -> String {
        switch error as? TTDebugBridge.PairError {
        case .expired?: return "This code has expired. Open a new one on the Mac."
        case .unsupportedVersion?: return "The Mac app is newer than this SDK. Update TTBaseUIKit."
        default: return "This is not a TTBDebugPlus pairing code."
        }
    }
}

extension TTDebugBridge.Path {
    var displayName: String {
        switch self {
        case .usb: return "USB"
        case .simulator: return "Simulator"
        case .lan: return "Wi-Fi"
        case .relay: return "Relay"
        }
    }
}

// MARK: - View

public struct DebugBridgeStatusView: View {
    @State private var state: TTDebugBridge.State = TTDebugBridge.state
    @State private var paired: [TTDebugBridge.PairedMac] = TTDebugBridge.pairedMacs
    @State private var showScanner = false
    @State private var notice: DebugBridgeStatusModel.PairOutcome?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public var body: some View {
        let model = DebugBridgeStatusModel(state: state)
        let rows = DebugBridgeStatusModel.pairedRows(paired, state: state)
        list {
            Section {
                HStack {
                    Text("Status")
                    Spacer()
                    StatusChip(title: model.chip, tone: model.tone, reduceMotion: reduceMotion)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Status")
                .accessibilityValue(model.chip)
                ForEach(model.rows, id: \.label) { row in
                    HStack {
                        Text(row.label)
                        Spacer()
                        value(row)
                    }
                    .accessibilityElement(children: .combine)
                }
            } footer: {
                if let footer = model.footer { Text(footer) }
            }

            if let action = model.action {
                Section {
                    Button(action == .start ? "Start bridge" : "Retry") { TTDebugBridge.restart() }
                }
            }

            Section {
                if rows.isEmpty {
                    Text("No paired Mac. USB and Simulator work without pairing.")
                        .foregroundStyle(.secondary)
                }
                ForEach(rows) { row in
                    pairedRow(row)
                }
            } header: {
                Text("Paired Macs")
            } footer: {
                Text(rows.isEmpty ? "Wi-Fi and relay need a QR from TTBDebugPlus → Pair with QR."
                                  : "Swipe left to unpair.")
            }

            #if DEBUG && canImport(AVFoundation) && !os(tvOS)
            Section {
                Button("Scan QR to pair over Wi-Fi…") { showScanner = true }
            }
            #endif

            if model.canStop {
                Section {
                    Button("Stop bridge", role: .destructive) { TTDebugBridge.stop() }
                } footer: {
                    Text("Disconnects every Mac until you start the bridge again.")
                }
            }
        }
        .navigationTitle("Debug Bridge")
        .task {
            for await next in TTDebugBridge.states { receive(next) }
        }
        #if DEBUG && canImport(AVFoundation) && !os(tvOS)
        .fullScreenCover(isPresented: $showScanner) {
            QRScannerView { code in
                notice = DebugBridgeStatusModel.pairOutcome(for: code)
                paired = TTDebugBridge.pairedMacs
            }
        }
        #endif
        .alert(notice?.title ?? "", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(notice?.message ?? "")
        }
    }

    // MARK: Parts

    @ViewBuilder
    private func list<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        #if os(iOS)
        List(content: content).listStyle(.insetGrouped)
        #else
        List(content: content)
        #endif
    }

    @ViewBuilder
    private func value(_ row: DebugBridgeStatusModel.Row) -> some View {
        switch row.style {
        case .plain:
            Text(row.value).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        case .mono:
            Text(row.value).font(.body.monospacedDigit()).foregroundStyle(.secondary)
        case .badge:
            Text(row.value)
                .font(.caption.weight(.semibold).monospaced())
                .foregroundStyle(.purple)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
        }
    }

    @ViewBuilder
    private func pairedRow(_ row: DebugBridgeStatusModel.PairedRow) -> some View {
        let content = HStack {
            Text(row.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(row.detail).foregroundStyle(row.isLive ? Color.green : .secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Unpair") { unpair(row.id) }
        #if os(tvOS)
        content.contextMenu { Button("Unpair", role: .destructive) { unpair(row.id) } }
        #else
        content.swipeActions(edge: .trailing) {
            Button("Unpair", role: .destructive) { unpair(row.id) }
        }
        #endif
    }

    // MARK: Actions

    private func receive(_ next: TTDebugBridge.State) {
        let changed = { state = next; paired = TTDebugBridge.pairedMacs }
        if reduceMotion { changed() } else { withAnimation(.easeInOut(duration: 0.15), changed) }
        if let text = DebugBridgeStatusModel(state: next).announcement {
            UIAccessibility.post(notification: .announcement, argument: text)
        }
    }

    private func unpair(_ macId: UUID) {
        TTDebugBridge.unpair(macId: macId)
        paired = TTDebugBridge.pairedMacs
    }
}

/// Capsule with icon + text (never colour alone). Crossfades in 0.15 s on change.
private struct StatusChip: View {
    let title: String
    let tone: DebugBridgeStatusModel.Tone
    let reduceMotion: Bool

    var body: some View {
        HStack(spacing: 5) {
            icon
            Text(title).font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(color.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.25)))
        .id(title)
        .transition(.opacity)
        .animation(.easeInOut(duration: 0.15), value: title)
    }

    @ViewBuilder private var icon: some View {
        switch tone {
        case .waiting where !reduceMotion: ProgressView().tint(color).scaleEffect(0.7).frame(width: 12, height: 12)
        case .waiting: Image(systemName: "circle.dashed")
        case .live: Image(systemName: "circle.fill").font(.system(size: 8))
        case .error: Image(systemName: "xmark")
        case .paused: Image(systemName: "moon.zzz")
        case .off: Image(systemName: "pause.circle")
        }
    }

    private var color: Color {
        switch tone {
        case .off: return .secondary
        case .waiting: return .blue
        case .live: return .green
        case .paused: return .indigo
        case .error: return .red
        }
    }
}

// MARK: - UIKit host

/// Hosts `DebugBridgeStatusView` for UIKit callers (LogViewHelper). Push it, or wrap it in a
/// `UINavigationController` and present it — a Close button appears when presented.
public final class DebugBridgeViewController: UIHostingController<DebugBridgeStatusView> {
    public init() {
        super.init(rootView: DebugBridgeStatusView())
        title = "Debug Bridge"
    }

    @available(*, unavailable)
    @MainActor required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        if navigationController?.viewControllers.first === self, navigationController?.presentingViewController != nil {
            navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
                self?.dismiss(animated: true)
            })
        }
    }
}
#endif
