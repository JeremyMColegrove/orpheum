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
            maxPixelSize: 480,
            downloaded: library.downloadedIDs.contains(item.id)
        )
        // Without its server only its page opens: dimmed, but still there to look at.
        .opacity(library.canPlay(item) ? 1 : Theme.unavailableOpacity)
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

/// One round glass button holding library, sort and filters (kept out of the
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
                if library.downloads != nil {
                    Toggle("Downloaded", isOn: $model.options.downloaded)
                }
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
        if options.downloaded { parts.append("Downloaded") }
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
