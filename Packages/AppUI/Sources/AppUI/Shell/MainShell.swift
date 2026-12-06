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

/// Listen's Library tab: a menu of these, each opening its own page (owner, 2026-12-02: one tab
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
    /// (owner, 2026-12-01: right of Search isn't possible, the system always puts its search tab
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

    /// Home opens on a full-bleed hero that the top bar floats over.
    var hasHero: Bool { self == .home }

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
    /// Mac toolbar: the mode in use.
    var toolbarImage: String {
        switch self {
        case .watch: "tv"
        case .listen: "music.note"
        }
    }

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
func switchMode(_ library: LibraryModel, to target: AppMode? = nil, reduceMotion: Bool) {
    Task { await library.switchMode(to: target, minimumDuration: AppMode.switchDuration(reduceMotion: reduceMotion)) }
}

/// Signed in: the system's tab view on every device, each tab with its own page stack.
struct MainShell: View {
    let library: LibraryModel
    @Environment(AppModel.self) private var model
    @Environment(PlaylistCoordinator.self) private var playlistCoordinator
    @State private var tab: MainTab = .home
    @State private var paths: [MainTab: [Route]] = [:]
    /// Each library tab's chosen library (nil: all of that kind, merged).
    @State private var selectedLibraries: [MainTab: Library] = [:]
    /// Likewise for Library's sections, kept as their pages close and open again.
    @State private var sectionLibraries: [MusicSection: Library] = [:]
    /// The search field's text and scope (`SearchPlacement`: the field may be above the page).
    @State private var search: SearchQuery
    /// A page is scrolling down: the floating mini player shrinks (Apple Music's pill).
    @State private var miniPlayerCollapsed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    init(library: LibraryModel) {
        self.library = library
        _search = State(initialValue: SearchQuery(mode: library.mode))
    }

    /// One navigation on every device (owner, 2026-11-30): the system's tab view, drawn the
    /// platform's way (iPhone's bottom bar, iPad's and Apple TV's top bar, the Mac's toolbar),
    /// with Search as its search tab. Each tab has its
    /// own page stack (`pages(for:)`).
    var body: some View {
        TabView(selection: Binding(get: { tab }, set: { select($0) })) {
            ForEach(tabs, id: \.self) { tab in
                if tab == .profile {
                    // Just the gear, like Search's magnifying glass; VoiceOver reads its name.
                    Tab(value: tab) {
                        stack(for: tab)
                    } label: {
                        Image(systemName: tab.systemImage)
                            .accessibilityLabel(tab.title)
                    }
                } else {
                    #if os(tvOS)
                    // Apple TV: names only, as in the TV app (owner, 2026-12-01). Search keeps the
                    // system's magnifying glass.
                    Tab(value: tab, role: tab == .search ? .search : nil) {
                        stack(for: tab)
                    } label: {
                        Text(tab.title)
                    }
                    #else
                    Tab(tab.title, systemImage: tab.systemImage, value: tab, role: tab == .search ? .search : nil) {
                        stack(for: tab)
                    }
                    #endif
                }
            }
            // Watch / Listen isn't a tab any more; it needs a new home (owner, 2026-11-30).
        }
        .modifier(TabViewSearch(query: search, library: library))
        #if os(tvOS)
        // Clicking the tab that's showing returns it to its first page (`select` can't see it here).
        .background(TabBarClickObserver {
            if paths[tab]?.isEmpty == false { paths[tab] = [] }
        })
        #endif
        #if os(iOS)
        // Apple Music's pill: the tab bar's accessory, and the bar shrinks while scrolling down.
        .modifier(MusicAccessoryModifier(music: library.music, active: library.mode == .listen && usesTabBarAccessory))
        #endif
        #if os(macOS)
        // The pill floats over the page; the banner keeps its own room at the bottom.
        .overlay(alignment: .bottom) {
            if library.mode == .listen, MusicBottomPlayer.style == .pill {
                MusicMiniBar(music: library.music, collapsed: miniPlayerCollapsed)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if library.mode == .listen, MusicBottomPlayer.style == .banner { MusicBanner(music: library.music) }
        }
        .animation(.smooth(duration: 0.35), value: library.music.current == nil)
        // Mac pages aren't in a SwiftUI navigation stack (see `MacPageStack`): Back is ours.
        .toolbar {
            if canGoBack {
                ToolbarItem(placement: .navigation) {
                    Button { paths[tab]?.removeLast() } label: { Label("Back", systemImage: "chevron.left") }
                        .keyboardShortcut("[", modifiers: .command)
                        .help("Back (⌘[)")
                }
            }
        }
        .toolbar(removing: .title)
        // The window draws its toolbar (the tabs) above everything in it: while the player, Now
        // Playing or the Watch / Listen logo covers the shell, it's hidden, with the close,
        // minimize and full-screen buttons (owner, 2026-12-01). Other devices present those in a
        // full-screen cover instead (`SignedInRoot`).
        .toolbarVisibility(isCovered ? .hidden : .automatic, for: .windowToolbar)
        #endif
        .onChange(of: tab) { miniPlayerCollapsed = false }
        // Mac: View → Search (⌘F) opens the Search tab with its field focused.
        .onChange(of: model.showsSearch) { _, shows in
            guard shows else { return }
            model.showsSearch = false
            tab = .search
            search.focusRequest += 1
        }
        .onChange(of: model.pendingLink, initial: true) { _, link in open(link) }
        .onChange(of: playlistCoordinator.opening) { _, id in openPlaylist(id) }
    }

    #if os(macOS)
    private var canGoBack: Bool { !(paths[tab] ?? []).isEmpty }

    /// Something is layered over the shell (`SignedInRoot`'s `CoverContent`).
    private var isCovered: Bool {
        library.isSwitchingMode || library.nowPlaying != nil || library.music.showsNowPlaying
    }
    #endif

    /// A tab chosen. The switch is a tab only to sit in the bar: choosing it switches mode and
    /// leaves the tab be. Choosing the tab that's showing again returns it to its first page, as
    /// in the system's apps (owner, 2026-12-01).
    private func select(_ chosen: MainTab) {
        if chosen == .switchMode { return switchMode(library, reduceMotion: reduceMotion) }
        if chosen == tab, paths[chosen]?.isEmpty == false {
            paths[chosen] = []
            return
        }
        tab = chosen
    }

    /// A Top Shelf tile (or another `orpheum://` link): play straight away, or open the page on Home.
    /// Both are Watch's: in Listen, the switch happens first and the new shell opens the link.
    private func open(_ link: AppLink?) {
        guard let link else { return }
        guard library.mode == .watch else {
            switchMode(library, to: .watch, reduceMotion: reduceMotion)
            return
        }
        model.pendingLink = nil
        switch link {
        case let .play(id):
            library.play(PlayRequest(item: id))
        case let .show(id):
            library.nowPlaying?.close()
            tab = .home
            paths[.home] = [.item(id)]
        }
    }

    /// A playlist's page on the tab that's showing (a toast's View, a playlist just made), over
    /// Now Playing if it was up.
    private func openPlaylist(_ id: PlaylistID?) {
        guard let id else { return }
        playlistCoordinator.opening = nil
        library.music.showsNowPlaying = false
        let target = tab == .switchMode ? MainTab.home : tab
        if paths[target]?.last != .playlist(id) { paths[target, default: []].append(.playlist(id)) }
    }

    #if os(iOS)
    /// iPhone on iOS 26.1+: the mini player is the tab bar's accessory, as in Apple Music. iPad
    /// (its tab bar is at the top) and earlier systems use the floating pill.
    private var usesTabBarAccessory: Bool {
        guard #available(iOS 26.1, *) else { return false }
        return sizeClass == .compact
    }
    #endif

    /// The mode's sections that have a library.
    private var tabs: [MainTab] {
        let types = Set(library.libraries.map(\.type))
        return MainTab.allCases.filter { tab in
            if tab == .switchMode { return false }
            if let mode = tab.mode, mode != library.mode { return false }
            guard let type = tab.libraryType else { return true }
            return types.contains(type)
        }
    }

    private func tabRoot(_ tab: MainTab) -> some View {
        TabRoot(tab: tab, library: library, search: search,
                selectedLibrary: Binding(get: { selectedLibraries[tab] }, set: { selectedLibraries[tab] = $0 }))
    }

    /// The tab's pages: a navigation stack, or on the Mac AppKit's page controller (its swipe).
    @ViewBuilder
    private func pages(for tab: MainTab) -> some View {
        let path = Binding(get: { paths[tab] ?? [] }, set: { paths[tab] = $0 })
        #if os(macOS)
        MacPageStack(path: path,
                     root: { AnyView(tabRoot(tab)) },
                     destination: { AnyView(destination($0)) })
            .environment(\.closePage, ClosePageAction { paths[tab]?.popLast() })
        #else
        NavigationStack(path: path) {
            tabRoot(tab)
                .edgeToEdgeOnTV()
                .navigationDestination(for: Route.self) { route in
                    destination(route)
                        .edgeToEdgeOnTV()
                }
        }
        #endif
    }

    private func stack(for tab: MainTab) -> some View {
        pages(for: tab)
        .edgeToEdgeOnTV()
        #if os(iOS)
        // The floating mini player above the tab bar, on every tab's pages (Listen only: Watch has
        // no music). iPhone on 26.1+ has the tab bar's accessory instead (`MusicAccessoryModifier`).
        // The space it keeps stays the same as it shrinks, so the page doesn't jump.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if library.mode == .listen, !usesTabBarAccessory, library.music.current != nil {
                MusicBottomPlayer(music: library.music, collapsed: miniPlayerCollapsed)
                    .frame(height: MusicBottomPlayer.style == .pill ? 62 : MusicBanner.height, alignment: .bottom)
            }
        }
        .animation(.smooth(duration: 0.35), value: library.music.current == nil)
        #endif
        .collapsesOnScroll($miniPlayerCollapsed)
        .environment(\.openRoute, OpenRouteAction { route in paths[tab, default: []].append(route) })
        // Mac: Orpheum → Settings… (⌘,) opens the page on the tab that's showing.
        .onChange(of: model.showsSettings) { _, shows in
            guard shows, tab == self.tab else { return }
            model.showsSettings = false
            if paths[tab]?.last != .settings { paths[tab, default: []].append(.settings) }
        }
        #if DEBUG
        .task { await DebugAutoplay.run(library) { paths[.home, default: []] = [.item($0)] } }
        #endif
    }

    @ViewBuilder
    private func destination(_ route: Route) -> some View {
        switch route {
        case let .item(id):
            DetailScreen(model: ItemDetailModel(id: id, library: library))
        case let .person(name):
            BrowseScreen(model: BrowseModel(scope: .person(name), store: library.store), title: name)
        case .settings:
            SettingsScreen()
        case let .settingsCategory(category):
            SettingsCategoryScreen(category: category)
        case let .settingsChoice(choice):
            SettingsChoiceScreen(choice: choice)
        case .legal(.acknowledgements):
            AcknowledgementsScreen()
        case let .legal(page):
            LegalTextScreen(page: page)
        case .diagnostics:
            DiagnosticsScreen()
        case let .playlist(id):
            PlaylistScreen(id: id)
        case let .musicSection(section):
            MusicSectionScreen(section: section, library: library,
                               selectedLibrary: Binding(get: { sectionLibraries[section] },
                                                        set: { sectionLibraries[section] = $0 }))
        }
    }
}

/// The system search field on the tab view, where it belongs there (`SearchPlacement.tabView`).
private struct TabViewSearch: ViewModifier {
    let query: SearchQuery
    let library: LibraryModel

    func body(content: Content) -> some View {
        if SearchPlacement.current == .tabView {
            content.searchField(query, library: library)
        } else {
            content
        }
    }
}

/// The first page of a tab, under the system's tab bar.
private struct TabRoot: View {
    let tab: MainTab
    let library: LibraryModel
    let search: SearchQuery
    @Binding var selectedLibrary: Library?

    var body: some View {
        page
            // The Search tab keeps the system's bar, for the search field where it's the page's own.
            #if !os(macOS)
            .hidesNavigationChrome(tab != .search)
            #endif
            .background(Palette.background)
    }

    @ViewBuilder
    private var page: some View {
        content
            #if os(macOS)
            // The tabs are in the window's toolbar; the page starts just below it.
            .environment(\.pageTopInset, PlatformActions.topBarHeight)
            #endif
    }

    @ViewBuilder
    private var content: some View {
        tabPage(tab)
    }

    @ViewBuilder
    private func tabPage(_ tab: MainTab) -> some View {
        switch tab {
        case .home:
            switch library.mode {
            case .watch: HomeScreen(library: library)
            case .listen: MusicHomeScreen(library: library)
            }
        case .playlists:
            // Sort and filter in the page's header on every device (the tab bar has no room).
            PlaylistsScreen(library: library, optionsInHeader: true)
        case .profile:
            ProfileScreen(library: library)
        case .search:
            SearchScreen(library: library, query: search)
        case .library:
            MusicLibraryScreen()
        case .switchMode:
            EmptyView()
        case .movies, .shows:
            if let type = tab.libraryType, let itemType = tab.itemType {
                let model = library.browseModel(of: type, listing: itemType, in: currentLibrary)
                BrowseScreen(model: model, title: currentLibrary?.title ?? tab.title,
                             optionsInHeader: true, libraries: libraries, selectedLibrary: $selectedLibrary,
                             pushed: false)
                    .id(ObjectIdentifier(model))
            }
        }
    }

    /// This tab's libraries (several servers, or several libraries of one kind).
    private var libraries: [Library] {
        guard let type = tab.libraryType else { return [] }
        return library.libraries.filter { $0.type == type }
    }

    /// The chosen library, while it still exists.
    private var currentLibrary: Library? {
        selectedLibrary.flatMap { libraries.contains($0) ? $0 : nil }
    }

}

extension LibraryModel {
    /// A library grid: one library, or every library of the kind merged.
    func browseModel(of type: ItemType, listing itemType: ItemType, in selected: Library?) -> BrowseModel {
        if let selected {
            return browseModel("library|\(selected.serverID)|\(selected.id)|\(itemType.rawValue)",
                               scope: .library(selected, listing: itemType))
        }
        return browseModel("all|\(type.rawValue)|\(itemType.rawValue)", scope: .allLibraries(ofType: type, listing: itemType))
    }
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

extension LibraryModel {
    /// Plays a title: a movie or episode straight away; a show or season from its next episode.
    func playTitle(_ item: MediaItem) {
        switch item.type {
        case .show, .season:
            Task {
                let detail = ItemDetailModel(id: item.id, library: self)
                await detail.load()
                await detail.ensureEpisodesLoaded()
                detail.play()
            }
        default:
            play(PlayRequest(item: item.id))
        }
    }
}

extension View {
    /// Apple TV: pictures and rows run under the TV's side and bottom overscan margins (the
    /// system's 80 pt sides otherwise show as black bars). Text and focusable content keep
    /// `metrics.screenMargin` (90 pt) from the screen edge, which is overscan-safe. Applied inside
    /// the navigation stack too: its pages get the safe area again from the system.
    @ViewBuilder
    func edgeToEdgeOnTV() -> some View {
        #if os(tvOS)
        ignoresSafeArea(.container, edges: [.horizontal, .bottom])
        #else
        self
        #endif
    }

    /// A tab's first page runs full-bleed with no system bar (owner, 2026-11-28); pushed pages
    /// show the system's bar and back button (`systemBackButton()`); Apple TV uses the remote's
    /// Back button. Mac: the window toolbar stays but shows nothing (no title, no
    /// background, no system back button). Hiding it took the close, minimize and full-screen
    /// buttons with it (owner, 2026-11-30: keep them).
    @ViewBuilder
    func hidesNavigationChrome(_ hidden: Bool = true) -> some View {
        #if os(macOS)
        toolbar(removing: .title)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .navigationBarBackButtonHidden(hidden)
        #else
        toolbarVisibility(hidden ? .hidden : .automatic, for: .navigationBar)
        #endif
    }
}

extension View {
    /// Every pushed page: the system's navigation bar and back button, so the system's back
    /// gestures work on every device (iPhone/iPad edge swipe, Mac trackpad and ⌘[) (owner,
    /// 2026-11-30). The bar floats over the page, which keeps the same room at the top.
    /// Apple TV: no bar; the remote's Back button.
    /// `systemBackButton()` on a pushed page; nothing on a tab's first page.
    @ViewBuilder
    func backButton(_ pushed: Bool) -> some View {
        if pushed { systemBackButton() } else { self }
    }

    @ViewBuilder
    func systemBackButton() -> some View {
        #if os(tvOS)
        hidesNavigationChrome()
        #else
        environment(\.pageTopInset, PlatformActions.backButtonClearance)
            #if os(iOS)
            // `.automatic` isn't enough: the tab's first page hid the bar, and that sticks.
            .toolbarVisibility(.visible, for: .navigationBar)
            #endif
        #endif
    }
}

extension View {
    /// Mac: measure from the window's top edge, not below the strip the window keeps for its
    /// (hidden) toolbar. Every top row uses it, so the tab bar, back buttons and the player's
    /// title row all sit at the same height.
    @ViewBuilder
    func macWindowTop() -> some View {
        #if os(macOS)
        ignoresSafeArea(.container, edges: .top)
        #else
        self
        #endif
    }
}

extension PlatformActions {
    /// How far a pushed page's own header starts below the top, to clear the back button.
    /// Where every top row starts (tab bar, back button, the player's title row).
    static var topRowInset: CGFloat {
        #if os(macOS)
        10 + windowTopInset
        #else
        4
        #endif
    }

    /// Height of a top row's content (the tab bar's pills and glass buttons).
    static let topRowHeight: CGFloat = 40

    /// How much of a page the window toolbar covers: none, it's solid and pages start below it
    /// (owner, 2026-11-30).
    static var toolbarHeight: CGFloat { 0 }

    /// A top row with its spacing above and below. Mac: a little room under the solid toolbar.
    static var topBarHeight: CGFloat {
        #if os(macOS)
        8
        #else
        topRowInset + topRowHeight + 14
        #endif
    }

    /// How far a pushed page's own header starts below the top, to clear the back button.
    static var backButtonClearance: CGFloat { topBarHeight }
}
