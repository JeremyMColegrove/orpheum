#if os(tvOS)
import SwiftUI
import UIKit

/// Apple TV: a click (the remote's Select) on the tab bar. On Apple TV moving focus onto a tab
/// selects it, so a click is always on the tab that's showing, and SwiftUI's tab view doesn't
/// report it. The shell uses it to return the tab to its first page, as choosing the tab that's
/// showing again does on the other devices.
///
/// It watches Select on the whole window and asks, as the press goes down, whether focus is in the
/// tab bar (looking up the tab view's `UITabBar` to listen on didn't find it, so
/// clicking Home on a pushed page did nothing). It never claims the press: the tab bar and the page
/// handle it as usual.
struct TabBarClickObserver: UIViewRepresentable {
    let onClick: () -> Void

    func makeUIView(context: Context) -> ObserverView {
        ObserverView()
    }

    func updateUIView(_ view: ObserverView, context: Context) {
        view.onClick = onClick
    }

    final class ObserverView: UIView {
        var onClick: () -> Void = {}
        private weak var host: UIWindow?
        private var recognizer: SelectWatcher?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard let window else { return }
            let watcher = SelectWatcher { [weak self, weak window] in
                guard let window, Self.focusIsInTabBar(of: window) else { return }
                self?.onClick()
            }
            window.addGestureRecognizer(watcher)
            host = window
            recognizer = watcher
        }

        private func detach() {
            if let recognizer { host?.removeGestureRecognizer(recognizer) }
            recognizer = nil
            host = nil
        }

        /// The focused item, or one of its focus parents, is the tab bar.
        ///
        /// Only views count: every page is inside the tab view's `UITabBarController`, so reaching
        /// it (or any controller) before a tab bar view means focus is on the page
        /// (matching the controller by name sent a series' season tabs and a page's menus back to
        /// the first page).
        private static func focusIsInTabBar(of window: UIWindow) -> Bool {
            var environment: UIFocusEnvironment? = window.windowScene?.focusSystem?.focusedItem
            while let current = environment {
                if current is UITabBarController || current is UIWindow { return false }
                if current is UITabBar { return true }
                // The system's tab bar on tvOS 18+ may be a private view, not a `UITabBar`.
                if current is UIView {
                    let name = String(describing: type(of: current))
                    if name.contains("TabBar"),
                       !["Hosting", "Controller", "Container", "Transition"].contains(where: name.contains) {
                        return true
                    }
                }
                environment = current.parentFocusEnvironment
            }
            return false
        }
    }

    /// Sees Select go down and reports it, then fails, so it never takes the press from anything.
    final class SelectWatcher: UIGestureRecognizer {
        private let onSelect: () -> Void

        init(onSelect: @escaping () -> Void) {
            self.onSelect = onSelect
            super.init(target: nil, action: nil)
            allowedPressTypes = [NSNumber(value: UIPress.PressType.select.rawValue)]
            allowedTouchTypes = []
            cancelsTouchesInView = false
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) {
            if presses.contains(where: { $0.type == .select }) { onSelect() }
            state = .failed
        }

        override func shouldBeRequiredToFail(by other: UIGestureRecognizer) -> Bool { false }
        override func shouldRequireFailure(of other: UIGestureRecognizer) -> Bool { false }
    }
}
#endif
