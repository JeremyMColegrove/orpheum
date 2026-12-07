import AppCore
import SwiftUI

/// Opens a page on the current tab. A `NavigationLink` where the tab is a SwiftUI navigation
/// stack (iPhone, iPad, Apple TV). On the Mac, whose pages live in AppKit's page controller
/// (`MacPageStack`), a button through the shell's `openRoute`. A Mac list row is a button too,
/// drawn as a row (`MacListRowStyle`): a `NavigationLink` in a Mac list selects its row, and
/// nothing deselects it when you come back (it stays blue until a click
/// elsewhere).
struct RouteLink<Label: View>: View {
    let route: Route
    /// A row in a list: on the Mac, the whole row clicks, with a chevron at the end.
    var isRow = false
    @ViewBuilder let label: () -> Label
    #if os(macOS)
    @Environment(\.openRoute) private var openRoute
    #endif

    init(_ route: Route, isRow: Bool = false, @ViewBuilder label: @escaping () -> Label) {
        self.route = route
        self.isRow = isRow
        self.label = label
    }

    var body: some View {
        #if os(macOS)
        if isRow {
            Button { openRoute(route) } label: { label() }
                .buttonStyle(MacListRowStyle())
        } else {
            Button { openRoute(route) } label: { label() }
        }
        #else
        NavigationLink(value: route) { label() }
        #endif
    }
}

#if os(macOS)
/// A Mac list row that opens a page: the label, a chevron at the end, the whole row the target,
/// and the system's selection colour only while it's pressed (nothing stays selected).
private struct MacListRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(configuration.isPressed ? AnyShapeStyle(.white) : AnyShapeStyle(.tertiary))
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .foregroundStyle(configuration.isPressed ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.accentColor)
                .padding(.horizontal, -8)
                .padding(.vertical, -3)
                .opacity(configuration.isPressed ? 1 : 0)
        }
    }
}
#endif

extension RouteLink where Label == Text {
    init(_ title: String, route: Route, isRow: Bool = false) {
        self.init(route, isRow: isRow) { Text(title) }
    }
}

/// Closes the page this is read on (a playlist deleted while open). The Mac's page controller
/// sets it; elsewhere it falls back to the navigation stack's dismiss.
struct ClosePageAction {
    let action: (@MainActor () -> Void)?

    @MainActor func callAsFunction(orElse fallback: () -> Void) {
        if let action { action() } else { fallback() }
    }
}

private struct ClosePageKey: EnvironmentKey {
    static let defaultValue = ClosePageAction(action: nil)
}

extension EnvironmentValues {
    var closePage: ClosePageAction {
        get { self[ClosePageKey.self] }
        set { self[ClosePageKey.self] = newValue }
    }
}
