import SwiftUI

/// The app's buttons before OS 26 (see `actionButton`): primary is white at rest and turns amber
/// when focused (TV, keyboard focus); secondary is translucent. Every size comes from `Metrics`.
public struct ActionButtonStyle: ButtonStyle {
    public enum Kind: Sendable {
        /// The main action on a screen: Play, Sign in.
        case primary
        /// Always amber (the welcome screen's single action).
        case accent
        /// Everything else: More info, Trailer, Try again.
        case secondary
    }

    let kind: Kind
    let fillsWidth: Bool

    public init(_ kind: Kind = .primary, fillsWidth: Bool = false) {
        self.kind = kind
        self.fillsWidth = fillsWidth
    }

    public func makeBody(configuration: Configuration) -> some View {
        ActionButtonBody(configuration: configuration, kind: kind, fillsWidth: fillsWidth)
    }
}

private struct ActionButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: ActionButtonStyle.Kind
    let fillsWidth: Bool
    @Environment(\.metrics) private var metrics
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        configuration.label
            .font(.system(size: metrics.headlineSize, weight: kind == .secondary ? .semibold : .bold))
            .labelStyle(ActionLabelStyle())
            .lineLimit(1)
            // As wide as its text, always: a row of buttons in a narrow column (a hero, a title's
            // page) must never squeeze one to "Go to Albu…". Full-width buttons still grow.
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(foreground)
            .padding(.horizontal, metrics.buttonPadding)
            .frame(minHeight: metrics.buttonHeight)
            .frame(maxWidth: fillsWidth ? .infinity : nil)
            .background(fill, in: RoundedRectangle(cornerRadius: metrics.buttonRadius))
            .overlay {
                if showsRing {
                    RoundedRectangle(cornerRadius: metrics.buttonRadius)
                        .strokeBorder(Palette.focusRing, lineWidth: metrics.focusRingWidth)
                }
            }
            .scaleEffect(scale)
            .opacity(isEnabled ? 1 : 0.45)
            .shadow(color: .black.opacity(isFocused && metrics.layout == .tv ? 0.5 : 0), radius: 20, y: 10)
            .animation(Motion.focus(reduced: reduceMotion), value: isFocused)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
            .contentShape(RoundedRectangle(cornerRadius: metrics.buttonRadius))
    }

    /// On TV the focused button is the one that's lit; elsewhere it gets a ring for keyboard focus.
    private var highlighted: Bool { isFocused }

    private var showsRing: Bool { isFocused }

    private var fill: Color {
        switch kind {
        case .primary: highlighted ? Palette.accent : Palette.primaryFill
        case .accent: Palette.accent
        case .secondary: highlighted && metrics.layout == .tv ? Palette.text.opacity(0.28) : Palette.glass
        }
    }

    private var foreground: Color {
        switch kind {
        case .primary: highlighted ? Palette.onAccent : Palette.onPrimary
        case .accent: Palette.onAccent
        case .secondary: Palette.text
        }
    }

    private var scale: CGFloat {
        if configuration.isPressed { return 0.97 }
        return isFocused && metrics.layout == .tv && !reduceMotion ? 1.05 : 1
    }
}

private struct ActionButton: ViewModifier {
    let kind: ActionButtonStyle.Kind
    let fillsWidth: Bool
    @Environment(\.metrics) private var metrics

    func body(content: Content) -> some View {
        if #available(iOS 26, macOS 26, tvOS 26, *) {
            content
                .labelStyle(ActionLabelStyle())
                .lineLimit(1)
                .glassControl()
                .modifier(GlassAction(kind: kind))
                .buttonBorderShape(.capsule)
                .modifier(ActionWidth(fillsWidth: fillsWidth))
        } else {
            content.buttonStyle(ActionButtonStyle(kind, fillsWidth: fillsWidth))
        }
    }
}

/// Primary and accent: glass tinted with the accent colour, see-through like the rest (an
/// opaque tint makes a flat yellow button); the label is the system's, which the
/// glass keeps legible. Secondary: clear glass.
@available(iOS 26, macOS 26, tvOS 26, *)
private struct GlassAction: ViewModifier {
    let kind: ActionButtonStyle.Kind

    /// How strongly the glass takes the accent: enough to read as the main action, not so much
    /// that it turns solid.
    private static let tint = Palette.accent.opacity(0.7)

    func body(content: Content) -> some View {
        switch kind {
        case .primary, .accent:
            if #available(iOS 26.1, macOS 26.1, tvOS 26.1, *) {
                content
                    .buttonStyle(.glass(.regular.tint(Self.tint).interactive()))
                    .foregroundStyle(.primary)
            } else {
                content
                    .buttonStyle(.glassProminent)
                    .tint(Self.tint)
                    .foregroundStyle(.primary)
            }
        case .secondary:
            content
                .buttonStyle(.glass)
                .tint(nil)
                .foregroundStyle(.primary)
        }
    }
}

/// Full width (stacked on iPhone, setup), else as wide as its label, always: a row of buttons in a
/// narrow column must never squeeze one to "Go to Albu…".
@available(iOS 26, macOS 26, tvOS 26, *)
private struct ActionWidth: ViewModifier {
    let fillsWidth: Bool

    func body(content: Content) -> some View {
        if fillsWidth {
            content
                .buttonSizing(.flexible)
                .frame(maxWidth: .infinity)
        } else {
            content.fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct ActionLabelStyle: LabelStyle {
    @Environment(\.metrics) private var metrics

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: metrics.headlineSize * 0.45) {
            configuration.icon
            // The text itself at its full width: the system's glass style can lay the label out
            // narrower than the button measured it (the button fixed at its ideal width still
            // showed "Go to Albu…"), so the button's own size isn't enough.
            configuration.title
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

public extension View {
    /// The app's action buttons, in the system's Liquid Glass on OS 26: the
    /// primary action (Play, Sign In) prominent glass in the accent colour, everything else
    /// (Shuffle, Go to Album, More Info) clear glass. Both come from the system's sizing, so a
    /// primary and a secondary side by side always match; hover, focus and pressing are the
    /// system's. Type, icon scale and control size are `glassControl`'s, as on every glass control.
    /// Earlier systems: `ActionButtonStyle`.
    func actionButton(_ kind: ActionButtonStyle.Kind = .primary, fillsWidth: Bool = false) -> some View {
        modifier(ActionButton(kind: kind, fillsWidth: fillsWidth))
    }

    /// A keyboard shortcut where there is a keyboard (not on tvOS).
    @ViewBuilder
    func shortcut(_ key: KeyEquivalent, modifiers: EventModifiers = .command) -> some View {
        #if os(tvOS)
        self
        #else
        keyboardShortcut(key, modifiers: modifiers)
        #endif
    }

    /// The default (Return) action where there is a keyboard.
    @ViewBuilder
    func defaultAction() -> some View {
        #if os(tvOS)
        self
        #else
        keyboardShortcut(.defaultAction)
        #endif
    }

    /// A focus section where the platform has them (tvOS, macOS), so moving focus between rows
    /// lands on the nearest item.
    @ViewBuilder
    func focusGroup() -> some View {
        #if os(tvOS) || os(macOS)
        focusSection()
        #else
        self
        #endif
    }
}
