import SwiftUI

// Placeholders shaped exactly like the content they stand in for (same sizes, same spacing), so
// nothing moves when the content arrives. They pulse gently, except under Reduce Motion.

/// A placeholder shape: the artwork placeholder's colour, pulsing.
public struct SkeletonBlock: View {
    let cornerRadius: CGFloat

    public init(cornerRadius: CGFloat = 6) {
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(Palette.artworkPlaceholder)
            .modifier(SkeletonPulse())
            .accessibilityHidden(true)
    }
}

/// A card's artwork and its title lines, at the card's size (posters, 16:9 stills).
public struct SkeletonCard: View {
    let aspectRatio: CGFloat
    let showsTitle: Bool
    @Environment(\.metrics) private var metrics

    public init(aspectRatio: CGFloat = Theme.posterAspectRatio, showsTitle: Bool = true) {
        self.aspectRatio = aspectRatio
        self.showsTitle = showsTitle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: metrics.captionSize * 0.5) {
            SkeletonBlock(cornerRadius: metrics.cardRadius)
                .aspectRatio(aspectRatio, contentMode: .fit)
            if showsTitle {
                // The two caption lines' heights, so the card is as tall as a real one.
                VStack(alignment: .leading, spacing: 1) {
                    line(font: .system(size: metrics.captionSize + 1, weight: .semibold), width: metrics.captionSize * 6)
                    line(font: .system(size: metrics.captionSize), width: metrics.captionSize * 3)
                }
            }
        }
        .accessibilityHidden(true)
    }

    /// A line of text's height in `font`, with a bar of `width` in it.
    private func line(font: Font, width: CGFloat) -> some View {
        Text(" ").font(font)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                SkeletonBlock(cornerRadius: 3).frame(maxWidth: width).frame(height: metrics.captionSize * 0.7)
            }
    }
}

/// A `Shelf` that hasn't loaded: its title line and a row of card placeholders.
public struct ShelfSkeleton: View {
    let cardWidth: CGFloat
    let aspectRatio: CGFloat
    let count: Int
    @Environment(\.metrics) private var metrics

    public init(cardWidth: CGFloat, aspectRatio: CGFloat, count: Int = 8) {
        self.cardWidth = cardWidth
        self.aspectRatio = aspectRatio
        self.count = count
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: metrics.rowTitleSize * 0.55) {
            // The title's line height, with a short bar in it.
            Text(" ").textRole(.rowTitle)
                .overlay(alignment: .leading) {
                    SkeletonBlock(cornerRadius: 4).frame(width: metrics.rowTitleSize * 8, height: metrics.rowTitleSize * 0.7)
                }
                .padding(.horizontal, metrics.screenMargin)
            HStack(alignment: .top, spacing: metrics.cardSpacing) {
                ForEach(0..<count, id: \.self) { _ in
                    SkeletonCard(aspectRatio: aspectRatio).frame(width: cardWidth)
                }
            }
            .padding(.horizontal, metrics.screenMargin)
            .padding(.vertical, metrics.isTV ? 24 : 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
        }
        .accessibilityHidden(true)
    }
}

/// One shared, slow fade between two shades.
private struct SkeletonPulse: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    func body(content: Content) -> some View {
        content
            .opacity(reduceMotion ? 1 : dim ? 0.55 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { dim = true }
            }
    }
}
