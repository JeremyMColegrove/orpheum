import SwiftUI

/// Top tabs on TV and Mac (Home · Movies · TV Shows · Search): pills on one glass bubble, the
/// selected one white. Hovered (Mac) or focused (Apple TV), a tab takes the system's interactive
/// Liquid Glass, like the glass buttons beside it. (Separate glass buttons
/// blended in a container pinch into necks between tabs, so the bubble is one shape.)
/// In a compact window each tab is its icon alone.
public struct PillTabBar<Tab: Hashable>: View {
    public struct Item {
        public let tab: Tab
        public let title: String
        public let systemImage: String?
        /// The icon beside the title in wide layouts (compact always shows the icon alone).
        public let showsImage: Bool

        public init(_ tab: Tab, title: String, systemImage: String? = nil, showsImage: Bool = true) {
            self.tab = tab
            self.title = title
            self.systemImage = systemImage
            self.showsImage = showsImage
        }
    }

    let items: [Item]
    @Binding var selection: Tab
    let focus: FocusState<Tab?>.Binding?
    let minHeight: CGFloat
    @Environment(\.metrics) private var metrics

    /// - Parameters:
    ///   - focus: which tab has focus, for a bar that steers focus (Apple TV).
    ///   - minHeight: the bubble's least height (the top bar matches its glass buttons).
    public init(_ items: [Item], selection: Binding<Tab>, focus: FocusState<Tab?>.Binding? = nil, minHeight: CGFloat = 0) {
        self.items = items
        _selection = selection
        self.focus = focus
        self.minHeight = minHeight
    }

    public var body: some View {
        // TV: a clear gap between pills, so a focused pill (which grows) never touches the selected one.
        HStack(spacing: metrics.layout == .tv ? 18 : 4) {
            ForEach(items, id: \.tab) { item in
                Button { selection = item.tab } label: {
                    if metrics.layout == .compact, let systemImage = item.systemImage {
                        Image(systemName: systemImage)
                            .frame(minWidth: metrics.headlineSize * 1.3)
                            .accessibilityLabel(item.title)
                    } else {
                        HStack(spacing: 8) {
                            if item.showsImage, let systemImage = item.systemImage { Image(systemName: systemImage) }
                            Text(item.title)
                        }
                        .lineLimit(1)
                        .fixedSize()
                    }
                }
                .buttonStyle(PillButtonStyle(selected: selection == item.tab))
                .modifier(PillFocus(focus: focus, tab: item.tab))
                .help(item.title)
                .accessibilityAddTraits(selection == item.tab ? .isSelected : [])
            }
        }
        .padding(metrics.layout == .tv ? 8 : 4)
        .frame(minHeight: minHeight)
        .glassSurface(in: Capsule())
        .focusGroup()
    }
}

private struct PillFocus<Tab: Hashable>: ViewModifier {
    let focus: FocusState<Tab?>.Binding?
    let tab: Tab

    func body(content: Content) -> some View {
        if let focus {
            content.focused(focus, equals: tab)
        } else {
            content
        }
    }
}

private struct PillButtonStyle: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        PillBody(configuration: configuration, selected: selected)
    }
}

private struct PillBody: View {
    let configuration: ButtonStyleConfiguration
    let selected: Bool
    @Environment(\.metrics) private var metrics
    @Environment(\.isFocused) private var isFocused
    #if !os(tvOS)
    @State private var hovered = false
    #endif

    /// Hovered (pointer) or focused (remote, keyboard), and not the selected tab.
    private var highlighted: Bool {
        #if os(tvOS)
        !selected && isFocused
        #else
        !selected && (isFocused || hovered)
        #endif
    }

    var body: some View {
        #if os(tvOS)
        tvBody
        #else
        standardBody
        #endif
    }

    /// Apple TV: the native lift. The focused tab is solid white with dark text, raised and
    /// shadowed; the selected tab, unfocused, is a lighter translucent pill, as in the system's
    /// tab bar (glass on the bar's glass didn't show focus).
    private var tvBody: some View {
        configuration.label
            .font(.system(size: metrics.headlineSize, weight: .semibold))
            .foregroundStyle(isFocused ? Palette.onPrimary : selected ? Palette.text : Palette.text.opacity(0.9))
            .padding(.horizontal, metrics.headlineSize * 0.65)
            .padding(.vertical, metrics.headlineSize * 0.3)
            .background {
                if isFocused {
                    Capsule().fill(Palette.primaryFill)
                } else if selected {
                    Capsule().fill(Palette.text.opacity(0.28))
                }
            }
            .scaleEffect(isFocused ? 1.1 : 1)
            .shadow(color: .black.opacity(isFocused ? 0.5 : 0), radius: 16, y: 8)
            .animation(Motion.focus, value: isFocused)
            .animation(Motion.focus, value: selected)
            .contentShape(Capsule())
    }

    private var standardBody: some View {
        configuration.label
            .font(.system(size: metrics.headlineSize, weight: .semibold))
            .foregroundStyle(selected ? Palette.onPrimary : highlighted ? Palette.text : Palette.text.opacity(0.9))
            .padding(.horizontal, metrics.headlineSize * (metrics.layout == .tv ? 0.65 : 0.8))
            .padding(.vertical, metrics.headlineSize * (metrics.layout == .tv ? 0.3 : 0.38))
            .modifier(PillGlass(highlighted: highlighted))
            .background {
                if selected { Capsule().fill(Palette.primaryFill) }
            }
            // Before OS 26 a focused tab has no glass to show it: the white ring then. On 26 the
            // glass is the focus, as on the system's glass buttons.
            .overlay {
                if isFocused, !Self.hasGlass {
                    Capsule()
                        .strokeBorder(Palette.focusRing, lineWidth: metrics.focusRingWidth)
                        .padding(selected ? -(metrics.focusRingWidth + 3) : 0)
                }
            }
            .animation(Motion.focus, value: isFocused)
            .animation(Motion.focus, value: highlighted)
            .contentShape(Capsule())
            #if !os(tvOS)
            .onHover { hovered = $0 }
            #endif
    }

    private static var hasGlass: Bool {
        if #available(iOS 26, macOS 26, tvOS 26, *) { true } else { false }
    }
}

/// The system's interactive glass on a highlighted pill (OS 26); before that, a translucent fill.
private struct PillGlass: ViewModifier {
    let highlighted: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26, macOS 26, tvOS 26, *) {
            content.glassEffect(highlighted ? .regular.interactive() : .identity, in: Capsule())
        } else {
            content.background {
                if highlighted { Capsule().fill(Palette.glass) }
            }
        }
    }
}

/// A Home user's picture, or their initial on a colour picked from their name.
public struct Avatar: View {
    let name: String
    let imageURL: URL?
    let size: CGFloat
    let rounded: Bool

    /// `rounded`: a rounded square (the user switcher) instead of a circle (the top bar).
    public init(name: String, imageURL: URL?, size: CGFloat, rounded: Bool = false) {
        self.name = name
        self.imageURL = imageURL
        self.size = size
        self.rounded = rounded
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: rounded ? size * 0.15 : size / 2)
        ZStack {
            shape.fill(Self.color(for: name))
            Text(name.first.map { String($0).uppercased() } ?? "?")
                .font(.system(size: size * 0.44, weight: .bold))
                .foregroundStyle(.white)
            RemoteImage(url: imageURL, maxPixelSize: Int(size * 2)) { Color.clear }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .accessibilityHidden(true)
    }

    /// The same colour for a name every time (not Swift's per-launch-seeded `hashValue`).
    public static func color(for name: String) -> Color {
        let sum = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return Palette.avatars[sum % Palette.avatars.count]
    }
}

/// The app's mark: the app icon artwork (built by scripts/make-icons.py from Design/AppIcon).
public struct LogoMark: View {
    let size: CGFloat

    public init(size: CGFloat) {
        self.size = size
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        Image("LogoMark", bundle: .module)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .clipShape(shape)
            // A hairline edge so the dark icon still reads against the app's dark background.
            .overlay(shape.strokeBorder(.white.opacity(0.1), lineWidth: max(0.5, size / 160)))
            .accessibilityLabel("Orpheum")
    }
}

/// The mark and the name.
public struct Wordmark: View {
    let size: CGFloat

    /// `size`: the height of the mark; the name scales with it.
    public init(size: CGFloat) {
        self.size = size
    }

    public var body: some View {
        HStack(spacing: size * 0.28) {
            LogoMark(size: size).accessibilityHidden(true)
            Text("Orpheum")
                .font(.system(size: size * 0.92, weight: .heavy))
                .tracking(-size * 0.025)
                .foregroundStyle(Palette.text)
        }
        .accessibilityElement(children: .combine)
    }
}
