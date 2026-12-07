import Foundation
import LibraryStore
import MediaCore
import Testing
@testable import AppCore

/// What can play without its server, the Downloaded filter, and a music queue started offline.
@MainActor
@Suite struct OfflineAvailabilityTests {
    let offline = OfflinePlaybackTests()
    var alien: MediaItem { offline.alien }
    var brazil: MediaItem { offline.brazil }

    /// Titles the server can describe (downloads read their details from it).
    func serve(_ items: [MediaItem]) {
        offline.server.state.withLock { state in
            for item in items { state.details[item.id] = MediaItemDetail(item: item) }
        }
    }

    @Test func withoutItsServerOnlyWhatIsDownloadedCanPlay() async throws {
        let library = try await offline.library(reachable: false)
        #expect(await eventually { library.isUnreachable("s1") })
        #expect(!library.canPlay(alien))
        try await offline.download([alien], in: library)
        #expect(library.downloadedIDs.contains(alien.id))
        #expect(library.canPlay(alien))
        #expect(!library.canPlay(brazil))
    }

    @Test func withItsServerEverythingCanPlay() async throws {
        let library = try await offline.library(reachable: true)
        await library.sync.waitUntilIdle()
        #expect(library.canPlay(brazil))
    }

    @Test func anEpisodeMarksItsSeasonAndShowAsHoldingADownload() async throws {
        let library = try await offline.library(reachable: false)
        var episode = MediaItem(id: ItemID(serverID: "s1", key: "e1"), type: .episode, title: "Pilot")
        episode.parentID = ItemID(serverID: "s1", key: "season")
        episode.grandparentID = ItemID(serverID: "s1", key: "show")
        var version = MediaVersion(id: "m-e1")
        version.parts = [MediaPart(id: "p-e1", key: "/library/parts/e1/file.mkv")]
        episode.media = [version]
        serve([episode])
        try await offline.download([episode], in: library)
        #expect(library.downloadedIDs == [episode.id, ItemID(serverID: "s1", key: "season"), ItemID(serverID: "s1", key: "show")])
    }

    @Test func theDownloadedFilterListsWhatIsDownloadedAndFollowsChanges() async throws {
        let library = try await offline.library(reachable: true)
        #expect(await eventually { library.revision > 0 })
        await library.sync.waitUntilIdle()
        let browse = library.browseModel("movies", scope: LibraryFilter.allLibraries(ofType: .movie))
        await browse.reload()
        #expect(Set(browse.items.map(\.title)) == ["Alien", "Brazil"])

        browse.options.downloaded = true
        #expect(await eventually { browse.isCurrent && browse.items.isEmpty })
        try await offline.download([alien], in: library)
        #expect(await eventually { browse.isCurrent && browse.items.map(\.title) == ["Alien"] })

        try #require(library.downloads).remove(items: [alien.id])
        #expect(await eventually { browse.isCurrent && browse.items.isEmpty })
        #expect(library.downloadedIDs.isEmpty)
    }

    @Test func offlineAQueueLeavesOutSongsThatAreNotDownloaded() async throws {
        let box = MusicBox()
        let library = try await offline.library(reachable: false, music: box)
        let songs = (1...4).map { song($0) }
        serve(songs)
        try await offline.download([songs[1], songs[3]], in: library)
        #expect(await eventually { library.isUnreachable("s1") })

        library.music.play(songs, startingAt: 3)
        #expect(Set(library.music.queue.entries.map(\.item.id)) == [songs[1].id, songs[3].id])
        #expect(library.music.current?.id == songs[3].id)

        // The song chosen can't play: the queue starts at the first that can.
        library.music.play(songs, startingAt: 0)
        #expect(library.music.current?.id == songs[1].id)
        library.music.stop()
    }
}
