import AppCore
import DesignSystem
import LibraryStore
import MediaCore
import SwiftUI

/// What a search covers. Each mode searches only its own kinds: Watch's All
/// is movies and shows, Listen's is artists, albums and songs. The page, its layout and its
/// results are the same in both; only these scopes differ.
enum SearchScope: String, CaseIterable, Hashable {
    case all, movies, shows
    case music, songs, albums, artists

    /// The scope a tab's search button opens with: the tab's own kind, else its mode's All.
    init(tab: MainTab, mode: AppMode) {
        self = switch tab {
        case .movies: .movies
        case .shows: .shows
        case .profile, .home, .playlists, .library, .search, .switchMode: mode == .watch ? .all : .music
        }
    }

    var mode: AppMode {
        switch self {
        case .all, .movies, .shows: .watch
        case .music, .songs, .albums, .artists: .listen
        }
    }

    var title: String {
        switch self {
        case .all, .music: "All"
        case .movies: "Movies"
        case .shows: "TV Shows"
        case .songs: "Songs"
        case .albums: "Albums"
        case .artists: "Artists"
        }
    }

    /// What the search field says before anything is typed.
    var prompt: String {
        mode == .watch ? "Titles, people, characters" : "Songs, albums, artists"
    }

    /// The kind of library the scope needs (nil: All, always offered).
    private var libraryType: ItemType? {
        switch self {
        case .all, .music: nil
        case .movies: .movie
        case .shows: .show
        case .songs, .albums, .artists: .artist
        }
    }

    var isAll: Bool { self == .all || self == .music }

    private var filter: LibraryFilter {
        var filter = LibraryFilter.search
        filter.types = switch self {
        case .all: [.movie, .show]
        case .movies: [.movie]
        case .shows: [.show]
        case .music: [.artist, .album, .track]
        case .songs: [.track]
        case .albums: [.album]
        case .artists: [.artist]
        }
        return filter
    }

    /// How many of each kind All shows (a shelf per kind).
    static let shelfLimit = 30

    /// All's shelves, in a fixed order so they don't move as you type; music in the
    /// order you'd look for it. Each mode's All has only its own kinds; empty kinds are left out.
    static let shelves: [(ItemType, String)] = [(.movie, "Movies"), (.show, "TV Shows"), (.artist, "Artists"),
                                                (.album, "Albums"), (.track, "Songs")]

    /// One model per scope, kept for the session (its sort and filters too). All reads the best of
    /// each kind at once, so a big music library's songs can't crowd out the albums.
    @MainActor func model(in library: LibraryModel) -> BrowseModel {
        library.browseModel("search|\(rawValue)", scope: filter, perTypeLimit: isAll ? Self.shelfLimit : nil,
                            needsSearchText: true)
    }

    /// The scopes worth offering in the mode in use: its All, plus each kind it has a library of.
    @MainActor static func available(in library: LibraryModel) -> [SearchScope] {
        let types = Set(library.libraries.map(\.type))
        return allCases.filter { scope in
            scope.mode == library.mode && (scope.libraryType.map(types.contains) ?? true)
        }
    }
}

/// What's typed in the search field and the scope picked for it. The shell owns it: the field
/// may be the tab view's (`SearchPlacement`), above the Search page.
@MainActor @Observable
final class SearchQuery {
    var text = ""
    var scope: SearchScope
    /// Bumped by Return (the keyboard's Search key): search now, without waiting for a pause.
    var submitted = 0
    /// Mac: bumped by View → Search (⌘F) to focus the Search tab's field.
    var focusRequest = 0

    init(mode: AppMode) {
        scope = SearchScope(tab: .search, mode: mode)
    }
}

/// Where the search field goes.
enum SearchPlacement {
    /// iPad on iOS 26: the system's, on the tab view; the system's search tab turns into the field.
    case tabView
    /// The Search page's own system field: Apple TV's full-screen keyboard (dictation, typing from
    /// an iPhone); iPhone's, pinned open under the page's bar (the tab view's
    /// field sat at the top, collapsed under the bar until the page was pulled down); iOS 18–25's
    /// search bar on iPad (a tab view's field would show in every tab's bar).
    case page
    /// Mac: the Search tab's page has our own large glass field and scope pills (`MacSearchHeader`).
    case macPage

    @MainActor static var current: SearchPlacement {
        #if os(tvOS)
        return .page
        #elseif os(macOS)
        return .macPage
        #else
        if UIDevice.current.userInterfaceIdiom == .phone { return .page }
        if #available(iOS 26, *) { return .tabView }
        return .page
        #endif
    }
}

extension View {
    /// The system search field for `query`, with the mode's scopes (the system's scope bar).
    func searchField(_ query: SearchQuery, library: LibraryModel) -> some View {
        modifier(SearchField(query: query, library: library))
    }
}

private struct SearchField: ViewModifier {
    @Bindable var query: SearchQuery
    let library: LibraryModel

    func body(content: Content) -> some View {
        let scopes = SearchScope.available(in: library)
        content
            #if os(iOS)
            // The Search page's own field (`SearchPlacement.page`) always shown, never collapsed
            // under the bar.
            .searchable(text: $query.text,
                        placement: SearchPlacement.current == .page ? .navigationBarDrawer(displayMode: .always) : .automatic,
                        prompt: query.scope.prompt)
            #else
            .searchable(text: $query.text, prompt: query.scope.prompt)
            #endif
            .searchScopes($query.scope) {
                if scopes.count > 1 {
                    ForEach(scopes, id: \.self) { Text($0.title).tag($0) }
                }
            }
            .onSubmit(of: .search) { query.submitted += 1 }
    }
}

/// The search page, the same in Watch and Listen: the results for the query, in the scope picked
/// in the field's scope bar (Mac: our field and scope pills above the results). See `SearchPlacement`.
struct SearchScreen: View {
    let library: LibraryModel
    let query: SearchQuery
    /// The scope whose results are on screen: it follows the query's scope once that scope's
    /// results for the current text are read, so a scope change never flashes its old results.
    @State private var shownScope: SearchScope
    @State private var lastSubmitted = 0

    init(library: LibraryModel, query: SearchQuery) {
        self.library = library
        self.query = query
        _shownScope = State(initialValue: query.scope)
    }

    var body: some View {
        page
        // Clearing shows at once; typed text waits for a pause (a new letter cancels the wait):
        // 350 ms from three characters, 1.5 s for one or two (SearchPause). Return searches now.
        .task(id: TextRequest(text: query.text, submitted: query.submitted)) {
            let typed = query.text
            let submitted = query.submitted
            if shownScope.model(in: library).searchText != typed, submitted == lastSubmitted, let pause = SearchPause.delay(for: typed) {
                do { try await Task.sleep(for: pause) } catch { return }
            }
            lastSubmitted = submitted
            // The scopes as they are now, not when typing started: a scope change during the
            // pause must get this text too.
            shownScope.model(in: library).searchText = typed
            if query.scope != shownScope { query.scope.model(in: library).searchText = typed }
        }
        // A new scope: read its results first, then swap them in.
        .task(id: query.scope) {
            let scope = query.scope
            guard scope != shownScope else { return }
            let next = scope.model(in: library)
            next.searchText = shownScope.model(in: library).searchText
            // Another reload (started by the text change) may win the race; read until current.
            for _ in 0..<3 where !next.isCurrent {
                await next.reload()
            }
            guard !Task.isCancelled else { return }
            withAnimation(.smooth(duration: 0.25)) { shownScope = scope }
        }
        // Mac: the field was cleared, which takes this page away before the text reaches the
        // results; clear them so the next search doesn't start on these.
        .onDisappear {
            guard query.text.isEmpty else { return }
            shownScope.model(in: library).searchText = ""
            query.scope.model(in: library).searchText = ""
        }
    }

    @ViewBuilder
    private var page: some View {
        let results = SearchResults(model: shownScope.model(in: library), grouped: shownScope.isAll)
        switch SearchPlacement.current {
        case .tabView:
            results
        case .page:
            results.searchField(query, library: library)
        case .macPage:
            #if os(macOS)
            SearchResults(model: shownScope.model(in: library), grouped: shownScope.isAll) {
                MacSearchHeader(query: query, scopes: SearchScope.available(in: library))
            }
            #else
            results
            #endif
        }
    }

    private struct TextRequest: Equatable {
        let text: String
        let submitted: Int
    }
}

/// Search results. One kind: a poster grid. Every kind: a shelf per kind, ordered by each kind's
/// best match, so the likeliest title is always in the first row.
struct SearchResults<Header: View>: View {
    let model: BrowseModel
    let grouped: Bool
    /// Scrolls with the results (the Mac's search field).
    let header: Header
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    @Environment(\.pageTopInset) private var pageTopInset

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: metrics.rowSpacing * 0.6) {
                header
                if model.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    StatusPanel(systemImage: "magnifyingglass", title: "Search Your Libraries",
                                message: "Find movies, shows and music on all your servers by title, cast, character or plot.")
                        .frame(minHeight: 360)
                } else if grouped && model.hasLoaded && !model.items.isEmpty {
                    ForEach(groups) { group in
                        Shelf(group.title, data: group.items, cardWidth: metrics.posterWidth) { item in
                            PosterLink(item: item)
                        }
                    }
                } else {
                    PosterGrid(model: model)
                }
            }
            // New results settle in rather than snapping.
            .animation(.smooth(duration: 0.3), value: model.items.map(\.id))
            .padding(.top, metrics.screenMarginVertical * 0.5 + pageTopInset)
            .padding(.bottom, metrics.screenMarginVertical)
        }
        .scrollIndicators(.hidden)
        .reportsScrollOffset()
        .task(id: library.revision) { await model.reload() }
    }

    init(model: BrowseModel, grouped: Bool, @ViewBuilder header: () -> Header) {
        self.model = model
        self.grouped = grouped
        self.header = header()
    }

    private struct ResultGroup: Identifiable {
        let title: String
        let items: [MediaItem]
        var id: String { title }
    }

    private var groups: [ResultGroup] {
        let byType = Dictionary(grouping: model.items, by: \.type)
        return SearchScope.shelves.compactMap { type, title in
            guard let items = byType[type], !items.isEmpty else { return nil }
            return ResultGroup(title: title, items: items)
        }
    }
}

extension SearchResults where Header == EmptyView {
    init(model: BrowseModel, grouped: Bool) {
        self.init(model: model, grouped: grouped) { EmptyView() }
    }
}
