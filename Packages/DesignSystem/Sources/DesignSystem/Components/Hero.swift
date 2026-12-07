import SwiftUI

/// Four corner colours behind artwork while it loads (Plex's blurred-backdrop colours), so a
/// title's page has its mood before its picture arrives.
public struct AmbientBackground: View {
    let colors: [Color]?

    /// `colors`: top-left, top-right, bottom-left, bottom-right.
    public init(colors: [Color]?) {
        self.colors = colors
    }

    public var body: some View {
        if let colors, colors.count == 4 {
            ZStack {
                LinearGradient(colors: [colors[0], colors[1]], startPoint: .leading, endPoint: .trailing)
                LinearGradient(colors: [colors[2], colors[3]], startPoint: .leading, endPoint: .trailing)
                    .mask(LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom))
            }
        } else {
            Palette.artworkPlaceholder
        }
    }
}

/// Full-bleed backdrop that fades into the background on the left and bottom, under the hero
/// text (Home) or a title's details (detail page).
public struct BackdropView: View {
    let url: URL?
    let ambient: [Color]?
    /// How much of the width the left fade covers (more on wide screens with text over it).
    let leadingFade: Bool
    @Environment(\.metrics) private var metrics
    /// Increase Contrast: darker fades, so text over the picture keeps its contrast on any artwork.
    @Environment(\.colorSchemeContrast) private var contrast

    public init(url: URL?, ambient: [Color]?, leadingFade: Bool = true) {
        self.url = url
        self.ambient = ambient
        self.leadingFade = leadingFade
    }

    private var increased: Bool { contrast == .increased }

    public var body: some View {
        // Takes exactly the space it is given: the image fills it and is cropped, never the other
        // way round (a fill-scaled picture would otherwise size the hero by its own shape).
        Color.clear
            .background { AmbientBackground(colors: ambient) }
            .overlay { RemoteImage(url: url, maxPixelSize: Self.pixelSize(metrics)) { Color.clear } }
            .clipped()
        .overlay {
            if leadingFade {
                LinearGradient(stops: [
                    .init(color: Palette.background.opacity(increased ? 0.97 : 0.92), location: 0),
                    .init(color: Palette.background.opacity(increased ? 0.85 : 0.55), location: 0.4),
                    .init(color: Palette.background.opacity(0), location: increased ? 0.85 : 0.72),
                ], startPoint: .leading, endPoint: .trailing)
            }
        }
        .overlay {
            LinearGradient(stops: [
                .init(color: Palette.background, location: 0),
                .init(color: Palette.background.opacity(0), location: increased ? 0.6 : 0.4),
            ], startPoint: .bottom, endPoint: .top)
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

public extension BackdropView {
    /// The decoded size backdrops are drawn at (and cached under).
    static func pixelSize(_ metrics: Metrics) -> Int { metrics.pixels(1920) }

    /// Loads a backdrop into the memory cache ahead of time, so it shows in its first frame.
    static func prefetch(_ url: URL?, metrics: Metrics) {
        guard let url else { return }
        ImagePipeline.shared.prefetch(url, maxPixelSize: pixelSize(metrics))
    }
}

public extension TitleLogo {
    /// The decoded size title logos are drawn at (and cached under).
    static func pixelSize(_ metrics: Metrics) -> Int { metrics.pixels(1000) }

    /// Loads a title logo into the memory cache ahead of time, so it shows instead of the title text
    /// from its first frame (no swap from text to picture).
    static func prefetch(_ url: URL?, metrics: Metrics) {
        guard let url else { return }
        ImagePipeline.shared.prefetch(url, maxPixelSize: pixelSize(metrics))
    }
}

/// A title as its logo when there is one, else in large type. The text stays until the logo has
/// loaded, so nothing jumps.
public struct TitleLogo: View {
    let title: String
    let logoURL: URL?
    let maxHeight: CGFloat
    let role: TextRole
    @State private var logoLoaded = false
    @Environment(\.metrics) private var metrics

    public init(title: String, logoURL: URL?, maxHeight: CGFloat, role: TextRole = .display) {
        self.title = title
        self.logoURL = logoURL
        self.maxHeight = maxHeight
        self.role = role
    }

    public var body: some View {
        ZStack(alignment: .bottomLeading) {
            if logoURL == nil || !(logoLoaded || logoIsCached) {
                Text(title)
                    .textRole(role)
                    .foregroundStyle(Palette.text)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .textCase(role == .display ? .uppercase : nil)
            }
            if let logoURL {
                LogoImage(url: logoURL, loaded: $logoLoaded)
                    .frame(maxHeight: maxHeight, alignment: .bottomLeading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement()
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isHeader)
        .onChange(of: logoURL) { logoLoaded = false }
    }

    /// A cached logo draws in the first frame, so the title text never flashes up before it.
    private var logoIsCached: Bool {
        logoURL.map { ImagePipeline.shared.cachedImage(for: $0, maxPixelSize: Self.pixelSize(metrics)) != nil } ?? false
    }
}

private struct LogoImage: View {
    let url: URL
    @Binding var loaded: Bool
    @State private var image: CGImage?
    @Environment(\.metrics) private var metrics

    var body: some View {
        Group {
            if let image = image ?? ImagePipeline.shared.cachedImage(for: url, maxPixelSize: TitleLogo.pixelSize(metrics)) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .shadow(color: .black.opacity(0.35), radius: 12)
            }
        }
        // A failed load tries again when a server connects (`ImageSources`).
        .task(id: LogoAttempt(url: url, generation: ImageSources.shared.generation)) {
            image = ImagePipeline.shared.cachedImage(for: url, maxPixelSize: TitleLogo.pixelSize(metrics))
            if image == nil { image = await ImagePipeline.shared.image(for: url, maxPixelSize: TitleLogo.pixelSize(metrics)) }
            loaded = image != nil
        }
    }
}

private struct LogoAttempt: Equatable {
    let url: URL
    let generation: Int
}

/// "2014 · 2 h 49 min · PG-13", from parts.
public struct MetadataLine: View {
    let parts: [String]
    let badges: [String]

    public init(_ parts: [String], badges: [String] = []) {
        self.parts = parts
        self.badges = badges
    }

    public var body: some View {
        HStackLayout(spacing: 10) {
            if !parts.isEmpty {
                Text(parts.joined(separator: "  ·  "))
                    .textRole(.caption)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
            }
            ForEach(badges, id: \.self) { MediaBadge($0) }
        }
    }
}

/// One provider's score: a small provider tag, then the score.
public struct RatingChip: View {
    let label: String
    let value: String
    let isPositive: Bool?
    let accessibilityText: String
    @Environment(\.metrics) private var metrics

    public init(label: String, value: String, isPositive: Bool?, accessibilityLabel: String) {
        self.label = label
        self.value = value
        self.isPositive = isPositive
        accessibilityText = accessibilityLabel
    }

    public var body: some View {
        HStack(spacing: metrics.captionSize * 0.4) {
            Text(label.uppercased())
                .font(.system(size: metrics.badgeSize, weight: .heavy))
                .tracking(0.4)
                .foregroundStyle(Palette.textSecondary)
                .padding(.horizontal, metrics.badgeSize * 0.4)
                .padding(.vertical, metrics.badgeSize * 0.15)
                .background(Palette.raised, in: RoundedRectangle(cornerRadius: metrics.badgeRadius))
            if let isPositive {
                Image(systemName: isPositive ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                    .font(.system(size: metrics.captionSize * 0.8))
                    .foregroundStyle(isPositive ? Palette.accent : Palette.textTertiary)
            }
            Text(value)
                .font(.system(size: metrics.headlineSize, weight: .semibold).monospacedDigit())
                .foregroundStyle(Palette.text)
        }
        .accessibilityElement()
        .accessibilityLabel(accessibilityText)
    }
}
