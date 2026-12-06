import SwiftUI

/// Shared visual tokens that don't depend on screen size. Colours live in `Palette`; sizes that
/// change with the screen live in `Metrics`.
public enum Theme {
    /// Poster artwork is 2:3 across Plex libraries.
    public static let posterAspectRatio: CGFloat = 2.0 / 3.0
    /// Episode stills and backdrops.
    public static let landscapeAspectRatio: CGFloat = 16.0 / 9.0
    /// A title that can't play now (not downloaded, its server unreachable): still readable, clearly off.
    public static let unavailableOpacity: Double = 0.4
}

/// Timings, from the approved mockups. Reduce Motion swaps movement for crossfades (`Motion.focus(reduced:)`).
public enum Motion {
    /// Focus changes on cards and buttons.
    public static let focus = Animation.spring(duration: 0.18, bounce: 0.15)
    /// Hero backdrop crossfade between featured titles.
    public static let heroCrossfade = Animation.easeInOut(duration: 0.6)
    /// How long the hero shows one title before moving to the next.
    public static let heroInterval: Duration = .seconds(9)
    /// Player chrome fading in and out.
    public static let chromeFade = Animation.easeInOut(duration: 0.3)
    /// The launch logo.
    public static let logoDuration: Duration = .seconds(2)
    /// Images appearing once loaded.
    public static let imageFade = Animation.easeOut(duration: 0.2)

    public static func focus(reduced: Bool) -> Animation {
        reduced ? .easeInOut(duration: 0.12) : focus
    }
}
