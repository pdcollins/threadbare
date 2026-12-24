import SwiftUI
import UIKit

extension EnvironmentValues {
    /// `true` strictly on standard non-Duo iPhones in compact width (`horizontalSizeClass == .compact`
    /// with no system vertical side rail via `UITraitCollection.verticalBarEdge`).
    /// Always `false` on iPhone Duo (both folded with vertical bar and unfolded regular split view) and iPad.
    @Entry var isStandardCompactPhone: Bool = false
}

/// Zero-size UIKit trait observer that detects whether the current device/context places a system
/// vertical side bar (`UIVerticalBarEdge` on iOS 27.1+ hardware like iPhone Duo) without affecting layout.
struct VerticalBarEdgeObserver: UIViewRepresentable {
    @Binding var hasVerticalBar: Bool

    static func initialHasVerticalBar() -> Bool {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            if let active = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first {
                return active.traitCollection.verticalBarEdge != .unspecified
            }
        }
        #endif
        return false
    }

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onChange = { detected in
            DispatchQueue.main.async {
                if hasVerticalBar != detected {
                    hasVerticalBar = detected
                }
            }
        }
        return view
    }

    func updateUIView(_ uiView: ObserverView, context: Context) {
        uiView.onChange = { detected in
            DispatchQueue.main.async {
                if hasVerticalBar != detected {
                    hasVerticalBar = detected
                }
            }
        }
        uiView.reportCurrentEdge()
    }

    final class ObserverView: UIView {
        var onChange: ((Bool) -> Void)?
        private var traitRegistration: (any UITraitChangeRegistration)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            #if compiler(>=6.4)
            if #available(iOS 27.1, *) {
                traitRegistration = registerForTraitChanges(
                    UITraitCollection.systemTraitsAffectingVerticalBarEdge
                ) { (self: ObserverView, _) in
                    self.reportCurrentEdge()
                }
            }
            #endif
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportCurrentEdge()
        }

        func reportCurrentEdge() {
            guard window != nil else { return }
            #if compiler(>=6.4)
            if #available(iOS 27.1, *) {
                onChange?(traitCollection.verticalBarEdge != .unspecified)
                return
            }
            #endif
            onChange?(false)
        }
    }
}
