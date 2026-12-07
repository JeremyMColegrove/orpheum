import Foundation
import LibraryStore
import MediaCore
import Testing
@testable import AppCore

@MainActor
@Suite struct SyncCoordinatorTests {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    @Test func syncFillsTheCacheAndReportsChange() async throws {
        let store = try LibraryStore.inMemory()
        let coordinator = SyncCoordinator(store: store)
        var changed: [String] = []
        coordinator.didChange = { changed.append($0) }
        let server = FakeLibraryServer(movies: ["Alien", "Brazil"])
        coordinator.sync(server)
        #expect(coordinator.states["s1"] == .syncing)
        await coordinator.waitUntilIdle()
        #expect(coordinator.states["s1"] == .idle)
        #expect(coordinator.lastSynced["s1"] != nil)
        #expect(changed == ["s1"])
        #expect(try await store.count(matching: LibraryFilter()) == 2)
    }

    @Test func aRunningSyncIsNotStartedTwice() async throws {
        let server = FakeLibraryServer(movies: ["Alien"])
        server.state.withLock { $0.hold = true }
        let coordinator = SyncCoordinator(store: try LibraryStore.inMemory())
        coordinator.sync(server)
        coordinator.sync(server)
        try await Task.sleep(for: .milliseconds(50))
        server.release()
        await coordinator.waitUntilIdle()
        #expect(server.state.withLock { $0.listings } == 1)
    }

    @Test func syncNowDuringASyncRunsAFullSyncAfterIt() async throws {
        let server = FakeLibraryServer(movies: ["Alien"])
        let coordinator = SyncCoordinator(store: try LibraryStore.inMemory())
        coordinator.sync(server)
        await coordinator.waitUntilIdle()
        let before = server.state.withLock { $0.listings }

        server.state.withLock { $0.hold = true }
        coordinator.sync(server)              // incremental, held
        coordinator.sync(server, force: true) // queued
        try await Task.sleep(for: .milliseconds(50))
        server.state.withLock { $0.hold = false }
        server.release()
        await coordinator.waitUntilIdle()
        #expect(server.state.withLock { $0.listings } == before + 2)
    }

    @Test func foregroundSyncsOnlyStaleServers() async throws {
        let clock = Clock()
        let coordinator = SyncCoordinator(store: try LibraryStore.inMemory(), policy: .init(staleAfter: 300, interval: 900),
                                          now: { clock.now })
        let server = FakeLibraryServer(movies: ["Alien"])
        coordinator.sync(server)
        await coordinator.waitUntilIdle()
        let after = server.state.withLock { $0.listings }

        clock.advance(60)
        coordinator.syncStale([server])
        await coordinator.waitUntilIdle()
        #expect(server.state.withLock { $0.listings } == after)

        clock.advance(300)
        coordinator.syncStale([server])
        await coordinator.waitUntilIdle()
        #expect(server.state.withLock { $0.listings } > after)
    }

    @Test func failureKeepsTheCacheAndSaysWhy() async throws {
        let store = try LibraryStore.inMemory()
        let coordinator = SyncCoordinator(store: store)
        let server = FakeLibraryServer(movies: ["Alien"])
        coordinator.sync(server)
        await coordinator.waitUntilIdle()

        server.state.withLock { $0.fail = .serverUnreachable }
        coordinator.sync(server)
        await coordinator.waitUntilIdle()
        guard case .failed = coordinator.states["s1"] else {
            Issue.record("expected failed, got \(String(describing: coordinator.states["s1"]))")
            return
        }
        #expect(try await store.count(matching: LibraryFilter()) == 1)
    }
}

@MainActor
@Suite struct LibraryModelTests {
    @Test func connectsEveryServerAndSyncs() async throws {
        let (library, _) = try LibraryModel.test(servers: [.fake("s1"), .fake("s2")],
                                     backends: [FakeLibraryServer(id: "s1", movies: ["Alien"]), FakeLibraryServer(id: "s2", movies: ["Brazil"])])
        await library.start()
        #expect(await eventually { library.servers.allSatisfy { if case .online = $0.status { true } else { false } } })
        await library.sync.waitUntilIdle()
        #expect(await eventually { library.libraries.count == 2 })
        #expect(library.revision > 0)
        #expect(try await library.store.count(matching: LibraryFilter()) == 2)
    }

    @Test func unreachableServerIsMarkedButOthersWork() async throws {
        let (library, _) = try LibraryModel.test(servers: [.fake("s1"), .fake("down")], backends: [FakeLibraryServer(id: "s1", movies: ["Alien"])])
        await library.start()
        #expect(await eventually {
            if case .unavailable = library.servers.first(where: { $0.id == "down" })?.status { true } else { false }
        })
        #expect(library.connectedBackend(for: "s1") != nil)
    }

    @Test func knownServersShowBeforeTheListArrives() async throws {
        let settings = AppSettings(store: InMemorySettingsStore())
        settings.knownServers = [KnownServer(id: "s1", name: "Basement", owned: true)]
        let (library, provider) = try LibraryModel.test(servers: [], backends: [], settings: settings)
        provider.serverList.withLock { $0 = .failure(.serverUnreachable) }
        await library.start()
        #expect(library.servers.map(\.name) == ["Basement"])
        if case .unavailable = library.servers.first?.status {} else { Issue.record("expected unavailable") }
    }

    @Test func serversNoLongerSharedLeaveTheCache() async throws {
        let (library, provider) = try LibraryModel.test(servers: [.fake("s1"), .fake("s2")],
                                            backends: [FakeLibraryServer(id: "s1", movies: ["Alien"]), FakeLibraryServer(id: "s2", movies: ["Brazil"])])
        await library.start()
        #expect(await eventually { library.connectedBackend(for: "s2") != nil })
        await library.sync.waitUntilIdle()
        provider.serverList.withLock { $0 = .success([.fake("s1")]) }
        await library.refreshServers()
        #expect(try await library.store.libraries(serverID: "s2").isEmpty)
        #expect(library.servers.map(\.id) == ["s1"])
    }

    @Test func rejectedAccountSignsOut() async throws {
        let (library, provider) = try LibraryModel.test(servers: [], backends: [])
        provider.serverList.withLock { $0 = .failure(.unauthorized) }
        var signedOut = false
        library.onUnauthorized = { signedOut = true }
        await library.start()
        #expect(signedOut)
    }

    @Test func playingReportsProgressAndUpdatesTheCache() async throws {
        let server = FakeLibraryServer(id: "s1", movies: ["Alien"])
        let players = PlayerBox()
        let (library, _) = try LibraryModel.test(servers: [.fake("s1")], backends: [server], players: players)
        await library.start()
        await library.sync.waitUntilIdle()
        let id = ItemID(serverID: "s1", key: "1")

        library.play(PlayRequest(item: id))
        let player = try #require(library.nowPlaying)
        #expect(await eventually { player.phase == .ready })
        let engine = try #require(players.all.first)
        #expect(engine.state == .playing)

        // Subtitle cycling: off → first → second → off.
        #expect(player.subtitlesOff)
        player.cycleSubtitles()
        #expect(await eventually { player.subtitleOptions.first?.isSelected == true })
        player.cycleSubtitles()
        #expect(await eventually { player.subtitleOptions.last?.isSelected == true })
        player.cycleSubtitles()
        #expect(await eventually { player.subtitlesOff })

        engine.advance(to: 1200)
        player.close()
        #expect(player.isClosing)   // fades to black first
        #expect(await eventually { library.nowPlaying == nil })
        #expect(await eventually { server.state.withLock { $0.progress.last?.state } == .stopped })
        #expect(await eventually { library.revision > 1 })
        let cached = try await library.store.item(id)
        #expect(cached?.resumePosition == 1200)
    }

    @Test func playbackFailureShowsWhy() async throws {
        let server = FakeLibraryServer(id: "s1", movies: [])
        let (library, _) = try LibraryModel.test(servers: [.fake("s1")], backends: [server])
        await library.start()
        library.play(PlayRequest(item: ItemID(serverID: "s1", key: "404")))
        let player = try #require(library.nowPlaying)
        #expect(await eventually { if case .failed = player.phase { true } else { false } })
    }
}

@Suite struct BrowseOptionsTests {
    @Test func optionsBecomeFilters() {
        var options = BrowseOptions()
        options.sort = .recentlyAdded
        options.watch = .unwatched
        options.genre = "Drama"
        options.decade = 1990
        options.qualities = [.uhd4K, .hdr, .atmos]
        let filter = options.apply(to: .allLibraries(ofType: .movie))
        #expect(filter.sort == LibrarySort(.addedAt, ascending: false))
        #expect(filter.watch == .unwatched)
        #expect(filter.genres == ["Drama"])
        #expect(filter.decade == 1990)
        #expect(filter.resolutions == [.uhd4K, .uhd8K])
        #expect(filter.dynamicRanges == DynamicRangeKind.allHDR)
        #expect(filter.atmos)
        #expect(filter.libraryTypes == [.movie])
    }

    @Test func dolbyVisionNarrowsHDR() {
        var options = BrowseOptions()
        options.qualities = [.hdr, .dolbyVision]
        #expect(options.apply(to: LibraryFilter()).dynamicRanges == [.dolbyVision])
    }

    @Test func titleSortsAscendingByDefaultOthersDescending() {
        var options = BrowseOptions()
        options.sort = .title
        #expect(options.apply(to: LibraryFilter()).sort == LibrarySort(.title, ascending: true))
        options.sort = .rating
        #expect(options.apply(to: LibraryFilter()).sort == LibrarySort(.audienceRating, ascending: false))
        options.ascending = true
        #expect(options.apply(to: LibraryFilter()).sort == LibrarySort(.audienceRating, ascending: true))
    }
}

@MainActor
@Suite struct BrowseModelTests {
    @Test func sameTitleOnTwoServersShowsOnce() async throws {
        let store = try LibraryStore.inMemory()
        let sync = LibrarySync(store: store)
        let a = FakeLibraryServer(id: "a")
        a.state.withLock { $0.items["1"] = [FakeLibraryServer.movie("Alien", key: "1", server: "a", imdb: "tt0078748")] }
        let b = FakeLibraryServer(id: "b")
        b.state.withLock {
            $0.items["1"] = [FakeLibraryServer.movie("Alien", key: "9", server: "b", imdb: "tt0078748"),
                             FakeLibraryServer.movie("Brazil", key: "10", server: "b", imdb: "tt0088846")]
        }
        _ = try await sync.sync(a)
        _ = try await sync.sync(b)

        let model = BrowseModel(scope: .allLibraries(ofType: .movie), store: store)
        await model.reload()
        #expect(model.items.map(\.title) == ["Alien", "Brazil"])
    }

    @Test func pagesLoadAsItemsAppear() async throws {
        let store = try LibraryStore.inMemory()
        let server = FakeLibraryServer(movies: (1...30).map { String(format: "Movie %02d", $0) })
        _ = try await LibrarySync(store: store).sync(server)
        let model = BrowseModel(scope: .allLibraries(ofType: .movie), store: store, pageSize: 10)
        await model.reload()
        #expect(model.items.count == 10)
        #expect(model.total == 30)
        await model.itemAppeared(model.items[9])
        #expect(model.items.count == 20)
        await model.itemAppeared(model.items[0])  // far from the end: nothing more
        #expect(model.items.count == 20)
    }

    @Test func reloadAfterACacheChangeKeepsTheLoadedPages() async throws {
        let store = try LibraryStore.inMemory()
        _ = try await LibrarySync(store: store).sync(FakeLibraryServer(movies: (1...30).map { String(format: "Movie %02d", $0) }))
        let model = BrowseModel(scope: .allLibraries(ofType: .movie), store: store, pageSize: 10)
        await model.reload()
        await model.itemAppeared(model.items[9])
        #expect(model.items.count == 20)
        await model.reload()  // same filter (a sync finished): a scrolled grid keeps its place
        #expect(model.items.count == 20)
        model.options.watch = .unwatched  // a new filter starts from the first page
        #expect(await eventually { model.items.count == 10 })
    }

    @Test func searchTextNarrowsResults() async throws {
        let store = try LibraryStore.inMemory()
        _ = try await LibrarySync(store: store).sync(FakeLibraryServer(movies: ["Alien", "Aliens", "Brazil"]))
        let model = BrowseModel(scope: .search, store: store)
        model.searchText = "alien"
        #expect(await eventually { model.items.count == 2 })
    }

    @Test func aSearchModelReadsNothingWithoutText() async throws {
        let store = try LibraryStore.inMemory()
        _ = try await LibrarySync(store: store).sync(FakeLibraryServer(movies: ["Alien", "Aliens", "Brazil"]))
        let model = BrowseModel(scope: .search, store: store, needsSearchText: true)
        await model.reload()
        #expect(model.hasLoaded && model.items.isEmpty && model.total == 0)
        #expect(model.isCurrent)
        model.searchText = "alien"
        #expect(await eventually { model.items.count == 2 && model.total == 2 })
        model.searchText = ""
        #expect(await eventually { model.items.isEmpty })
    }

    @Test func perTypeReadsTheBestOfEachKindWithoutPages() async throws {
        let store = try LibraryStore.inMemory()
        _ = try await LibrarySync(store: store).sync(FakeLibraryServer(movies: (1...12).map { "Alien \($0)" }))
        let model = BrowseModel(scope: .search, store: store, pageSize: 4, perTypeLimit: 5, needsSearchText: true)
        model.searchText = "alien"
        #expect(await eventually { model.items.count == 5 })
        #expect(model.total == 12)
        await model.itemAppeared(model.items[4])
        #expect(model.items.count == 5)
    }

    @Test func searchPauses() {
        #expect(SearchPause.delay(for: "") == nil)
        #expect(SearchPause.delay(for: "   ") == nil)
        #expect(SearchPause.delay(for: "u") == SearchPause.long)
        #expect(SearchPause.delay(for: " up ") == SearchPause.long)
        #expect(SearchPause.delay(for: "her") == SearchPause.short)
        #expect(SearchPause.delay(for: "a b") == SearchPause.short)
        #expect(SearchPause.long == .milliseconds(1_500) && SearchPause.short == .milliseconds(350))
    }
}

@Suite struct ItemTextTests {
    @Test func labels() {
        var episode = MediaItem(id: ItemID(serverID: "s", key: "1"), type: .episode, title: "Pilot")
        episode.parentIndex = 1
        episode.index = 3
        #expect(ItemText.episodeLabel(episode) == "S1 · E3")
        #expect(ItemText.episodeLabel(episode, includeTitle: true) == "S1 · E3 · Pilot")
        #expect(ItemText.runtime(6720) == "1 h 52 min")
        #expect(ItemText.runtime(2880) == "48 min")
        #expect(ItemText.clock(3723) == "1:02:03")
        #expect(ItemText.clock(123) == "2:03")
        #expect(ItemText.channels(6) == "5.1")
        #expect(ItemText.channels(2) == "Stereo")
    }

    @Test func progressAndWatched() {
        var movie = MediaItem(id: ItemID(serverID: "s", key: "1"), type: .movie, title: "M")
        movie.duration = 100
        #expect(ItemText.progress(movie) == nil)
        movie.resumePosition = 25
        #expect(ItemText.progress(movie) == 0.25)
        var show = MediaItem(id: ItemID(serverID: "s", key: "2"), type: .show, title: "S")
        show.leafCount = 10
        show.viewedLeafCount = 10
        #expect(ItemText.isWatched(show))
        show.viewedLeafCount = 4
        #expect(!ItemText.isWatched(show))
        #expect(ItemText.progress(show) == 0.4)
    }

    @Test func badges() {
        var version = MediaVersion(id: "1")
        version.width = 3840
        version.height = 1606
        version.dynamicRange = .dolbyVision(profile: 8)
        version.isAtmos = true
        version.audioCodec = "truehd"
        version.audioChannels = 8
        #expect(ItemText.badges(version) == ["4K", "Dolby Vision", "Atmos", "TrueHD 7.1"])
    }

    /// Captions and audio description are visible before playing (App Store accessibility labels).
    @Test func accessibilityBadges() {
        var version = MediaVersion(id: "1")
        var part = MediaPart(id: "p", key: "/p")
        var forced = MediaStream(id: "f", kind: .subtitle)
        forced.forced = true
        part.streams = [forced]
        version.parts = [part]
        #expect(ItemText.badges(version).isEmpty, "forced lines alone aren't subtitles for the whole film")

        part.streams.append(MediaStream(id: "s", kind: .subtitle))
        version.parts = [part]
        #expect(ItemText.badges(version) == ["Subtitles"])

        var sdh = MediaStream(id: "sdh", kind: .subtitle)
        sdh.hearingImpaired = true
        sdh.displayTitle = "English"
        var described = MediaStream(id: "ad", kind: .audio)
        described.title = "English Audio Description"
        part.streams += [sdh, described]
        version.parts = [part]
        #expect(ItemText.badges(version) == ["SDH", "AD"])
        #expect(ItemText.trackTitle(sdh) == "English · SDH")
        sdh.displayTitle = "English SDH"
        #expect(ItemText.trackTitle(sdh) == "English SDH")
    }
}
