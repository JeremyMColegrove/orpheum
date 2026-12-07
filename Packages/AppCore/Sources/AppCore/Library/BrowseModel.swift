import DesignSystem
import Foundation
import LibraryStore
import MediaCore
import Observation
import os

/// A grid of cached items: a library, every library of one kind, a person's titles, or search
/// results. Reads the cache in pages as the grid scrolls; re-reads when the cache changes.
///
/// The same title on several servers (matched by catalogue ID) shows once; its detail page
/// offers every copy.
@MainActor
@Observable
public final class BrowseModel {
    /// The fixed part of the filter (which library, which types); `options` adds the user's choices.
    public let scope: LibraryFilter
    public var options = BrowseOptions() {
        didSet { if options != oldValue { Task { await reload() } } }
    }
    /// Search text, combined with the scope (the search screen).
    public var searchText = "" {
        didSet { if searchText != oldValue { Task { await reload() } } }
    }

    public private(set) var items: [MediaItem] = []
    /// Matches in the cache (before merging copies on several servers).
    public private(set) var total = 0
    public private(set) var hasLoaded = false
    /// The last read of the cache failed; the grid says so (with Try Again) instead of an empty
    /// state. Nil once a read works.
    public private(set) var loadError: AlertContent?
    public private(set) var genres: [String] = []

    private let store: LibraryStore
    private let pageSize: Int
    /// Search results a shelf per kind: the best this many of each kind, read once (no pages).
    public let perTypeLimit: Int?
    /// A search model: reads nothing until there is search text.
    public let needsSearchText: Bool
    private var genresLoaded = false
    private var loadedRows = 0
    /// The filter `items` was read with.
    private var loadedFilter: LibraryFilter?
    private var seen: Set<String> = []
    private var generation = 0
    private var loadingMore = false
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Browse")

    public init(scope: LibraryFilter, store: LibraryStore, pageSize: Int = 120, perTypeLimit: Int? = nil,
                needsSearchText: Bool = false) {
        self.scope = scope
        self.store = store
        self.pageSize = pageSize
        self.perTypeLimit = perTypeLimit
        self.needsSearchText = needsSearchText
    }

    /// What's downloaded, with the shows, seasons, albums and artists holding it (the library keeps
    /// it current): what the Downloaded filter lists.
    var downloadedItems: Set<ItemID> = [] {
        didSet { if options.downloaded, downloadedItems != oldValue { Task { await reload() } } }
    }

    public var filter: LibraryFilter {
        var filter = options.apply(to: scope)
        if options.downloaded { filter.onlyItems = downloadedItems }
        let text = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            filter.text = text
            if options.sort == nil { filter.sort = .relevance }
        }
        return filter
    }

    /// `items` were read with the current scope, options and search text (not an earlier one's).
    public var isCurrent: Bool { hasLoaded && loadedFilter == filter }

    /// Reads the first page again (filters changed, or the cache did).
    public func reload() async {
        generation += 1
        let generation = generation
        let filter = filter
        // The same filter again (the cache changed): re-read everything already shown, so a
        // scrolled grid keeps its place. A new filter starts again from the first page.
        let cacheChanged = filter == loadedFilter
        let limit = cacheChanged ? max(pageSize, loadedRows) : pageSize
        if needsSearchText, filter.text == nil {
            loadedFilter = filter
            loadedRows = 0
            seen = []
            if total != 0 { total = 0 }
            if !items.isEmpty { items = [] }
            if !hasLoaded { hasLoaded = true }
            return
        }
        do {
            // Count and page in one pass over the search index.
            let page = if let perTypeLimit {
                try await store.pagePerType(matching: filter, limit: perTypeLimit)
            } else {
                try await store.page(matching: filter, limit: limit, offset: 0)
            }
            guard generation == self.generation else { return }
            loadedFilter = filter
            loadedRows = page.items.count
            seen = []
            let merged = merge(page.items)
            // Assign only what changed: each assignment redraws the grid.
            if page.total != total { total = page.total }
            if merged != items { items = merged }
            if loadError != nil { loadError = nil }
            if !hasLoaded { hasLoaded = true }
            // The scope's genres don't depend on the text or the options: read them once, and
            // again when the cache changes (not while a genre is picked, so the menu holds still).
            if !genresLoaded || (cacheChanged && options.genre == nil) {
                genresLoaded = true
                do {
                    let found = try await store.genres(matching: scope)
                    if found != genres { genres = found }
                } catch {
                    // Only the genre menu goes without; the grid is fine. Read again next time.
                    genresLoaded = false
                    ErrorReporter.shared.record(error, context: "Browse.genres")
                }
            }
        } catch {
            ErrorReporter.shared.record(error, context: "Browse.reload", shown: items.isEmpty)
            loadError = .forError(error)
            if !hasLoaded { hasLoaded = true }
        }
    }

    /// Call as items appear: reads the next page when `item` is near the end. Searches `items`
    /// for it; lists that know the row's position call `itemAppeared(at:)` instead.
    public func itemAppeared(_ item: MediaItem) async {
        guard let index = items.lastIndex(where: { $0.id == item.id }) else { return }
        await itemAppeared(at: index)
    }

    /// Call as the row at `index` of `items` appears: reads the next page when it's near the end.
    /// No search, so it stays cheap however many rows are loaded.
    public func itemAppeared(at index: Int) async {
        guard perTypeLimit == nil, !loadingMore, loadedRows < total,
              index >= items.count - min(24, max(1, pageSize / 2)) else { return }
        loadingMore = true
        defer { loadingMore = false }
        let generation = generation
        do {
            let rows = try await store.items(matching: filter, limit: pageSize, offset: loadedRows)
            guard generation == self.generation else { return }
            loadedRows += rows.count
            items += merge(rows)
            if rows.isEmpty { total = loadedRows }
        } catch {
            // The next row to appear asks again.
            ErrorReporter.shared.record(error, context: "Browse.nextPage")
        }
    }

    /// Drops rows that are another server's copy of a title already shown.
    private func merge(_ rows: [MediaItem]) -> [MediaItem] {
        rows.filter { item in
            let keys = Self.matchKeys(item)
            defer { seen.formUnion(keys) }
            return keys.isDisjoint(with: seen)
        }
    }

    static func matchKeys(_ item: MediaItem) -> Set<String> {
        var keys = Set(item.externalIDs.map { "\(item.type.rawValue)|\($0)" })
        keys.insert("id|\(item.id)")
        return keys
    }
}

/// The user's sort and filter choices in a grid.
public struct BrowseOptions: Equatable, Sendable {
    public enum Sort: String, CaseIterable, Sendable {
        case title, recentlyAdded, year, releaseDate, rating, duration, lastPlayed

        public var title: String {
            switch self {
            case .title: "Title"
            case .recentlyAdded: "Date Added"
            case .year: "Year"
            case .releaseDate: "Release Date"
            case .rating: "Rating"
            case .duration: "Duration"
            case .lastPlayed: "Last Played"
            }
        }

        /// The natural direction: A→Z, newest first, best first, longest first.
        var defaultAscending: Bool {
            switch self {
            case .title: true
            default: false
            }
        }
    }

    public enum Watch: String, CaseIterable, Sendable {
        case unwatched, inProgress, watched

        public var title: String {
            switch self {
            case .unwatched: "Unwatched"
            case .inProgress: "In Progress"
            case .watched: "Watched"
            }
        }
    }

    public enum Quality: String, CaseIterable, Sendable {
        case uhd4K, hdr, dolbyVision, atmos

        public var title: String {
            switch self {
            case .uhd4K: "4K"
            case .hdr: "HDR"
            case .dolbyVision: "Dolby Vision"
            case .atmos: "Atmos"
            }
        }
    }

    /// nil: the scope's default (title, or relevance when searching).
    public var sort: Sort?
    public var ascending: Bool?
    public var watch: Watch?
    public var genre: String?
    /// First year of a decade (1990).
    public var decade: Int?
    public var qualities: Set<Quality> = []
    /// Only what's downloaded to this device.
    public var downloaded = false

    public init() {}

    public var isFiltered: Bool { watch != nil || genre != nil || decade != nil || !qualities.isEmpty || downloaded }

    func apply(to scope: LibraryFilter) -> LibraryFilter {
        var filter = scope
        if let sort {
            let ascending = ascending ?? sort.defaultAscending
            filter.sort = switch sort {
            case .title: LibrarySort(.title, ascending: ascending)
            case .recentlyAdded: LibrarySort(.addedAt, ascending: ascending)
            case .year: LibrarySort(.year, ascending: ascending)
            case .releaseDate: LibrarySort(.releaseDate, ascending: ascending)
            case .rating: LibrarySort(.audienceRating, ascending: ascending)
            case .duration: LibrarySort(.duration, ascending: ascending)
            case .lastPlayed: LibrarySort(.lastPlayedAt, ascending: ascending)
            }
        }
        filter.watch = switch watch {
        case .unwatched: .unwatched
        case .inProgress: .inProgress
        case .watched: .watched
        case nil: scope.watch
        }
        if let genre { filter.genres = [genre] }
        if let decade { filter.decade = decade }
        if qualities.contains(.uhd4K) { filter.resolutions = [.uhd4K, .uhd8K] }
        if qualities.contains(.dolbyVision) {
            filter.dynamicRanges = [.dolbyVision]
        } else if qualities.contains(.hdr) {
            filter.dynamicRanges = DynamicRangeKind.allHDR
        }
        if qualities.contains(.atmos) { filter.atmos = true }
        return filter
    }
}

public extension LibraryFilter {
    /// One library's top-level items (movies, shows, artists).
    /// `listing`: another kind of item in it (a music library's albums or songs).
    static func library(_ library: Library, listing: ItemType? = nil) -> LibraryFilter {
        var filter = LibraryFilter()
        filter.libraries = [LibraryRef(library)]
        filter.types = [listing ?? library.type]
        filter.sort = .title
        return filter
    }

    /// Every library of a kind, on every server (merged browsing).
    static func allLibraries(ofType type: ItemType, listing: ItemType? = nil) -> LibraryFilter {
        var filter = LibraryFilter()
        filter.libraryTypes = [type]
        filter.types = [listing ?? type]
        filter.sort = .title
        return filter
    }

    /// A cast member's, director's or writer's titles.
    static func person(_ name: String) -> LibraryFilter {
        var filter = LibraryFilter()
        filter.person = name
        filter.types = [.movie, .show]
        filter.sort = LibrarySort(.year, ascending: false)
        return filter
    }

    /// The search screen: titles and tracks, not episodes or seasons (a show's page lists its
    /// episodes; they aren't in the search index).
    static var search: LibraryFilter {
        var filter = LibraryFilter()
        filter.types = [.movie, .show, .artist, .album, .track]
        return filter
    }
}

/// How long typing must pause before the results change. Short text waits longer,
/// since one or two letters match most of a library and are usually on the way to more; Enter
/// searches at once.
public enum SearchPause {
    /// Text this long or longer searches after the short pause.
    public static let minimumLength = 3
    public static let short: Duration = .milliseconds(350)
    public static let long: Duration = .milliseconds(1_500)

    /// nil: change the results now (the text was cleared).
    public static func delay(for text: String) -> Duration? {
        let length = text.trimmingCharacters(in: .whitespacesAndNewlines).count
        if length == 0 { return nil }
        return length < minimumLength ? long : short
    }
}
