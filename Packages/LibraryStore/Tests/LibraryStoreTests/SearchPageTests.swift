import Foundation
import GRDB
import MediaCore
import Testing
@testable import LibraryStore

/// Search covers titles only, counts in the same pass, and can take the best of each kind.
@Suite struct SearchPageTests {
    static func track(_ key: String, _ title: String, album: String, artist: String) -> MediaItem {
        var item = MediaItem(id: ItemID(serverID: serverA, key: key), type: .track, title: title)
        item.parentID = ItemID(serverID: serverA, key: album)
        item.grandparentID = ItemID(serverID: serverA, key: artist)
        item.updatedAt = Make.date(1_000)
        return item
    }

    static func album(_ key: String, _ title: String, artist: String) -> MediaItem {
        var item = MediaItem(id: ItemID(serverID: serverA, key: key), type: .album, title: title)
        item.parentID = ItemID(serverID: serverA, key: artist)
        item.updatedAt = Make.date(1_000)
        return item
    }

    func store() async throws -> LibraryStore {
        try await LibraryStore.with([
            Make.movie("m1", "Night Train"),
            Make.movie("m2", "The Night Watch"),
            Make.movie("m3", "Midnight Express"),
            Make.show("s1", "Night Court"),
            Make.season("s1-1", show: "s1", index: 1),
            Make.episode("e1", "Night Shift", show: "s1", season: "s1-1", index: 1),
            MediaItem(id: ItemID(serverID: serverA, key: "a1"), type: .artist, title: "Nightwish"),
            Self.album("al1", "Night Songs", artist: "a1"),
            Self.track("t1", "Night Song 1", album: "al1", artist: "a1"),
            Self.track("t2", "Night Song 2", album: "al1", artist: "a1"),
            Self.track("t3", "Night Song 3", album: "al1", artist: "a1"),
        ], libraries: [.movies(), .shows(), .music()])
    }

    static var search: LibraryFilter {
        var filter = LibraryFilter(text: "night")
        filter.types = [.movie, .show, .artist, .album, .track]
        return filter
    }

    @Test func episodesAndSeasonsAreNotIndexed() async throws {
        let store = try await store()
        let indexed = try await store.writer.read { db in
            try String.fetchAll(db, sql: "SELECT item.type FROM itemSearch JOIN item ON item.id = itemSearch.rowid")
        }
        #expect(!indexed.contains("episode") && !indexed.contains("season"))
        #expect(Set(indexed) == ["movie", "show", "artist", "album", "track"])
        var episodes = LibraryFilter(text: "shift")
        episodes.types = [.episode]
        #expect(try await store.keys(episodes).isEmpty)
    }

    @Test func tracksAreFound() async throws {
        var filter = LibraryFilter(text: "song")
        filter.types = [.track]
        #expect(Set(try await store().keys(filter)) == ["t1", "t2", "t3"])
    }

    @Test func pageCountsInTheSamePass() async throws {
        let store = try await store()
        let page = try await store.page(matching: Self.search, limit: 2)
        #expect(page.items.count == 2)
        #expect(page.total == (try await store.count(matching: Self.search)))
        #expect(page.total == 9)
        #expect(page.items.map(\.id) == (try await store.items(matching: Self.search, limit: 2)).map(\.id))
        let past = try await store.page(matching: Self.search, limit: 2, offset: 50)
        #expect(past.items.isEmpty && past.total == 9)
    }

    @Test func perTypeTakesTheBestOfEachKind() async throws {
        let store = try await store()
        let page = try await store.pagePerType(matching: Self.search, limit: 2)
        #expect(page.total == 9)
        let byType = Dictionary(grouping: page.items, by: \.type).mapValues { $0.map(\.id.key) }
        #expect(byType[.track]?.count == 2)
        #expect(byType[.movie]?.count == 2)
        #expect(byType[.show] == ["s1"])
        // Within a kind, the same order as a plain search: an exact title, then a prefix, then a word.
        let movies = try await store.keys({ var f = Self.search; f.types = [.movie]; return f }(), limit: 2)
        #expect(byType[.movie] == movies)
    }

    /// A cache written before v2 loses its episode and season search rows on opening.
    @Test func migrationDropsEpisodesFromTheIndex() async throws {
        let url = MigrationTests.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try LibraryStore.open(at: url)
            try await store.fill(with: [Make.show("s1", "Night Court"),
                                        Make.episode("e1", "Night Shift", show: "s1", season: "x", index: 1)],
                                 libraries: [.shows()])
            // As a v1 cache had it: the episode indexed, v2 not applied.
            try await store.writer.write { db in
                let id = try Int64.fetchOne(db, sql: "SELECT id FROM item WHERE key = 'e1'")
                try db.execute(sql: "INSERT INTO itemSearch (rowid, title, originalTitle, people, summary) VALUES (?, 'night shift', '', '', '')", arguments: [id])
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v2-search-titles'")
            }
        }
        let reopened = try LibraryStore.open(at: url)
        let rows = try await reopened.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM itemSearch") }
        #expect(rows == 1)
        #expect(try await reopened.keys(LibraryFilter(text: "night")) == ["s1"])
    }
}
