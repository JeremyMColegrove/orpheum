import SwiftUI

// Liquid Glass (the player and round buttons follow Apple, not Netflix).
// The system's glass follows the user's own settings (the Clear / Tinted look, Reduce
// Transparency, Increase Contrast) by itself, so we always use the system APIs and never draw
// our own imitation. Before OS 26 the same places use the system material.

public extension View {
    /// A glass surface behind this view, in `shape` (panels, cards, the player's bars).
    @ViewBuilder
    func glassSurface<S: Shape>(in shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26, macOS 26, tvOS 26, *) {
            glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
        }
    }

    /// The system glass button (capsule by default). Its label keeps the system's adaptive
    /// foreground: glass applies its own vibrancy to it, which a fixed colour (our white or the
    /// app's amber tint) would switch off (Apple: let the material style the content).
    @ViewBuilder
    func glassButton() -> some View {
        if #available(iOS 26, macOS 26, tvOS 26, *) {
            buttonStyle(.glass)
                .tint(nil)
                .foregroundStyle(.primary)
        } else {
            buttonStyle(MaterialButtonStyle())
        }
    }

    /// A round glass button showing only its icon (back, close, settings, player controls). Give
    /// it a `GlassIcon` label so every round button in the app is the same size: the text buttons'
    /// height (see `glassControl`).
    func glassIconButton() -> some View {
        labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            .glassControl()
            .glassButton()
    }

    /// The one size for every glass control in the app (Play, Shuffle, Watch /
    /// Listen, Search and the tabs must match): the bar's type (headline, semibold), icons at the
    /// text's scale, and the system's control size for the platform.
    func glassControl() -> some View {
        modifier(GlassControl())
    }
}

private struct GlassControl: ViewModifier {
    @Environment(\.metrics) private var metrics

    func body(content: Content) -> some View {
        content
            .font(.system(size: metrics.headlineSize, weight: .semibold))
            .imageScale(.medium)
            #if os(macOS)
            .controlSize(.extraLarge)
            #elseif os(iOS)
            .controlSize(.large)
            #endif
    }
}

/// Groups glass shapes so they blend and morph together, as the system does for related controls.
public struct GlassGroup<Content: View>: View {
    let spacing: CGFloat
    let content: Content

    public init(spacing: CGFloat = 12, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        if #available(iOS 26, macOS 26, tvOS 26, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

/// Before OS 26: a material capsule (or circle) that brightens when focused.
private struct MaterialButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        MaterialButtonBody(configuration: configuration)
    }

    private struct MaterialButtonBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.metrics) private var metrics
        @Environment(\.isFocused) private var isFocused

        var body: some View {
            configuration.label
                .font(.system(size: metrics.headlineSize, weight: .semibold))
                .foregroundStyle(isFocused ? Palette.onPrimary : Palette.text)
                .padding(.horizontal, metrics.headlineSize * 0.7)
                .frame(minWidth: metrics.iconButtonSize, minHeight: metrics.iconButtonSize)
                .background {
                    if isFocused {
                        Capsule().fill(Palette.primaryFill)
                    } else {
                        Capsule().fill(.ultraThinMaterial)
                    }
                }
                .scaleEffect(configuration.isPressed ? 0.95 : isFocused && metrics.layout == .tv ? 1.08 : 1)
                .animation(Motion.focus, value: isFocused)
                .contentShape(Capsule())
        }
    }
}

/// The label of a round glass button, at the one size every such button uses (medium). The glass circle sizes itself around it. `large` is for play/pause.
public struct GlassIcon: View {
    let title: String
    let systemImage: String
    let large: Bool
    @Environment(\.metrics) private var metrics

    public init(_ title: String, systemImage: String, large: Bool = false) {
        self.title = title
        self.systemImage = systemImage
        self.large = large
    }

    public var body: some View {
        if large {
            // Play / pause in the player: larger than every other control.
            let size: CGFloat = switch metrics.layout {
            case .tv: 34
            case .regular: 22
            case .compact: 30
            }
            Label(title, systemImage: systemImage)
                .font(.system(size: size, weight: .semibold))
                .frame(width: size * 1.5, height: size * 1.5)
        } else {
            // Square, as tall as a line of the controls' text: the circle comes out the height of
            // the text buttons beside it. Type and scale come from `glassControl`.
            #if os(macOS)
            // The Mac's glass circle adds 10 pt around its label and its text button 8.5 pt above
            // and below a 19 pt line (measured, macOS 26, extra large): 16 pt makes both 36 pt.
            let side = (metrics.headlineSize * 1.2).rounded() - 2
            #else
            let side = (metrics.headlineSize * 1.2).rounded()
            #endif
            Label(title, systemImage: systemImage)
                .frame(width: side, height: side)
        }
    }
}

/// A menu that looks like the app's glass buttons: round (a `GlassIcon` label: sort and filter,
/// ⋯, the player's menus) or a text button like Shuffle (a `Label`). The Mac draws menus itself
/// and ignores the glass button style (⋯ wasn't glass), so there the menu is
/// borderless and its label carries the system's interactive glass, padded to the glass buttons'
/// exact size. Elsewhere it is the glass button style itself.
public struct GlassMenu<Items: View, MenuLabel: View>: View {
    let round: Bool
    let items: Items
    let label: MenuLabel
    /// Mac: the pointer is over it. The label sits inside the Mac's own menu control, which keeps
    /// the pointer from the glass, so the hover is tracked here and the glass brightens.
    @State private var hovered = false

    public init(round: Bool = false, @ViewBuilder items: () -> Items, @ViewBuilder label: () -> MenuLabel) {
        self.round = round
        self.items = items()
        self.label = label()
    }

    public var body: some View {
        #if os(macOS)
        if #available(macOS 26, *) {
            Menu { items } label: { macLabel }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .onHover { hovered = $0 }
                .animation(.easeOut(duration: 0.15), value: hovered)
        } else {
            systemMenu
        }
        #else
        systemMenu
        #endif
    }

    @ViewBuilder
    private var systemMenu: some View {
        if round {
            Menu { items } label: { label }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .glassIconButton()
        } else {
            Menu { items } label: { label }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .actionButton(.secondary)
        }
    }

    #if os(macOS)
    /// The glass button's own padding at the extra large size (measured, macOS 26).
    @available(macOS 26, *)
    @ViewBuilder
    private var macLabel: some View {
        if round {
            label
                .labelStyle(.iconOnly)
                .glassControl()
                .padding(10)
                .contentShape(Circle())
                .glassEffect(glass, in: Circle())
        } else {
            label
                .labelStyle(GlassMenuLabelStyle())
                .lineLimit(1)
                .glassControl()
                .padding(.horizontal, 12.5)
                .padding(.vertical, 8.5)
                .contentShape(Capsule())
                .glassEffect(glass, in: Capsule())
        }
    }

    /// The glass, lighter while the pointer is over it (as the system's glass buttons do).
    @available(macOS 26, *)
    private var glass: Glass {
        hovered ? .regular.tint(.white.opacity(0.14)).interactive() : .regular.interactive()
    }
    #endif
}

/// Icon and title as the glass text buttons lay them out.
private struct GlassMenuLabelStyle: LabelStyle {
    @Environment(\.metrics) private var metrics

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: metrics.headlineSize * 0.45) {
            configuration.icon
            configuration.title
        }
    }
}
