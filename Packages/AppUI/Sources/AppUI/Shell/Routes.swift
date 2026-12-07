import AppCore
import DesignSystem
import LibraryStore
import MediaCore
import SwiftUI

/// Pages pushed on a tab's navigation stack.
enum Route: Hashable {
    case item(ItemID)
    case person(String)
    case settings
    /// A settings category's page (Apple TV, iPhone, narrow Mac windows).
    case settingsCategory(SettingsCategory)
    /// Apple TV: the list of values for one setting.
    case settingsChoice(SettingsChoice)
    /// Settings > About: the app's licence, its terms of use, the acknowledgements and each component's licence.
    case legal(LegalPage)
    /// A playlist's page.
    case playlist(PlaylistID)
    /// Listen's Library: one of its sections (Artists, Albums, Songs).
    case musicSection(MusicSection)
    /// Settings > About > Diagnostics: recent problems and Share Diagnostics.
    case diagnostics
}

/// Listen's Library tab: a menu of these, each opening its own page (one tab
/// for the three on every device, so Listen fits the iPhone's five tabs without a More tab).
enum MusicSection: Hashable, CaseIterable, Identifiable {
    case artists, albums, songs

    var id: Self { self }

    var title: String {
        switch self {
        case .artists: "Artists"
        case .albums: "Albums"
        case .songs: "Songs"
        }
    }

    var systemImage: String {
        switch self {
        case .artists: "music.mic"
        case .albums: "square.stack"
        case .songs: "music.note"
        }
    }

    /// What the section's page lists.
    var itemType: ItemType {
        switch self {
        case .artists: .artist
        case .albums: .album
        case .songs: .track
        }
    }
}

/// The app's sections. Watch: Home, Movies, TV Shows. Listen: Home, Playlists, Library. A
/// section shows only when a library of its kind exists. Search is the tab view's search tab on
/// every device.
enum MainTab: Hashable, CaseIterable {
    /// The user, Watch / Listen, Settings: a gear with no title, left of Home and so one step away
    /// (right of Search isn't possible, the system always puts its search tab
    /// last).
    case profile
    case home, playlists, movies, shows, library, search
    /// iPhone: the tab bar's Watch / Listen switch. Never selected: choosing it switches.
    case switchMode

    var title: String {
        switch self {
        case .profile: "Settings"
        case .home: "Home"
        case .playlists: "Playlists"
        case .movies: "Movies"
        case .shows: "TV Shows"
        case .library: "Library"
        case .search: "Search"
        case .switchMode: "Switch"
        }
    }

    var systemImage: String {
        switch self {
        case .profile: "gearshape"
        case .home: "house.fill"
        case .playlists: "music.note.list"
        case .movies: "film"
        case .shows: "tv"
        case .library: "square.stack.fill"
        case .search: "magnifyingglass"
        case .switchMode: "arrow.left.arrow.right"
        }
    }

    /// The mode the section belongs to (nil: both have it).
    var mode: AppMode? {
        switch self {
        case .movies, .shows: .watch
        case .playlists, .library: .listen
        case .profile, .home, .search, .switchMode: nil
        }
    }

    /// The kind of library behind the section.
    var libraryType: ItemType? {
        switch self {
        case .movies: .movie
        case .shows: .show
        case .playlists, .library: .artist
        case .profile, .home, .search, .switchMode: nil
        }
    }

    /// What the section's grid lists.
    var itemType: ItemType? {
        switch self {
        case .movies: .movie
        case .shows: .show
        case .profile, .home, .playlists, .library, .search, .switchMode: nil
        }
    }
}

extension AppMode {
    /// The switch's icon, for the mode it switches to.
    var systemImage: String {
        switch self {
        case .watch: "play.tv"
        case .listen: "headphones"
        }
    }

    /// How long the logo covers a switch: the launch logo's time, a moment under Reduce Motion.
    /// Public: the Mac app's View → Watch / Listen uses it too.
    public static func switchDuration(reduceMotion: Bool) -> Duration {
        reduceMotion ? .milliseconds(500) : Motion.logoDuration
    }
}

/// Starts a switch between Watch and Listen (the logo covers it; see `LibraryModel.switchMode`).
@MainActor
public func switchMode(_ library: LibraryModel, to target: AppMode? = nil, reduceMotion: Bool) {
    Task { await library.switchMode(to: target, minimumDuration: AppMode.switchDuration(reduceMotion: reduceMotion)) }
}

/// Pushes a page on the current tab's stack.
struct OpenRouteAction {
    let action: @MainActor (Route) -> Void

    @MainActor func callAsFunction(_ route: Route) { action(route) }
}

private struct OpenRouteKey: EnvironmentKey {
    static let defaultValue = OpenRouteAction { _ in }
}

extension EnvironmentValues {
    var openRoute: OpenRouteAction {
        get { self[OpenRouteKey.self] }
        set { self[OpenRouteKey.self] = newValue }
    }
}
