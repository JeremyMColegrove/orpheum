import DesignSystem
import Foundation
import LibraryStore
import MediaCore
import Observation
import os

/// The Home screen: a few featured titles for the hero, then rows the cache can answer on its
/// own (no server round trip, so Home shows at once, offline too): Continue Watching (titles in
/// progress and each recently played show's next episode, as Netflix does), Recently Added, then the rows `HomeRowPlanner` finds worth showing (Because You Watched,
/// collections, genres…; none on a small library).
@MainActor
@Observable
public final class HomeModel {
    public struct Row: Identifiable, Equatable, Sendable {
        public enum Kind: String, Sendable {
            case continueWatching, recentlyAddedMovies, recentlyAddedShows
            /// A row from `HomeRowPlanner`.
            case suggested
        }

        public enum Style: Sendable {
            /// 16:9 stills with progress: choosing one plays it.
            case landscape
            /// Posters: choosing one opens its page.
            case poster
            /// Square album covers: choosing one opens its page.
            case square
        }

        public let id: String
        public let kind: Kind
        public let title: String
        public let style: Style
        public let items: [MediaItem]

        public init(kind: Kind, id: String? = nil, title: String, style: Style, items: [MediaItem]) {
            self.kind = kind
            self.id = id ?? kind.rawValue
            self.title = title
            self.style = style
            self.items = items
        }
    }

    /// Featured titles, in order; the hero cycles through them.
    public private(set) var featured: [MediaItem] = []
    public private(set) var rows: [Row] = []
    public private(set) var hasLoaded = false
    /// The last read of the cache failed; Home says so (with Try Again) instead of "Nothing Here
    /// Yet". Nil once a read works.
    public private(set) var loadError: AlertContent?

    private let store: LibraryStore
    private let now: @Sendable () -> Date
    private var generation = 0
    /// Every planned row; only the first `loadedPlanCount` have their titles read (and are in `rows`).
    private var plan: [HomeRowPlanner.PlannedRow] = []
    private var loadedPlanCount = 0
    private var isLoadingMore = false
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Home")

    /// A show's next episode joins Continue Watching only if the show was played this recently.
    static let upNextWindow: TimeInterval = 60 * 24 * 3600
    static let rowLength = 24
    static let featuredCount = 6
    /// Planned rows read per page: a large library can plan hundreds, read as Home scrolls.
    static let rowsPerPage = 12

    public init(store: LibraryStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
    }

    public convenience init(library: LibraryModel) {
        self.init(store: library.store)
    }

    /// Reads every row again (call on appear and whenever `LibraryModel.revision` changes).
    public func reload() async {
        generation += 1
        let generation = generation
        do {
            async let inProgress = continueWatching()
            async let upNext = store.upNextEntries(since: now().addingTimeInterval(-Self.upNextWindow), limit: Self.rowLength)
            async let movies = recentlyAdded(.movie)
            async let shows = recentlyAddedShows()
            async let facts = store.titleFacts()
            let (started, next, newMovies, newShows) = try await (inProgress, upNext, movies, shows)
            let watching = Self.continueWatching(inProgress: started, upNext: next)
            let fixed = [
                Row(kind: .continueWatching, title: "Continue Watching", style: .landscape, items: watching),
                Row(kind: .recentlyAddedMovies, title: "Recently Added Movies", style: .poster, items: newMovies),
                Row(kind: .recentlyAddedShows, title: "New Episodes", style: .poster, items: newShows),
            ].filter { !$0.items.isEmpty }
            let newPlan = try await planRows(facts: facts, below: fixed)
            // Keep as many rows loaded as before (a sync mustn't shorten Home under the user).
            let count = min(newPlan.count, max(Self.rowsPerPage, loadedPlanCount))
            let suggested = try await readRows(newPlan.prefix(count))
            guard generation == self.generation else { return }
            plan = newPlan
            loadedPlanCount = count
            let newRows = fixed + suggested
            let newFeatured = Self.pickFeatured(from: newMovies + newShows, excluding: Set(watching.map(\.id)))
            // Assign only what changed: every assignment redraws Home, and most syncs change nothing here.
            if newRows != rows { rows = newRows }
            if newFeatured != featured { featured = newFeatured }
            if loadError != nil { loadError = nil }
            if !hasLoaded { hasLoaded = true }
        } catch {
            ErrorReporter.shared.record(error, context: "Home.reload", shown: rows.isEmpty)
            loadError = .forError(error)
            if !hasLoaded { hasLoaded = true }
        }
    }

    // MARK: Rows

    /// Whether more planned rows wait to be read (`loadMoreRows`).
    public var hasMoreRows: Bool { loadedPlanCount < plan.count }

    /// Reads the next page of planned rows (call when the last row shows).
    public func loadMoreRows() async {
        guard hasMoreRows, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let generation = generation
        let page = plan[loadedPlanCount..<min(plan.count, loadedPlanCount + Self.rowsPerPage)]
        do {
            let more = try await readRows(page)
            guard generation == self.generation else { return }
            loadedPlanCount = page.endIndex
            rows += more
        } catch {
            ErrorReporter.shared.record(error, context: "Home.loadMoreRows")
        }
    }

    /// Plans every suggested row (off the main thread: a large library takes tens of milliseconds
    /// on Apple TV). Continue Watching holds episodes, so their shows count as shown too.
    private func planRows(facts: [TitleFacts], below fixed: [Row]) async throws -> [HomeRowPlanner.PlannedRow] {
        let shown = fixed.map { row in row.items.map { $0.grandparentID ?? $0.id } }
        let now = now()
        return await Task.detached(priority: .userInitiated) {
            HomeRowPlanner(facts: facts, now: now).plan(shown: shown)
        }.value
    }

    /// Planned rows with their titles read from the cache in one go.
    private func readRows(_ planned: ArraySlice<HomeRowPlanner.PlannedRow>) async throws -> [Row] {
        guard !planned.isEmpty else { return [] }
        var unique: [ItemID] = []
        var seen = Set<ItemID>()
        for id in planned.flatMap(\.items) where seen.insert(id).inserted { unique.append(id) }
        let items = Dictionary(uniqueKeysWithValues: try await store.items(ids: unique).map { ($0.id, $0) })
        return planned.compactMap { row in
            let rowItems = row.items.compactMap { items[$0] }
            guard !rowItems.isEmpty else { return nil }
            let style: Row.Style = rowItems.allSatisfy { $0.type == .album || $0.type == .artist } ? .square : .poster
            return Row(kind: .suggested, id: row.id, title: row.title, style: style, items: rowItems)
        }
    }

    /// Titles in progress and next episodes in one row, most recently played first (a next
    /// episode by when its show was last played).
    static func continueWatching(inProgress: [MediaItem], upNext: [(item: MediaItem, playedAt: Date)]) -> [MediaItem] {
        let entries = inProgress.map { ($0, $0.lastPlayedAt ?? .distantPast) } + upNext.map { ($0.item, $0.playedAt) }
        // Stable: equal times keep in-progress titles first.
        let sorted = entries.enumerated().sorted { ($0.element.1, -$0.offset) > ($1.element.1, -$1.offset) }.map(\.element.0)
        return dedupe(sorted).prefix(rowLength).map(\.self)
    }

    private func continueWatching() async throws -> [MediaItem] {
        var filter = LibraryFilter()
        filter.types = [.movie, .episode]
        filter.watch = .inProgress
        filter.sort = LibrarySort(.lastPlayedAt, ascending: false)
        return Self.dedupe(try await store.items(matching: filter, limit: Self.rowLength))
    }

    private func recentlyAdded(_ type: ItemType) async throws -> [MediaItem] {
        var filter = LibraryFilter()
        filter.types = [type]
        filter.sort = LibrarySort(.addedAt, ascending: false)
        return Self.dedupe(try await store.items(matching: filter, limit: Self.rowLength * 2)).prefix(Self.rowLength).map(\.self)
    }

    /// Shows with the newest episodes, newest first.
    private func recentlyAddedShows() async throws -> [MediaItem] {
        Self.dedupe(try await store.recentlyAddedShows(limit: Self.rowLength * 2)).prefix(Self.rowLength).map(\.self)
    }

    /// Unwatched titles with a backdrop, those with a title logo first; never one already in Continue Watching.
    /// When that leaves none (a small library whose new titles are all started or watched), any of
    /// them with a backdrop: Home without its hero looks broken.
    static func pickFeatured(from candidates: [MediaItem], excluding: Set<ItemID>) -> [MediaItem] {
        let withBackdrop = candidates.filter { $0.backdrop != nil }
        let fresh = withBackdrop.filter { !excluding.contains($0.id) && !ItemText.isWatched($0) }
        return rankFeatured(fresh.isEmpty ? withBackdrop : fresh)
    }

    private static func rankFeatured(_ usable: [MediaItem]) -> [MediaItem] {
        let withLogo = usable.filter { $0.logo != nil }
        let withoutLogo = usable.filter { $0.logo == nil }
        // Interleave movies and shows (they arrive grouped), keeping each list's order.
        return Array(interleave(withLogo).prefix(featuredCount) + interleave(withoutLogo)).prefix(featuredCount).map(\.self)
    }

    private static func interleave(_ items: [MediaItem]) -> [MediaItem] {
        let movies = items.filter { $0.type != .show }, shows = items.filter { $0.type == .show }
        var result: [MediaItem] = []
        for index in 0..<max(movies.count, shows.count) {
            if index < movies.count { result.append(movies[index]) }
            if index < shows.count { result.append(shows[index]) }
        }
        return result
    }

    /// The same title on two servers shows once (as in browsing).
    static func dedupe(_ items: [MediaItem]) -> [MediaItem] {
        var seen = Set<String>()
        return items.filter { item in
            let keys = BrowseModel.matchKeys(item)
            defer { seen.formUnion(keys) }
            return keys.isDisjoint(with: seen)
        }
    }
}
