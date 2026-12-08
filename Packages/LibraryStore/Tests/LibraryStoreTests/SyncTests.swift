import Foundation
import MediaCore
import Testing
@testable import LibraryStore

@Suite struct SyncTests {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 10_000)
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    let store: LibraryStore
    let clock = Clock()
    let sync: LibrarySync
    let backend = FakeBackend(libraries: [.movies(), .shows()])

    init() throws {
        store = try LibraryStore.inMemory()
        let clock = clock
        sync = LibrarySync(store: store, now: { clock.now })
        backend.set([Make.movie("1", "Heat"), Make.movie("2", "Alien"), Make.movie("3", "Up")], in: .movies(), type: .movie)
        backend.set([Make.show("10", "The Wire")], in: .shows(), type: .show)
        backend.set([Make.season("11", show: "10", index: 1)], in: .shows(), type: .season)
        backend.set([Make.episode("12", "The Target", show: "10", season: "11", index: 1)], in: .shows(), type: .episode)
    }

    func all() async throws -> [String] {
        var filter = LibraryFilter()
        filter.types = [.movie, .show, .season, .episode]
        return try await store.keys(filter).sorted()
    }

    @Test func firstSyncIsFullAndStoresEverything() async throws {
        let report = try await sync.sync(backend)
        #expect(report.entries.map(\.mode) == [.full, .full, .full, .full])
        #expect(report.entries.map(\.type) == [.movie, .show, .season, .episode])
        #expect(try await all() == ["1", "10", "11", "12", "2", "3"])
        #expect(try await store.libraries().map(\.title) == ["Movies", "TV Shows"])
        #expect(try await store.children(of: ItemID(serverID: serverA, key: "11")).map(\.title) == ["The Target"])
    }

    @Test func incrementalSyncAsksForChangesSinceTheLatestOne() async throws {
        _ = try await sync.sync(backend)
        backend.update(in: .movies(), type: .movie) { items in
            items[0] = Make.movie("1", "Heat (Director's Cut)", updated: 2_000)
            items.append(Make.movie("4", "Ran", updated: 2_000))
        }
        clock.advance(60)
        let report = try await sync.sync(backend)
        let movies = try #require(report.entries.first)
        #expect(movies.mode == .incremental)
        #expect(movies.upserted == 2, "the two changes; the unchanged items at the inclusive boundary don't count")
        #expect(backend.listings.last { $0.type == .movie }?.since == Make.date(1_000), "since the first sync's latest change")
        #expect(try await store.item(ItemID(serverID: serverA, key: "1"))?.title == "Heat (Director's Cut)")
        #expect(try await all().contains("4"))
    }

    /// The listing repeats the items at its inclusive boundary: a sync that changed nothing says so,
    /// or every sync would refresh every screen (and close any open menu).
    @Test func aSyncWithNoChangesReportsNone() async throws {
        _ = try await sync.sync(backend)
        clock.advance(60)
        let report = try await sync.sync(backend)
        #expect(report.entries.allSatisfy { $0.mode == .incremental && $0.upserted == 0 && $0.deleted == 0 })
    }

    /// Watch state saved here (from playing) is put back to the server's by the next listing.
    @Test func theServersWatchStateReplacesALocalOne() async throws {
        _ = try await sync.sync(backend)
        let id = ItemID(serverID: serverA, key: "2")
        try await store.updateWatchState(id, playCount: 1, resumePosition: 30, lastPlayedAt: Make.date(900))
        clock.advance(60)
        _ = try await sync.sync(backend, options: LibrarySync.Options(forceFull: true))
        #expect(try await store.item(id)?.playCount == nil)
        #expect(try await store.item(id)?.resumePosition == nil)
    }

    /// The high-water mark comes from the server's own timestamps, never the device clock.
    @Test func highWaterMarkIsTheServersLatestChange() async throws {
        _ = try await sync.sync(backend)
        let state = try await store.syncState(.movies(), type: .movie)
        #expect(state?.highWaterMark == Make.date(1_000))
        #expect(state?.lastFullSyncAt == clock.now)
    }

    @Test func watchedElsewhereIsPickedUp() async throws {
        _ = try await sync.sync(backend)
        backend.update(in: .movies(), type: .movie) { items in
            items[1].playCount = 1
            items[1].lastPlayedAt = Make.date(5_000)
        }
        clock.advance(60)
        _ = try await sync.sync(backend)
        #expect(try await store.item(ItemID(serverID: serverA, key: "2"))?.isWatched == true)
    }

    /// Incremental listings can't show deletions; the count check notices and falls back to a full sync.
    @Test func deletionIsDetectedByTheCount() async throws {
        _ = try await sync.sync(backend)
        backend.update(in: .movies(), type: .movie) { $0.removeAll { $0.id.key == "2" } }
        clock.advance(60)
        let report = try await sync.sync(backend)
        #expect(report.entries.first?.mode == .full)
        #expect(report.entries.first?.deleted == 1)
        #expect(report.entries.dropFirst().allSatisfy { $0.mode == .incremental })
        #expect(try await all() == ["1", "10", "11", "12", "3"])
    }

    @Test func fullSyncAfterTheIntervalCatchesASwap() async throws {
        _ = try await sync.sync(backend)
        // One deleted, one added with an old timestamp: the count matches and the listing misses it.
        backend.update(in: .movies(), type: .movie) { items in
            items.removeAll { $0.id.key == "2" }
            items.append(Make.movie("5", "Ikiru", updated: 500))
        }
        clock.advance(60)
        _ = try await sync.sync(backend)
        #expect(try await all().contains("2"), "not yet visible to an incremental sync")
        clock.advance(24 * 60 * 60)
        let report = try await sync.sync(backend)
        #expect(report.entries.allSatisfy { $0.mode == .full })
        #expect(try await all() == ["1", "10", "11", "12", "3", "5"])
    }

    @Test func forcedFullSync() async throws {
        _ = try await sync.sync(backend)
        let report = try await sync.sync(backend, options: .init(forceFull: true))
        #expect(report.entries.allSatisfy { $0.mode == .full })
    }

    @Test func removedLibraryTakesItsItems() async throws {
        _ = try await sync.sync(backend)
        backend.setLibraries([.movies()])
        let report = try await sync.sync(backend)
        #expect(report.removedLibraries == 1)
        #expect(try await all() == ["1", "2", "3"])
        #expect(try await store.libraries().map(\.id) == ["1"])
    }

    /// The cache can be thrown away (tvOS purges Caches); the next sync rebuilds it in full.
    @Test func rebuildAfterAWipe() async throws {
        _ = try await sync.sync(backend)
        let before = try await all()
        try await store.erase()
        #expect(try await all().isEmpty)
        let report = try await sync.sync(backend)
        #expect(report.entries.allSatisfy { $0.mode == .full })
        #expect(try await all() == before)
    }

    @Test func serversAreKeptApart() async throws {
        let other = FakeBackend(serverID: serverB, libraries: [.movies(serverB)])
        // Same library ID and item key on another server: different rows.
        other.set([Make.movie("1", "Heat", server: serverB)], in: .movies(serverB), type: .movie)
        _ = try await sync.sync(backend)
        _ = try await sync.sync(other)
        var filter = LibraryFilter(text: "heat")
        #expect(try await store.items(matching: filter).map(\.id.serverID).sorted() == [serverA, serverB])
        filter.servers = [serverB]
        #expect(try await store.items(matching: filter).map(\.id.serverID) == [serverB])
        try await store.removeServer(serverB)
        #expect(try await store.search("heat").map(\.id.serverID) == [serverA])
    }

    @Test func failedListingKeepsTheOldStateAndCache() async throws {
        _ = try await sync.sync(backend)
        let state = try await store.syncState(.movies(), type: .movie)
        backend.failListing = true
        await #expect(throws: MediaError.serverUnreachable) { try await sync.sync(backend, options: .init(forceFull: true)) }
        #expect(try await store.syncState(.movies(), type: .movie) == state)
        #expect(try await all().count == 6)
    }

    @Test func concurrentSyncsOfOneServerAreJoined() async throws {
        backend.pageDelay = .milliseconds(20)
        async let first = sync.sync(backend)
        async let second = sync.sync(backend)
        let reports = try await [first, second]
        #expect(reports[0] == reports[1])
        #expect(backend.listings.count == 4, "one listing per library type, not two")
    }

    @Test func musicLibrariesSyncArtistsAlbumsAndTracks() async throws {
        let music = FakeBackend(libraries: [.music()])
        var track = MediaItem(id: ItemID(serverID: serverA, key: "30"), type: .track, title: "Teardrop")
        track.updatedAt = Make.date(1_000)
        music.set([track], in: .music(), type: .track)
        let report = try await sync.sync(music)
        #expect(report.entries.map(\.type) == [.artist, .album, .track])
        #expect(try await store.search("teardrop").map(\.id.key) == ["30"])
    }
}
