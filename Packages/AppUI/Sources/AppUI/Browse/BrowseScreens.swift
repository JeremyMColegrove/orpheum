import AppCore
import DesignSystem
import LibraryStore
import MediaCore
import SwiftUI

/// A poster grid over a `BrowseModel`. On a tab's first page (Apple TV, Mac) the sort and filter
/// menu sits at the far right of the top bar, so the header has nothing focusable and moving up
/// from the grid goes straight to whatever is above it. Pushed pages (a person's titles) and
/// iPhone, which have no top bar, keep the menu in the header.
struct BrowseScreen: View {
    enum Layout { case grid, songs }

    @State var model: BrowseModel
    let title: String
    var optionsInHeader = true
    var libraries: [Library] = []
    var selectedLibrary: Binding<Library?>?
    /// Posters, or a list of songs (Music's Songs page).
    var layout: Layout = .grid
    /// Opened from another page (a person's titles, Library's sections): the system's back
    /// button. A tab's first page (Movies, TV Shows) has none, and no bar.
    var pushed = true
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    @Environment(\.pageTopInset) private var pageTopInset

    var body: some View {
        Group {
            switch layout {
            case .grid:
                ScrollView {
                    VStack(alignment: .leading, spacing: metrics.rowSpacing * 0.6) {
                        header
                        PosterGrid(model: model)
                    }
                    .padding(.bottom, metrics.screenMarginVertical)
                }
                .scrollIndicators(.hidden)
            case .songs:
                // Rows of songs: one system list (see PageList).
                List {
                    header
                        .padding(.bottom, metrics.rowSpacing * 0.6)
                        .plainListRow(inset: 0)
                    SongList(model: model)
                    Color.clear.frame(height: metrics.screenMarginVertical).plainListRow(inset: 0)
                }
                .pageList()
            }
        }
        .reportsScrollOffset()
        .task(id: library.revision) { await model.reload() }
        .backButton(pushed)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: metrics.cardSpacing * 0.6) {
            Text(title).textRole(.title).lineLimit(1)
            if model.hasLoaded {
                Text("\(model.total)").textRole(.headline).foregroundStyle(Palette.textTertiary)
            }
            // What the menu has narrowed or reordered, as plain text (never a focus stop).
            if let summary = model.summary {
                Text(summary).textRole(.body).foregroundStyle(Palette.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if optionsInHeader {
                BrowseOptionsMenu(model: model, libraries: libraries, selectedLibrary: selectedLibrary, allTitle: title)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] }
            }
        }
        .padding(.horizontal, metrics.screenMargin)
        // Below the Mac's back button on pushed pages (a person's titles).
        .padding(.top, metrics.screenMarginVertical * 0.5 + pageTopInset)
        .focusGroup()
    }
}

/// What a search covers. Each mode searches only its own kinds (owner, 2026-11-30): Watch's All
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

    /// All's shelves, in a fixed order (owner, M8) so they don't move as you type; music in the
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
    /// an iPhone); iPhone's, pinned open under the page's bar (owner, 2026-12-03: the tab view's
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

struct PosterGrid: View {
    let model: BrowseModel
    @Environment(\.metrics) private var metrics

    var body: some View {
        if !model.hasLoaded {
            // The grid's own columns and spacing, so the first page drops in without moving anything.
            LazyVGrid(columns: columns, spacing: metrics.cardSpacing * 1.4) {
                ForEach(0..<18, id: \.self) { _ in SkeletonCard() }
            }
            .padding(.horizontal, metrics.screenMargin)
            .accessibilityLabel("Loading")
        } else if model.items.isEmpty, let error = model.loadError {
            ErrorPanel(error) { Task { await model.reload() } }
                .frame(minHeight: 360)
        } else if model.items.isEmpty {
            let text = model.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            Group {
                if !text.isEmpty {
                    StatusPanel(systemImage: "magnifyingglass", title: "No Results",
                                message: model.options.isFiltered
                                    ? "Nothing matches \u{201C}\(text)\u{201D} with these filters."
                                    : "Nothing matches \u{201C}\(text)\u{201D}.")
                } else if model.options.isFiltered {
                    StatusPanel(systemImage: "line.3.horizontal.decrease.circle", title: "No Matches",
                                message: "No titles match these filters.")
                } else {
                    StatusPanel(systemImage: "tray", title: "Nothing Here Yet",
                                message: "Titles appear here once the library has synced.")
                }
            }
            .frame(minHeight: 360)
        } else {
            LazyVGrid(columns: columns, spacing: metrics.cardSpacing * 1.4) {
                ForEach(Indexed(model.items), id: \.element.id) { row in
                    PosterLink(item: row.element)
                        .task { await model.itemAppeared(at: row.index) }
                }
            }
            .padding(.horizontal, metrics.screenMargin)
            .focusGroup()
        }
    }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: metrics.posterWidth, maximum: metrics.posterWidth * 1.3), spacing: metrics.cardSpacing, alignment: .top)]
    }
}

/// A poster for any cached item.
struct ItemPoster: View {
    let item: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        let square = item.type == .artist || item.type == .album || item.type == .track
        PosterCard(
            title: item.title,
            caption: caption,
            // A track without a picture of its own shows its artist's (unverified: tracks' thumbs).
            imageURL: library.imageURL(item.primaryImage ?? (item.type == .track ? item.grandparentImage : nil), serverID: item.id.serverID, width: metrics.pixels(320), height: metrics.pixels(square ? 320 : 480)),
            progress: ItemText.progress(item),
            unwatched: isUnwatched,
            unwatchedCount: unwatchedCount,
            aspectRatio: square ? 1 : Theme.posterAspectRatio,
            maxPixelSize: 480
        )
    }

    private var caption: String? {
        switch item.type {
        case .show:
            item.childCount.map { $0 == 1 ? "1 season" : "\($0) seasons" } ?? item.year.map(String.init)
        case .album:
            item.parentTitle
        case .track:
            item.grandparentTitle ?? item.parentTitle
        default:
            item.year.map(String.init)
        }
    }

    private var isUnwatched: Bool {
        switch item.type {
        case .movie, .episode: !item.isWatched && ItemText.progress(item) == nil
        case .show, .season: (item.leafCount ?? 0) > (item.viewedLeafCount ?? 0)
        default: false
        }
    }

    private var unwatchedCount: Int? {
        guard item.type == .show || item.type == .season, let leaves = item.leafCount else { return nil }
        return leaves - (item.viewedLeafCount ?? 0)
    }
}

// MARK: Sort and filter

/// One round glass button holding library, sort and filters (owner, 2026-11-29: kept out of the
/// page so it never interrupts focus). The icon fills in while anything narrows the grid.
struct BrowseOptionsMenu: View {
    let model: BrowseModel
    /// Tabs with several libraries of their kind: pick one, or all of them merged.
    var libraries: [Library] = []
    var selectedLibrary: Binding<Library?>?
    var allTitle = ""
    @Environment(LibraryModel.self) private var library

    private static let decades = Array(stride(from: 2020, through: 1920, by: -10))

    var body: some View {
        @Bindable var model = model
        let searching = !model.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        GlassMenu(round: true) {
            if let selectedLibrary, libraries.count > 1 {
                Section("Library") {
                    Picker("Library", selection: Binding(
                        get: { selectedLibrary.wrappedValue?.menuKey },
                        set: { key in selectedLibrary.wrappedValue = libraries.first { $0.menuKey == key } }
                    )) {
                        Text("All \(allTitle)").tag(String?.none)
                        ForEach(libraries, id: \.menuKey) { lib in
                            Text(serverCount > 1 ? "\(lib.title) — \(library.serverName(lib.serverID) ?? "")" : lib.title)
                                .tag(Optional(lib.menuKey))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
            Section("Sort By") {
                Picker("Sort By", selection: Binding(
                    get: { model.options.sort ?? (searching ? nil : .title) },
                    set: { model.options.sort = $0 }
                )) {
                    if searching { Text("Best Match").tag(BrowseOptions.Sort?.none) }
                    ForEach(BrowseOptions.Sort.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                if let sort = model.options.sort ?? (searching ? nil : .title) {
                    Picker("Order", selection: Binding(
                        get: { model.options.ascending ?? (sort == .title) },
                        set: { model.options.ascending = $0 }
                    )) {
                        Text(sort.orderTitle(ascending: true)).tag(true)
                        Text(sort.orderTitle(ascending: false)).tag(false)
                    }
                }
            }
            Section("Show") {
                Picker("Show", selection: $model.options.watch) {
                    Text("Everything").tag(BrowseOptions.Watch?.none)
                    ForEach(BrowseOptions.Watch.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Section("Quality") {
                ForEach(BrowseOptions.Quality.allCases, id: \.self) { quality in
                    Toggle(quality.title, isOn: Binding(
                        get: { model.options.qualities.contains(quality) },
                        set: { on in
                            if on { model.options.qualities.insert(quality) } else { model.options.qualities.remove(quality) }
                        }
                    ))
                }
            }
            Section {
                Picker("Genre", selection: $model.options.genre) {
                    Text("Any Genre").tag(String?.none)
                    ForEach(model.genres, id: \.self) { Text($0).tag(Optional($0)) }
                }
                Picker("Decade", selection: $model.options.decade) {
                    Text("Any Decade").tag(Int?.none)
                    ForEach(Self.decades, id: \.self) { Text("\(String($0))s").tag(Optional($0)) }
                }
            }
            if model.options.isFiltered || model.options.sort != nil {
                Section {
                    Button("Reset Sort and Filters", systemImage: "arrow.counterclockwise") {
                        model.options = BrowseOptions()
                    }
                }
            }
        } label: {
            GlassIcon("Sort and Filter", systemImage: model.options.isFiltered
                      ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
        .help("Sort and Filter")
    }

    private var serverCount: Int { Set(libraries.map(\.serverID)).count }
}

extension BrowseOptions.Sort {
    /// The two directions in words that fit the field ("Newest First", not "Descending").
    func orderTitle(ascending: Bool) -> String {
        switch self {
        case .title: ascending ? "A to Z" : "Z to A"
        case .recentlyAdded, .year, .releaseDate, .lastPlayed: ascending ? "Oldest First" : "Newest First"
        case .rating: ascending ? "Lowest First" : "Highest First"
        case .duration: ascending ? "Shortest First" : "Longest First"
        }
    }
}

extension BrowseModel {
    /// The search text, filters and sort in force, for the grid's header ("“nolan” · Unwatched ·
    /// 4K · Year, Newest First"); nil when it shows everything in its usual order.
    var summary: String? {
        var parts: [String] = []
        let text = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { parts.append("\u{201C}\(text)\u{201D}") }
        if let watch = options.watch { parts.append(watch.title) }
        parts += BrowseOptions.Quality.allCases.filter(options.qualities.contains).map(\.title)
        if let genre = options.genre { parts.append(genre) }
        if let decade = options.decade { parts.append("\(String(decade))s") }
        if let sort = options.sort {
            let ascending = options.ascending ?? (sort == .title)
            if !(sort == .title && ascending && text.isEmpty) {
                parts.append("\(sort.title), \(sort.orderTitle(ascending: ascending))")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

private extension Library {
    /// Unique across servers (two servers can both have library "1").
    var menuKey: String { "\(serverID)|\(id)" }
}

/// An array's elements with their positions, for a `ForEach` that needs both: a view over the
/// array, not a copy, so a long list isn't rebuilt each time it changes.
struct Indexed<Element>: RandomAccessCollection {
    struct Row {
        let index: Int
        let element: Element
    }

    let base: [Element]

    init(_ base: [Element]) {
        self.base = base
    }

    var startIndex: Int { base.startIndex }
    var endIndex: Int { base.endIndex }
    subscript(position: Int) -> Row { Row(index: position, element: base[position]) }
}
