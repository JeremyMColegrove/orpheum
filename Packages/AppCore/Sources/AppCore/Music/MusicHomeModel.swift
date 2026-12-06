import DesignSystem
import Foundation
import LibraryStore
import MediaCore
import Observation
import os

/// The Music tab's home, songs first: a hero (On Repeat, then new albums), then Recently Played,
/// Mixes for You, Your Top Songs, Recently Added, the artists played lately, Forgotten Favourites
/// and album rows (genres, decades, an artist's albums). Everything comes from the cache, so it
/// shows at once and offline, like Home.
///
/// Mixes are the planner's album rows (`HomeRowPlanner` with `includesMusic`) turned into songs:
/// "Rock Albums" becomes the Rock Mix, those albums' songs shuffled.
@MainActor
@Observable
public final class MusicHomeModel {
    /// What the hero shows: a mix of songs (On Repeat) or an album.
    public struct Featured: Identifiable, Equatable, Sendable {
        public let id: String
        /// "On Repeat", "New Album".
        public let eyebrow: String
        public let title: String
        /// The artist and year of an album; what a mix is.
        public let subtitle: String?
        /// The album whose cover, backdrop and colours the hero shows (and whose page it opens).
        public let album: MediaItem
        /// A mix's songs, in order; nil for an album (which plays as itself).
        public let songs: [MediaItem]?
    }

    /// Songs picked by a theme (an album row's albums), played shuffled.
    public struct Mix: Identifiable, Equatable, Sendable {
        public let id: String
        public let title: String
        /// Who's in it: "Lantern Coast, Ida Wren and more", or an artist mix's album count.
        public let subtitle: String
        /// The albums whose songs make the mix, the first four drawn as its cover.
        public let albums: [ItemID]
        /// The first albums, for the cover.
        public let covers: [MediaItem]
    }

    public struct Row: Identifiable, Equatable, Sendable {
        public enum Content: Equatable, Sendable {
            /// Songs in columns; `ranked` numbers them. Choosing one plays the row from there.
            case songs([MediaItem], ranked: Bool)
            case albums([MediaItem])
            case artists([MediaItem])
            case mixes([Mix])
        }

        public let id: String
        public let title: String
        public let subtitle: String?
        public let content: Content

        public init(id: String, title: String, subtitle: String? = nil, content: Content) {
            self.id = id
            self.title = title
            self.subtitle = subtitle
            self.content = content
        }

        var isEmpty: Bool {
            switch content {
            case let .songs(items, _): items.isEmpty
            case let .albums(items), let .artists(items): items.isEmpty
            case let .mixes(mixes): mixes.isEmpty
            }
        }
    }

    public private(set) var featured: [Featured] = []
    public private(set) var rows: [Row] = []
    public private(set) var hasLoaded = false
    /// The last read of the cache failed; the screen says so (with Try Again) rather than showing
    /// an empty page as if nothing had synced. Nil once a read works.
    public private(set) var loadError: AlertContent?

    private let store: LibraryStore
    private let now: @Sendable () -> Date
    /// Bumped by every listening read: only the latest one publishes.
    private var generation = 0
    /// Bumped by every library read (`reload`): only the latest one keeps its rows. Separate, so a
    /// listening refresh during a reload doesn't throw the reload's new library rows away.
    private var libraryGeneration = 0
    /// The rows that don't depend on listening (mixes, recently added, album rows), kept between
    /// `reloadListening` calls.
    private var libraryRows: LibraryRows?
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.MusicHome")

    nonisolated static let rowLength = 24
    nonisolated static let onRepeatLength = 50
    /// On Repeat leads the hero once this many songs have been played in its window.
    nonisolated static let onRepeatMinimum = 8
    nonisolated static let onRepeatWindow: TimeInterval = 30 * 24 * 3600
    /// Forgotten Favourites: played this often, but not within this long.
    nonisolated static let forgottenPlays = 3
    nonisolated static let forgottenAfter: TimeInterval = 180 * 24 * 3600
    nonisolated static let featuredAlbums = 5
    nonisolated static let mixCount = 10
    nonisolated static let albumRowCount = 8

    public init(store: LibraryStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
    }

    // MARK: Loading

    /// Reads everything again (on appear and whenever the cache changes).
    public func reload() async {
        libraryGeneration += 1
        let libraryGeneration = libraryGeneration
        do {
            let library = try await readLibraryRows()
            guard libraryGeneration == self.libraryGeneration else { return }
            libraryRows = library
            generation += 1
            try await readListening(library, generation: generation)
        } catch {
            ErrorReporter.shared.record(error, context: "MusicHome.reload", shown: rows.isEmpty)
            loadError = .forError(error)
            if !hasLoaded { hasLoaded = true }
        }
    }

    /// Re-reads only what listening changes (a song just finished): cheap, no planning.
    public func reloadListening() async {
        guard let library = libraryRows else { return await reload() }
        generation += 1
        do {
            try await readListening(library, generation: generation)
        } catch {
            ErrorReporter.shared.record(error, context: "MusicHome.reloadListening")
        }
    }

    /// A mix's songs, album by album (the player shuffles them). Throws when the cache can't be read.
    public func songs(of mix: Mix) async throws -> [MediaItem] {
        try await store.tracks(inAlbums: mix.albums)
    }

    private struct LibraryRows {
        var recentAlbums: [MediaItem]
        var mixes: [Mix]
        var albumRows: [Row]
    }

    private func readLibraryRows() async throws -> LibraryRows {
        async let recent = songsOrItems(types: [.album], sort: .recentlyAdded)
        let facts = try await store.titleFacts(castLimit: 0).filter { $0.type == .album }
        let now = now()
        let planned = await Task.detached(priority: .userInitiated) {
            HomeRowPlanner(facts: facts, now: now, includesMusic: true).plan()
        }.value
        let mixes = Self.mixes(from: planned, facts: facts)
        let albumPlan = planned.filter { $0.id != "music|recent" }.prefix(Self.albumRowCount)
        // One read for every album the mixes' covers and the album rows need.
        var wanted: [ItemID] = []
        var seen = Set<ItemID>()
        for id in mixes.flatMap({ $0.albums.prefix(4) }) + albumPlan.flatMap(\.items) where seen.insert(id).inserted {
            wanted.append(id)
        }
        let albums = Dictionary(try await store.items(ids: wanted).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let finishedMixes = mixes.map { mix in
            Mix(id: mix.id, title: mix.title, subtitle: mix.subtitle, albums: mix.albums,
                covers: mix.albums.prefix(4).compactMap { albums[$0] })
        }.filter { !$0.covers.isEmpty }
        let albumRows = albumPlan.compactMap { row -> Row? in
            let items = row.items.compactMap { albums[$0] }
            return items.isEmpty ? nil : Row(id: row.id, title: row.title, content: .albums(items))
        }
        return LibraryRows(recentAlbums: try await recent, mixes: finishedMixes, albumRows: albumRows)
    }

    private func readListening(_ library: LibraryRows, generation: Int) async throws {
        let now = now()
        async let recentSongs = songsOrItems(types: [.track], sort: LibrarySort(.lastPlayedAt, ascending: false)) {
            $0.playedAfter = .distantPast
        }
        async let onRepeat = songsOrItems(types: [.track], sort: LibrarySort(.playCount, ascending: false),
                                          limit: Self.onRepeatLength) {
            $0.playedAfter = now.addingTimeInterval(-Self.onRepeatWindow)
        }
        async let topSongs = songsOrItems(types: [.track], sort: LibrarySort(.playCount, ascending: false)) {
            $0.minimumPlayCount = 1
        }
        async let forgotten = songsOrItems(types: [.track], sort: LibrarySort(.playCount, ascending: false)) {
            $0.minimumPlayCount = Self.forgottenPlays
            $0.playedBefore = now.addingTimeInterval(-Self.forgottenAfter)
        }
        async let artists = songsOrItems(types: [.artist], sort: LibrarySort(.lastPlayedAt, ascending: false)) {
            $0.playedAfter = .distantPast
        }
        let (recent, repeatSongs, top, old, played) = try await (recentSongs, onRepeat, topSongs, forgotten, artists)
        let onRepeatFeature = try await onRepeatFeatured(repeatSongs)

        let newRows = [
            Row(id: "recentlyPlayed", title: "Recently Played", content: .songs(recent, ranked: false)),
            Row(id: "mixes", title: "Mixes for You", content: .mixes(library.mixes)),
            Row(id: "topSongs", title: "Your Top Songs", content: .songs(top, ranked: true)),
            Row(id: "recentlyAdded", title: "Recently Added", content: .albums(library.recentAlbums)),
            Row(id: "artists", title: "Artists You've Played", content: .artists(played)),
            Row(id: "forgotten", title: "Forgotten Favourites",
                subtitle: "Songs you played a lot, but not for a while", content: .songs(old, ranked: false)),
        ].filter { !$0.isEmpty } + library.albumRows
        let newFeatured = [onRepeatFeature].compactMap(\.self) + Self.albumFeatures(library.recentAlbums)
        guard generation == self.generation else { return }
        // Assign only what changed: every assignment redraws the page.
        if newRows != rows { rows = newRows }
        if newFeatured != featured { featured = newFeatured }
        if loadError != nil { loadError = nil }
        if !hasLoaded { hasLoaded = true }
    }

    private func songsOrItems(types: Set<ItemType>, sort: LibrarySort, limit: Int = rowLength,
                              _ change: (inout LibraryFilter) -> Void = { _ in }) async throws -> [MediaItem] {
        var filter = LibraryFilter()
        filter.types = types
        filter.sort = sort
        change(&filter)
        // Read extra: copies on two servers are dropped.
        return HomeModel.dedupe(try await store.items(matching: filter, limit: limit * 2)).prefix(limit).map(\.self)
    }

    // MARK: Hero

    /// On Repeat: the most played songs of the last 30 days, shown with the top song's album.
    private func onRepeatFeatured(_ songs: [MediaItem]) async throws -> Featured? {
        guard songs.count >= Self.onRepeatMinimum else { return nil }
        for song in songs.prefix(5) {
            guard let albumID = song.parentID, let album = try await store.item(albumID) else { continue }
            return Featured(id: "onRepeat", eyebrow: "On Repeat", title: "On Repeat",
                            subtitle: "Your most played songs of the last 30 days", album: album, songs: songs)
        }
        return nil
    }

    /// The newest albums with a cover.
    static func albumFeatures(_ albums: [MediaItem]) -> [Featured] {
        albums.filter { $0.primaryImage != nil }.prefix(featuredAlbums).map { album in
            let details = [album.parentTitle, album.year.map(String.init)].compactMap(\.self).filter { !$0.isEmpty }
            return Featured(id: "album|\(album.id)", eyebrow: "New Album", title: album.title,
                            subtitle: details.isEmpty ? nil : details.joined(separator: " · "), album: album, songs: nil)
        }
    }

    // MARK: Mixes

    /// The planner's genre, decade and artist album rows as mixes (not its Recently Added row).
    static func mixes(from planned: [HomeRowPlanner.PlannedRow], facts: [TitleFacts]) -> [Mix] {
        let byID = Dictionary(facts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return planned.compactMap { row -> Mix? in
            let parts = row.id.split(separator: "|", maxSplits: 2).map(String.init)
            guard parts.count == 3, parts[0] == "music" else { return nil }
            let members = row.items.compactMap { byID[$0] }
            let title: String
            switch parts[1] {
            case "genre":
                // The genre as the albums spell it ("Hip-Hop"), not the row's id.
                let genre = members.lazy.flatMap(\.genres).first { $0.lowercased() == parts[2] } ?? parts[2].capitalized
                title = "\(genre) Mix"
            case "decade":
                title = "\(parts[2])s Mix"
            case "artist":
                title = "\(members.first?.artist ?? parts[2].capitalized) Mix"
            default:
                return nil
            }
            let subtitle = parts[1] == "artist" ? "\(row.items.count) albums" : artists(of: members)
            return Mix(id: "mix|\(parts[1])|\(parts[2])", title: title, subtitle: subtitle, albums: row.items, covers: [])
        }
        .prefix(mixCount).map(\.self)
    }

    /// "A, B and C", the artists with the most albums in the mix first.
    static func artists(of albums: [TitleFacts]) -> String {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for name in albums.compactMap(\.artist) where !name.isEmpty {
            if counts[name] == nil { order.append(name) }
            counts[name, default: 0] += 1
        }
        let top = order.enumerated().sorted { (counts[$0.element]!, -$0.offset) > (counts[$1.element]!, -$1.offset) }.map(\.element)
        switch top.count {
        case 0: return "\(albums.count) albums"
        case 1: return top[0]
        case 2: return "\(top[0]) and \(top[1])"
        default: return "\(top[0]), \(top[1]) and more"
        }
    }
}
