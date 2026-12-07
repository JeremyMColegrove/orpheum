import SwiftUI

/// For posters, stills and people: no button chrome. The artwork inside (marked with
/// `.cardFocusTarget()`) lifts and gets a white ring when focused (keyboard, arrow keys, the Siri
/// Remote); a press shrinks it slightly. Works without hover (rule 5).
public struct TileButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}

public enum FocusShape: Sendable {
    case card, circle
}

public extension View {
    /// The part of a card that shows focus: scaled by `Metrics.focusScale`, with the focus ring.
    /// `scale` overrides it for a wide card, which the usual scale would grow far more than a
    /// poster (a page-wide card gains its width × 0.1 on TV).
    func cardFocusTarget(shape: FocusShape = .card, scale: CGFloat? = nil) -> some View {
        modifier(CardFocusTarget(shape: shape, scale: scale))
    }
}

private struct CardFocusTarget: ViewModifier {
    let shape: FocusShape
    let scale: CGFloat?
    @Environment(\.isFocused) private var isFocused
    @Environment(\.metrics) private var metrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay {
                if isFocused {
                    switch shape {
                    case .card:
                        RoundedRectangle(cornerRadius: metrics.cardRadius)
                            .strokeBorder(Palette.focusRing, lineWidth: metrics.focusRingWidth)
                    case .circle:
                        Circle().strokeBorder(Palette.focusRing, lineWidth: metrics.focusRingWidth)
                    }
                }
            }
            .scaleEffect(isFocused && !reduceMotion ? (scale ?? metrics.focusScale) : 1)
            .shadow(color: .black.opacity(isFocused ? 0.6 : 0), radius: metrics.isTV ? 24 : 8, y: metrics.isTV ? 14 : 4)
            .zIndex(isFocused ? 1 : 0)
            .animation(Motion.focus(reduced: reduceMotion), value: isFocused)
    }
}
