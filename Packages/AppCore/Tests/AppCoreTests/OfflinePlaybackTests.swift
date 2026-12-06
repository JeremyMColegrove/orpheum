import Foundation
import LibraryStore
import MediaCore
import Testing
@testable import AppCore

/// Downloaded titles play from their files, with or without their server.
@MainActor
@Suite struct OfflinePlaybackTests {
    let server = FakeLibraryServer(id: "s1", movies: ["Alien", "Brazil"])
    let file = Data(repeating: 7, count: 500)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("offline-\(UUID().uuidString)")

    var alien: MediaItem { server.state.withLock { $0.items["1"]![0] } }
    var brazil: MediaItem { server.state.withLock { $0.items["1"]![1] } }

    /// A library whose server is reachable or not, with downloads that always reach it (so a
    /// title can be downloaded first).
    func library(reachable: Bool, players: PlayerBox = PlayerBox(), music: MusicBox = MusicBox()) async throws -> LibraryModel {
        let (library, _) = try LibraryModel.test(servers: [.fake("s1")], backends: reachable ? [server] : [],
                                                 players: players, music: music)
        let server = server
        var policy = DownloadManager.Policy()
        policy.storageMargin = 0
        library.attachDownloads(DownloadManager(store: try DownloadStore.inMemory(), files: DownloadFiles(folder: folder),
                                                transport: FakeTransport(file: file, autoServe: true), network: FakeNetwork(),
                                                policy: policy, allowsCellular: { false }, backend: { _ in server }))
        await library.start()
        return library
    }

    /// The player holds its library unowned: it must close before the library goes.
    func close(_ player: PlayerModel, in library: LibraryModel) async {
        player.close()
        #expect(await eventually { library.nowPlaying == nil })
    }

    func download(_ items: [MediaItem], in library: LibraryModel) async throws {
        let downloads = try #require(library.downloads)
        downloads.download(items)
        #expect(await eventually { items.allSatisfy { library.isDownloaded($0.id) } }, "\(downloads.records.map(\.status))")
    }

    @Test func aDownloadedMoviePlaysFromItsFileWithoutItsServer() async throws {
        let players = PlayerBox()
        let library = try await library(reachable: false, players: players)
        try await download([alien], in: library)

        library.play(PlayRequest(item: alien.id))
        let player = try #require(library.nowPlaying)
        #expect(await eventually { player.phase == .ready })
        let url = try #require(players.all.first?.source?.source.url)
        #expect(url.isFileURL)
        #expect(try Data(contentsOf: url) == file)
        #expect(player.item?.title == "Alien")

        // Progress can't reach the server: no warning while it plays on.
        players.all.first?.advance(to: 60)
        await close(player, in: library)
        try await Task.sleep(for: .milliseconds(50))
        #expect(library.alert == nil)
    }

    @Test func aTitleThatIsNotDownloadedStillNeedsItsServer() async throws {
        let library = try await library(reachable: false)
        try await download([alien], in: library)

        library.play(PlayRequest(item: brazil.id))
        let player = try #require(library.nowPlaying)
        #expect(await eventually { if case .failed = player.phase { true } else { false } })
        await close(player, in: library)
    }

    @Test func withItsServerADownloadedMovieStillPlaysTheFileWithCurrentDetails() async throws {
        let players = PlayerBox()
        let library = try await library(reachable: true, players: players)
        await library.sync.waitUntilIdle()
        try await download([alien], in: library)
        // Watched elsewhere since the download: the server's details win, the file stays local.
        server.state.withLock { state in
            var current = state.items["1"]![0]
            current.resumePosition = 120
            state.details[current.id] = MediaItemDetail(item: current)
        }

        library.play(PlayRequest(item: alien.id))
        let player = try #require(library.nowPlaying)
        #expect(await eventually { player.phase == .ready })
        #expect(players.all.first?.source?.source.url.isFileURL == true)
        #expect(players.all.first?.openedAt == 120)
        await close(player, in: library)
    }

    @Test func downloadedSongsPlayFromTheirFiles() async throws {
        let box = MusicBox()
        let songs = [song(1), song(2)]
        server.state.withLock { state in
            for song in songs { state.details[song.id] = MediaItemDetail(item: song) }
        }
        let library = try await library(reachable: false, music: box)
        try await download([songs[0]], in: library)

        library.music.play(songs)
        #expect(await eventually { box.all.first?.current != nil })
        let engine = try #require(box.all.first)
        #expect(engine.current?.url.isFileURL == true)
    }

    @Test func aShowOrAlbumDownloadsWhatItHolds() async throws {
        let library = try await library(reachable: true)
        let season = MediaItem(id: ItemID(serverID: "s1", key: "season"), type: .season, title: "Season 1")
        var episodes: [MediaItem] = []
        for number in 1...2 {
            var episode = MediaItem(id: ItemID(serverID: "s1", key: "e\(number)"), type: .episode, title: "Episode \(number)")
            episode.parentID = season.id
            var version = MediaVersion(id: "m-e\(number)")
            version.parts = [MediaPart(id: "p-e\(number)", key: "/parts/e\(number)")]
            episode.media = [version]
            episodes.append(episode)
        }
        server.state.withLock { state in
            state.children[season.id] = episodes
            for episode in episodes { state.details[episode.id] = MediaItemDetail(item: episode) }
        }
        await library.download(season)
        #expect(await eventually { episodes.allSatisfy { library.isDownloaded($0.id) } })
        let summary = library.downloadSummary(for: season)
        #expect(summary.total == 2 && summary.isComplete && summary.fraction == 1)

        await library.removeDownloads(of: season)
        #expect(episodes.allSatisfy { !library.isDownloaded($0.id) })
    }
}

@MainActor
@Suite struct DownloadAccountTests {
    @Test func signingOutDeletesTheDownloads() async throws {
        let accounts = AccountStore(store: InMemorySecureStore())
        try accounts.save(AccountSession(account: .sample, token: "saved-token"))
        let server = FakeLibraryServer(id: "s1", movies: ["Alien"])
        let store = try DownloadStore.inMemory()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("signout-\(UUID().uuidString)")
        let app = AppModel(provider: FakeAccountProvider(), accounts: accounts, makeDownloads: { _ in
            var policy = DownloadManager.Policy()
            policy.storageMargin = 0
            return DownloadManager(store: store, files: DownloadFiles(folder: folder),
                                   transport: FakeTransport(file: Data(repeating: 1, count: 10), autoServe: true),
                                   network: FakeNetwork(), policy: policy, allowsCellular: { false }, backend: { _ in server })
        })
        await app.start()
        #expect(await eventually { app.library?.downloads?.isLoaded == true })
        let downloads = try #require(app.library?.downloads)
        let alien = server.state.withLock { $0.items["1"]![0] }
        downloads.download([alien])
        #expect(await eventually { downloads.localFile(for: alien.id) != nil })
        let file = try #require(downloads.localFile(for: alien.id))

        app.signOut()
        #expect(await eventually { !FileManager.default.fileExists(atPath: file.path) })
        var remaining = try await store.all()
        for _ in 0..<100 where !remaining.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
            remaining = try await store.all()
        }
        #expect(remaining.isEmpty)
    }
}
