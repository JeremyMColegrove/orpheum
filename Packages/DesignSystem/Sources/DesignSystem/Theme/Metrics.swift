import SwiftUI

/// Which set of sizes a screen uses. Chosen by viewing distance and available width, not by the
/// platform name: a narrow Mac window uses `.compact`, like an iPhone.
public enum LayoutClass: Sendable, Hashable {
    /// Ten-foot viewing (Apple TV, 1920 × 1080 points).
    case tv
    /// A Mac window or an iPad.
    case regular
    /// An iPhone, or any window narrower than `compactWidth`.
    case compact

    /// Narrower than this, a non-TV layout becomes compact.
    public static let compactWidth: CGFloat = 640

    /// The layout for a container of `width` points on this device.
    public static func forWidth(_ width: CGFloat) -> LayoutClass {
        #if os(tvOS)
        .tv
        #else
        width < compactWidth ? .compact : .regular
        #endif
    }

    /// Before any width is known.
    public static var platformDefault: LayoutClass {
        #if os(tvOS)
        .tv
        #elseif os(iOS)
        .compact
        #else
        .regular
        #endif
    }
}

/// Every size that changes between TV, Mac and iPhone: the type scale, spacing, card sizes and
/// focus effect from the approved mockups. Components read it from the environment
/// (`@Environment(\.metrics)`), so there is one implementation per component.
public struct Metrics: Sendable, Equatable {
    public let layout: LayoutClass
    /// Ten-foot viewing: Apple TV.
    public var isTV: Bool { layout == .tv }

    // MARK: Type scale (points)

    public let displaySize: CGFloat
    public let titleSize: CGFloat
    public let rowTitleSize: CGFloat
    public let headlineSize: CGFloat
    public let bodySize: CGFloat
    public let captionSize: CGFloat
    public let badgeSize: CGFloat

    // MARK: Layout

    /// Leading and trailing screen margin, from the screen edge (on TV, clear of the 80 pt overscan area).
    public let screenMargin: CGFloat
    /// Top and bottom margin.
    public let screenMarginVertical: CGFloat
    /// Between cards in a row.
    public let cardSpacing: CGFloat
    /// Between rows (shelves) on Home and the detail page.
    public let rowSpacing: CGFloat
    public let posterWidth: CGFloat
    public let landscapeCardWidth: CGFloat
    public let castImageSize: CGFloat
    /// Hero height as a fraction of the screen height.
    public let heroHeightFraction: CGFloat
    /// The hero's text column.
    public let heroTextWidth: CGFloat
    /// Home's hero (TV, Mac, iPad) and an album's or playlist's header: how far below the top bar
    /// (iPhone's album and playlist headers: the status bar) their content starts. A fixed distance, not a share of the screen, so the page opens the same way
    /// on every device and window size. TV keeps about the room it had when
    /// the header was as tall as Home's hero.
    public let pageHeaderTop: CGFloat

    // MARK: Shapes and controls

    public let cardRadius: CGFloat
    public let buttonRadius: CGFloat
    public let badgeRadius: CGFloat
    public let buttonHeight: CGFloat
    public let buttonPadding: CGFloat
    public let iconButtonSize: CGFloat
    public let avatarSize: CGFloat
    public let progressHeight: CGFloat

    // MARK: Focus

    /// Scale of a focused card (TV lift). 1 where focus is shown by the ring alone.
    public let focusScale: CGFloat
    public let focusRingWidth: CGFloat

    // MARK: Artwork

    /// Multiplies artwork pixel sizes (requested from the server and decoded), which are tuned
    /// for Mac and iPhone cards on a 2x screen. Apple TV cards are about 1.6x bigger in points,
    /// lift when focused, and a 4K TV is 3840 px across, so it asks for twice the pixels.
    public let artworkScale: CGFloat

    /// `base` pixels, scaled for this screen's artwork.
    public func pixels(_ base: Int) -> Int {
        Int((CGFloat(base) * artworkScale).rounded())
    }

    public static let tv = Metrics(
        layout: .tv,
        displaySize: 76, titleSize: 48, rowTitleSize: 38, headlineSize: 29, bodySize: 29, captionSize: 23, badgeSize: 18,
        screenMargin: 90, screenMarginVertical: 60, cardSpacing: 40, rowSpacing: 56,
        posterWidth: 250, landscapeCardWidth: 400, castImageSize: 150, heroHeightFraction: 0.76, heroTextWidth: 900, pageHeaderTop: 400,
        cardRadius: 12, buttonRadius: 12, badgeRadius: 6, buttonHeight: 72, buttonPadding: 36, iconButtonSize: 60,
        avatarSize: 64, progressHeight: 8,
        focusScale: 1.1, focusRingWidth: 4,
        artworkScale: 2
    )

    public static let regular = Metrics(
        layout: .regular,
        displaySize: 48, titleSize: 28, rowTitleSize: 20, headlineSize: 15, bodySize: 14, captionSize: 12, badgeSize: 11,
        screenMargin: 40, screenMarginVertical: 24, cardSpacing: 16, rowSpacing: 28,
        posterWidth: 160, landscapeCardWidth: 272, castImageSize: 80, heroHeightFraction: 0.6, heroTextWidth: 560, pageHeaderTop: 96,
        cardRadius: 10, buttonRadius: 8, badgeRadius: 4, buttonHeight: 38, buttonPadding: 20, iconButtonSize: 30,
        avatarSize: 30, progressHeight: 4,
        focusScale: 1.04, focusRingWidth: 3,
        artworkScale: 1
    )

    public static let compact = Metrics(
        layout: .compact,
        displaySize: 34, titleSize: 26, rowTitleSize: 19, headlineSize: 17, bodySize: 15, captionSize: 13, badgeSize: 10,
        screenMargin: 20, screenMarginVertical: 16, cardSpacing: 10, rowSpacing: 22,
        posterWidth: 112, landscapeCardWidth: 200, castImageSize: 72, heroHeightFraction: 0.55, heroTextWidth: 360, pageHeaderTop: 52,
        cardRadius: 8, buttonRadius: 8, badgeRadius: 4, buttonHeight: 46, buttonPadding: 18, iconButtonSize: 36,
        avatarSize: 34, progressHeight: 3,
        focusScale: 1, focusRingWidth: 3,
        artworkScale: 1
    )

    public static func `for`(_ layout: LayoutClass) -> Metrics {
        switch layout {
        case .tv: .tv
        case .regular: .regular
        case .compact: .compact
        }
    }
}

/// Text styles of the type scale.
public enum TextRole: Sendable {
    case display, title, rowTitle, headline, body, caption, badge
}

public extension Metrics {
    func size(_ role: TextRole) -> CGFloat {
        switch role {
        case .display: displaySize
        case .title: titleSize
        case .rowTitle: rowTitleSize
        case .headline: headlineSize
        case .body: bodySize
        case .caption: captionSize
        case .badge: badgeSize
        }
    }

    func font(_ role: TextRole) -> Font {
        switch role {
        case .display: .system(size: displaySize, weight: .heavy).width(.condensed)
        case .title: .system(size: titleSize, weight: .bold)
        case .rowTitle: .system(size: rowTitleSize, weight: .bold)
        case .headline: .system(size: headlineSize, weight: .semibold)
        case .body: .system(size: bodySize)
        case .caption: .system(size: captionSize)
        case .badge: .system(size: badgeSize, weight: .bold)
        }
    }
}

private struct MetricsKey: EnvironmentKey {
    static let defaultValue = Metrics.for(.platformDefault)
}

public extension EnvironmentValues {
    /// The current screen's sizes. Set by `.adaptiveMetrics()` at the root of each window.
    var metrics: Metrics {
        get { self[MetricsKey.self] }
        set { self[MetricsKey.self] = newValue }
    }
}

public extension View {
    /// Picks `Metrics` from this view's width and puts them in the environment. Apply once per
    /// window, at the root.
    func adaptiveMetrics() -> some View {
        modifier(AdaptiveMetrics())
    }

    /// A text style from the type scale.
    func textRole(_ role: TextRole) -> some View {
        modifier(TextRoleModifier(role: role))
    }
}

private struct AdaptiveMetrics: ViewModifier {
    @State private var layout = LayoutClass.platformDefault

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: LayoutClass.self) { LayoutClass.forWidth($0.size.width) } action: { layout = $0 }
            .environment(\.metrics, .for(layout))
    }
}

private struct TextRoleModifier: ViewModifier {
    let role: TextRole
    @Environment(\.metrics) private var metrics

    func body(content: Content) -> some View {
        content.font(metrics.font(role))
    }
}
