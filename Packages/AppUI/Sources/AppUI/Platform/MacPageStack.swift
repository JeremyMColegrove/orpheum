#if os(macOS)
import AppKit
import SwiftUI

/// Mac: a tab's pages in AppKit's page controller, so the trackpad's "Swipe between pages" slides
/// the page away to the one underneath, as in Safari. SwiftUI's
/// `NavigationStack` has no swipe on the Mac. Pushing and popping go through `path`, as with a
/// navigation stack: the toolbar's back button (⌘[) pops, and a finished swipe trims the path.
/// Each page keeps its own hosting controller while it's on the stack, so its state and scroll
/// position are still there when you come back to it.
struct MacPageStack: NSViewControllerRepresentable {
    @Binding var path: [Route]
    let root: () -> AnyView
    let destination: (Route) -> AnyView

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSViewController(context: Context) -> NSPageController {
        let controller = FillingPageController()
        controller.view = NSView()
        controller.view.autoresizesSubviews = true
        controller.transitionStyle = .stackHistory
        controller.delegate = context.coordinator
        context.coordinator.stack = self
        context.coordinator.environment = context.environment
        let ids = context.coordinator.register(path)
        context.coordinator.ids = ids
        controller.arrangedObjects = ids
        controller.selectedIndex = ids.count - 1
        return controller
    }

    func updateNSViewController(_ controller: NSPageController, context: Context) {
        let coordinator = context.coordinator
        coordinator.stack = self
        coordinator.environment = context.environment
        coordinator.refresh()
        coordinator.reconcile(controller)
    }

    /// Keeps the page on screen the size of the window's content as it resizes.
    final class FillingPageController: NSPageController {
        override func viewDidLayout() {
            super.viewDidLayout()
            selectedViewController?.view.frame = view.bounds
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSPageControllerDelegate {
        var stack: MacPageStack?
        var environment = EnvironmentValues()
        /// The pages the controller is showing, root first.
        var ids: [String] = []
        private var routes: [String: Route] = [:]
        private var pages: [String: NSHostingController<AnyView>] = [:]
        /// A swipe or an animated push/pop is under way; the path catches up when it ends.
        private var isMoving = false

        private static let rootID = "root"

        /// Page identities for a path: a route at a given depth (the same title pushed twice is two pages).
        func register(_ path: [Route]) -> [String] {
            var ids = [Self.rootID]
            for (index, route) in path.enumerated() {
                let id = "\(index)|\(route)"
                routes[id] = route
                ids.append(id)
            }
            return ids
        }

        private func content(_ id: String) -> AnyView {
            guard let stack else { return AnyView(EmptyView()) }
            let page = id == Self.rootID ? stack.root() : routes[id].map(stack.destination) ?? AnyView(EmptyView())
            return AnyView(page.environment(\.self, environment))
        }

        /// The shell changed: every live page gets its latest content (bindings, environment).
        func refresh() {
            for (id, page) in pages { page.rootView = content(id) }
        }

        /// Brings the controller to the path: animated for one push or pop, at once otherwise.
        func reconcile(_ controller: NSPageController) {
            guard let stack, !isMoving else { return }
            let target = register(stack.path)
            guard target != ids else { return }
            let old = ids
            let animated = !environment.accessibilityReduceMotion
            if target.count > old.count, Array(target.prefix(old.count)) == old, animated {
                ids = target
                controller.arrangedObjects = target
                controller.selectedIndex = old.count - 1
                move(controller, to: target.count - 1) {}
            } else if target.count < old.count, Array(old.prefix(target.count)) == target, animated {
                move(controller, to: target.count - 1) { [weak self] in self?.trim(controller, to: target) }
            } else {
                trim(controller, to: target)
            }
        }

        private func move(_ controller: NSPageController, to index: Int, then finish: @escaping @MainActor () -> Void) {
            isMoving = true
            NSAnimationContext.runAnimationGroup { _ in
                controller.animator().selectedIndex = index
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    controller.completeTransition()
                    finish()
                    self?.isMoving = false
                    // The path may have moved on during the animation.
                    self?.reconcile(controller)
                }
            }
        }

        /// Shows `kept` (its last page selected) and lets go of every other page.
        private func trim(_ controller: NSPageController, to kept: [String]) {
            ids = kept
            controller.arrangedObjects = kept
            controller.selectedIndex = kept.count - 1
            let live = Set(kept)
            pages = pages.filter { live.contains($0.key) }
            routes = routes.filter { live.contains($0.key) }
        }

        // MARK: NSPageControllerDelegate

        func pageController(_ controller: NSPageController, identifierFor object: Any) -> NSPageController.ObjectIdentifier {
            object as? String ?? Self.rootID
        }

        func pageController(_ controller: NSPageController,
                            viewControllerForIdentifier identifier: NSPageController.ObjectIdentifier) -> NSViewController {
            if let page = pages[identifier] { return page }
            let page = NSHostingController(rootView: content(identifier))
            page.sizingOptions = []
            // The page fills the controller (it starts at zero size and would stay there).
            page.view.frame = controller.view.bounds
            page.view.autoresizingMask = [.width, .height]
            pages[identifier] = page
            return page
        }

        func pageControllerWillStartLiveTransition(_ controller: NSPageController) {
            isMoving = true
        }

        func pageControllerDidEndLiveTransition(_ controller: NSPageController) {
            controller.completeTransition()
            isMoving = false
            let kept = Array(ids.prefix(controller.selectedIndex + 1))
            guard kept.count < ids.count else { return }
            // Swiped back: the pages ahead are gone (no swiping forward again, as with Back).
            trim(controller, to: kept)
            stack?.path = Array(stack?.path.prefix(kept.count - 1) ?? [])
        }
    }
}
#endif
