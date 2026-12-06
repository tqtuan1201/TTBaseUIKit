//
//  PairToast.swift
//  TTBaseUIKit — DebugBridge 3.0
//
//  Short banner shown when a Mac pairs over USB / Simulator (AC-26), so pairing is never
//  silent. No interaction, no permission, gone after ~2.5 s. Does nothing when the app
//  has no key window yet (launch, extension, test host without UI).
//

#if canImport(UIKit) && !os(watchOS)
import UIKit

enum PairToast {
    static let duration: TimeInterval = 2.5

    /// Text of the banner. Kept separate so the wording is easy to change and to test.
    static func message(macName: String) -> String { "Paired with \(macName)" }

    /// Safe from any thread.
    static func show(macName: String) {
        DispatchQueue.main.async { present(message(macName: macName)) }
    }

    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
    }

    private static func present(_ text: String) {
        guard let window = keyWindow() else { return }
        let label = PaddedLabel()
        label.text = text
        label.numberOfLines = 2
        label.textAlignment = .center
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.8)
        label.layer.cornerRadius = 12
        label.layer.masksToBounds = true
        label.alpha = 0
        label.isUserInteractionEnabled = false
        label.accessibilityTraits = .staticText
        label.translatesAutoresizingMaskIntoConstraints = false
        window.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: window.centerXAnchor),
            label.topAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor, constant: 8),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: window.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(lessThanOrEqualTo: window.trailingAnchor, constant: -16),
        ])
        UIAccessibility.post(notification: .announcement, argument: text)
        UIView.animate(withDuration: 0.2) { label.alpha = 1 }
        UIView.animate(withDuration: 0.3, delay: duration, options: [], animations: { label.alpha = 0 }) { _ in
            label.removeFromSuperview()
        }
    }

    private final class PaddedLabel: UILabel {
        private let inset = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)

        override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: inset)) }

        override var intrinsicContentSize: CGSize {
            let s = super.intrinsicContentSize
            return CGSize(width: s.width + inset.left + inset.right, height: s.height + inset.top + inset.bottom)
        }
    }
}
#endif
