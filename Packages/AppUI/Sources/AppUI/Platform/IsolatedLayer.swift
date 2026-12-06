import DesignSystem
import SwiftUI

/// A view drawn in a SwiftUI host of its own, for what changes with playback time (the timeline,
/// the clock, the chapter line, subtitles).
///
/// The rule it serves: nothing that changes on its own several times a second shares a view tree
/// with interactive system controls. SwiftUI re-syncs every system menu in a tree whenever that
/// tree updates, even menus that didn't change; an open menu holding a button (Subtitles' "Subtitle
/// Timing…", Audio's "Audio Delay…") was rebuilt by every clock tick and flickered while playing
///. In a host of its own, the content redraws as often as it likes and the tree
/// around it, controls and menus, never hears of it.
///
/// It takes the size its content asks for when the layout around it is worked out, and keeps it:
/// content that changes size on its own must have a fixed size (a frame, a fixed line). The
/// environment doesn't cross into the host: what the content needs is handed over (`metrics`,
/// the colour scheme); anything else (a font, a foreground style) goes inside `content`.
///
/// The other way round, with a `key`: the layer is fenced off from the tree around it too. Its
/// content is handed over again only when the key (or the metrics or colour scheme) changes; every
/// other update of the tree around it leaves it alone, and the content follows the models it reads
/// by itself. For a panel of system controls over a player whose screen updates many times while
/// a title loads (the Info panel). Whatever the content captures must stay current
/// without being handed over again: models, and closures over the screen's `@State`.
struct IsolatedLayer<Content: View>: View {
    let content: Content
    let key: AnyHashable?

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
        key = nil
    }

    init(key: some Hashable, @ViewBuilder content: () -> Content) {
        self.content = content()
        self.key = AnyHashable(key)
    }

    @Environment(\.metrics) private var metrics
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        IsolatedHost(root: AnyView(content.environment(\.metrics, metrics).environment(\.colorScheme, colorScheme)),
                     key: key.map { IsolatedKey(key: $0, metrics: metrics, colorScheme: colorScheme) })
    }
}

/// What an isolated layer with a key is handed over again for.
private struct IsolatedKey: Equatable {
    let key: AnyHashable
    let metrics: Metrics
    let colorScheme: ColorScheme
}

/// The key the host's content was last handed over with.
private final class IsolatedHostState {
    var key: IsolatedKey?

    /// Whether `next` calls for the content again (always without a key).
    func needsUpdate(_ next: IsolatedKey?) -> Bool {
        defer { key = next }
        return next == nil || next != key
    }
}

#if os(macOS)
private struct IsolatedHost: NSViewControllerRepresentable {
    let root: AnyView
    let key: IsolatedKey?

    func makeCoordinator() -> IsolatedHostState { IsolatedHostState() }

    func makeNSViewController(context: Context) -> NSHostingController<AnyView> {
        context.coordinator.key = key
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        host.safeAreaRegions = []
        return host
    }

    func updateNSViewController(_ host: NSHostingController<AnyView>, context: Context) {
        guard context.coordinator.needsUpdate(key) else { return }
        host.rootView = root
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController host: NSHostingController<AnyView>, context: Context) -> CGSize? {
        host.sizeThatFits(in: proposal.replacingUnspecifiedDimensions(by: CGSize(width: CGFloat.infinity, height: .infinity)))
    }
}
#else
private struct IsolatedHost: UIViewControllerRepresentable {
    let root: AnyView
    let key: IsolatedKey?

    func makeCoordinator() -> IsolatedHostState { IsolatedHostState() }

    func makeUIViewController(context: Context) -> UIHostingController<AnyView> {
        context.coordinator.key = key
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .clear
        host.sizingOptions = []
        host.safeAreaRegions = []
        return host
    }

    func updateUIViewController(_ host: UIHostingController<AnyView>, context: Context) {
        guard context.coordinator.needsUpdate(key) else { return }
        host.rootView = root
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController host: UIHostingController<AnyView>, context: Context) -> CGSize? {
        host.sizeThatFits(in: proposal.replacingUnspecifiedDimensions(by: CGSize(width: CGFloat.infinity, height: .infinity)))
    }
}
#endif
