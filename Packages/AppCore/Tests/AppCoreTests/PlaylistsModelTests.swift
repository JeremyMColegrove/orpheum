import Foundation
@testable import LibraryStore
import MediaCore
import MediaCoreTestSupport
import Testing
@testable import AppCore

@MainActor
@Suite struct PlaylistsModelTests {
    static let library = Library(id: "3", serverID: "s", title: "Music", type: .artist, updatedAt: nil)

    let store: LibraryStore
    let server = FakePlaylistServer(serverID: "s")
    let model: PlaylistsModel
    final class Played { var songs: [String] = []; var index: Int?; var shuffled = false }
    let played = Played()

    static func song(_ key: String, album: String = "a") -> MediaItem {
        var item = MediaItem(id: ItemID(serverID: "s", key: key), type: .track, title: key)
        item.parentID = ItemID(serverID: "s", key: album)
        item.duration = 100
        return item
    }

    static let album = MediaItem(id: ItemID(serverID: "s", key: "a"), type: .album, title: "Album")
    static let albumSongs = ["a1", "a2", "a3"].map { song($0) }
    static let songs = (1...6).map { song("t\($0)", album: "b") }

    init() async throws {
        store = try LibraryStore.inMemory()
        try await store.saveLibraries([Self.library], serverID: "s")
        try await store.upsert([Self.album] + Self.albumSongs + Self.songs, in: Self.library)
        let server = server, played = played
        server.setContents(Self.albumSongs, of: Self.album.id)
        model = PlaylistsModel(
            store: store,
            backend: { _ in server },
            leaves: { item in item.type == .album ? Self.albumSongs : [item] },
            play: { songs, index, shuffled in
                played.songs = songs.map(\.id.key)
                played.index = index
                played.shuffled = shuffled
            })
    }

    /// Seeds the server, syncs it into the store and loads the model.
    func seeded(_ title: String, _ keys: [String], smart: Bool = false) async throws -> Playlist {
        let playlist = server.seed(title, smart: smart, items: keys.map { Self.song($0, album: $0.hasPrefix("a") ? "a" : "b") })
        try await syncPlaylists()
        await model.reload()
        return playlist
    }

    /// What a sync does with the server's playlists (without touching the library).
    func syncPlaylists() async throws {
        let listing = try await server.playlists()
        let (stale, _) = try await store.savePlaylistListing(listing, serverID: "s", listedAt: Date())
        for playlist in stale {
            var entries: [PlaylistEntry] = []
            for try await page in server.entries(of: playlist.id) { entries += page }
            _ = try await store.saveFetchedEntries(entries, of: playlist, fetchStarted: Date())
        }
    }

    func shown(_ id: PlaylistID) -> [String]? { model.entries[id]?.map(\.item.id.key) }
    func onServer(_ id: PlaylistID) async throws -> [String] {
        var keys: [String] = []
        for try await page in server.entries(of: id) { keys += page.map(\.item.id.key) }
        return keys
    }
    func saved(_ id: PlaylistID) async throws -> [String]? { try await store.entries(of: id)?.map(\.item.id.key) }

    // MARK: Lists

    @Test func listsAndRecentRow() async throws {
        let road = try await seeded("Road Trip", ["t1"])
        _ = try await seeded("Gym", [])
        #expect(model.playlists.map(\.title) == ["Gym", "Road Trip"], "never played: most recently changed first")
        await model.play(road.id)
        #expect(model.recent.first?.title == "Road Trip")
        model.order = .title
        await model.reload()
        #expect(model.playlists.map(\.title) == ["Gym", "Road Trip"])
    }

    // MARK: Picker

    @Test func pickerGreysOutPlaylistsThatAlreadyHoldEverything() async throws {
        let full = try await seeded("Full", ["a1", "a2", "a3"])
        let part = try await seeded("Part", ["a1"])
        let smart = try await seeded("Smart", [], smart: true)
        _ = server.seed("Films", kind: .video)
        await model.reload()

        let albumChoices = try await model.choices(for: [Self.album])
        #expect(Set(albumChoices.map(\.playlist.title)) == ["Full", "Part"], "no smart or video playlists")
        #expect(albumChoices.first { $0.id == full.id }?.alreadyHoldsAll == true)
        #expect(albumChoices.first { $0.id == part.id }?.alreadyHoldsAll == false)

        let songChoices = try await model.choices(for: [Self.song("a1")])
        #expect(songChoices.allSatisfy { $0.alreadyHoldsAll })
        _ = smart
    }

    // MARK: Adding

    @Test func addShowsAtOnceThenTakesTheServersIDs() async throws {
        let road = try await seeded("Road Trip", ["t1"])
        server.hold()
        await model.add([Self.album], to: road.id)
        #expect(shown(road.id) == ["t1", "a1", "a2", "a3"], "shown before the server answers")
        #expect(model.playlist(road.id)?.itemCount == 4)
        #expect(model.entries[road.id]!.dropFirst().allSatisfy { PlaylistsModel.isStandIn($0.id) })

        server.release()
        await model.settled()
        #expect(shown(road.id) == ["t1", "a1", "a2", "a3"])
        #expect(!model.entries[road.id]!.contains { PlaylistsModel.isStandIn($0.id) })
        #expect(try await onServer(road.id) == ["t1", "a1", "a2", "a3"])
        #expect(try await saved(road.id) == ["t1", "a1", "a2", "a3"])
        #expect(model.notice?.message == "Added 3 songs to “Road Trip”")
        #expect(server.requests == ["add 1 to \(road.id.key)"], "the album goes as one request")
    }

    @Test func addingWhatsAlreadyThereSaysSo() async throws {
        let road = try await seeded("Road Trip", ["a1", "t1"])
        await model.add([Self.album], to: road.id)
        await model.settled()
        #expect(shown(road.id) == ["a1", "t1", "a2", "a3"])
        #expect(model.notice?.message == "Added 2 of 3 songs to “Road Trip”")

        await model.add([Self.song("t1")], to: road.id)
        await model.settled()
        #expect(model.notice?.message == "Already in “Road Trip”")
        #expect(shown(road.id) == ["a1", "t1", "a2", "a3"])
    }

    @Test func aQuietAddShowsNoToast() async throws {
        let road = try await seeded("Road Trip", ["t1"])
        await model.add([Self.song("t2")], to: road.id, announces: false)
        await model.settled()
        #expect(try await onServer(road.id) == ["t1", "t2"])
        #expect(model.notice == nil)
    }

    @Test func aFailedAddIsTakenBackWithAnAlert() async throws {
        let road = try await seeded("Road Trip", ["t1"])
        server.failNext(MediaError.serverUnreachable)
        await model.add([Self.song("t2")], to: road.id)
        await model.settled()
        #expect(shown(road.id) == ["t1"])
        #expect(try await saved(road.id) == ["t1"])
        #expect(model.alert?.title == "Server Unavailable")
    }

    @Test func refusedLocallyWithoutAskingTheServer() async throws {
        let smart = try await seeded("Smart", ["t1"], smart: true)
        await model.add([Self.song("t2")], to: smart.id)
        #expect(model.alert?.title == "Smart Playlist")
        #expect(server.requests.isEmpty)

        let road = try await seeded("Road Trip", [])
        model.alert = nil
        await model.add([FakeLibraryServer.movie("Heat", key: "m1", server: "s")], to: road.id)
        #expect(model.alert?.title == "Can't Add This")
        #expect(server.requests.isEmpty)
    }

    // MARK: Removing

    @Test func removeShowsAtOnceAndSaysHowMany() async throws {
        let road = try await seeded("Road Trip", ["t1", "t2", "t3", "t4"])
        await model.open(road.id)
        let entries = try #require(model.entries[road.id])
        server.hold()
        await model.remove([entries[1].id, entries[3].id], from: road.id)
        #expect(shown(road.id) == ["t1", "t3"], "gone at once")
        server.release()
        await model.settled()
        #expect(try await onServer(road.id) == ["t1", "t3"])
        let notice = try #require(model.notice)
        #expect(notice.message == "Removed 2 songs from “Road Trip”")
        #expect(notice.isRemoval)
    }

    // MARK: Moving

    @Test func dragIsTheFewestMovesAndShowsAtOnce() async throws {
        let road = try await seeded("Road Trip", ["t1", "t2", "t3", "t4", "t5"])
        await model.open(road.id)
        server.hold()
        await model.move(in: road.id, fromOffsets: [4], toOffset: 0)
        #expect(shown(road.id) == ["t5", "t1", "t2", "t3", "t4"])
        server.release()
        await model.settled()
        #expect(try await onServer(road.id) == ["t5", "t1", "t2", "t3", "t4"])
        #expect(server.requests.count == 1)
    }

    /// Moving a song added a moment ago: the move waits for the add and goes with the server's ID.
    @Test func editsOfAJustAddedSongGoWithItsServerID() async throws {
        let road = try await seeded("Road Trip", ["t1", "t2"])
        await model.open(road.id)
        server.hold()
        await model.add([Self.song("t3")], to: road.id)
        await model.move(in: road.id, fromOffsets: [2], toOffset: 0)
        #expect(shown(road.id) == ["t3", "t1", "t2"])
        let standIn = model.entries[road.id]![0].id
        #expect(PlaylistsModel.isStandIn(standIn))
        server.release()
        await model.settled()
        #expect(try await onServer(road.id) == ["t3", "t1", "t2"])
        #expect(!server.requests.contains { $0.contains("local-") }, "stand-ins never reach the server")

        await model.remove([standIn], from: road.id)
        await model.settled()
        #expect(try await onServer(road.id) == ["t1", "t2"], "the old stand-in still finds its entry")
    }

    /// A failed edit is taken back without undoing the ones after it.
    @Test func aFailureInTheMiddleKeepsTheRest() async throws {
        let road = try await seeded("Road Trip", ["t1", "t2", "t3"])
        await model.open(road.id)
        server.hold()
        await model.move(in: road.id, fromOffsets: [2], toOffset: 0)       // t3 t1 t2
        await model.add([Self.song("t4")], to: road.id)                      // + t4
        #expect(shown(road.id) == ["t3", "t1", "t2", "t4"])
        server.failNext(MediaError.http(status: 500))
        server.release()
        await model.settled()
        #expect(shown(road.id) == ["t1", "t2", "t3", "t4"])
        #expect(try await onServer(road.id) == ["t1", "t2", "t3", "t4"])
        #expect(model.alert != nil)
    }

    // MARK: Playlists themselves

    @Test func createWithSongs() async throws {
        let made = try #require(await model.create(title: "  Fresh  ", items: [Self.album]))
        #expect(made.title == "Fresh")
        #expect(shown(made.id) == ["a1", "a2", "a3"])
        #expect(model.playlists.map(\.title).contains("Fresh"))
        #expect(model.notice?.message == "Added to “Fresh”")
        #expect(try await saved(made.id) == ["a1", "a2", "a3"])
    }

    @Test func createRefusesBadInput() async throws {
        #expect(await model.create(title: " ", items: [Self.album]) == nil)
        #expect(model.alert?.title == "Name Needed")
        #expect(await model.create(title: "Empty") == nil, "no items and no server")
        #expect(await model.create(title: "Empty", serverID: "s") != nil)
        #expect(server.requests == ["create Empty"])
    }

    @Test func renameShowsAtOnce() async throws {
        let road = try await seeded("Road Trip", [])
        server.hold()
        let model = model
        let rename = Task { await model.update(road.id, title: "Long Drive") }
        #expect(await eventually { model.playlist(road.id)?.title == "Long Drive" })
        #expect(model.playlists.first?.title == "Long Drive")
        server.release()
        await rename.value
        #expect(model.playlist(road.id)?.title == "Long Drive")
    }

    @Test func renameFailureReverts() async throws {
        let road = try await seeded("Road Trip", [])
        server.failNext(MediaError.serverUnreachable)
        await model.update(road.id, title: "Long Drive")
        #expect(model.playlist(road.id)?.title == "Road Trip")
        #expect(try await store.playlist(road.id)?.title == "Road Trip")

        await model.update(road.id, title: "Long Drive", summary: "for the coast")
        #expect(model.playlist(road.id)?.title == "Long Drive")
        #expect(model.playlist(road.id)?.summary == "for the coast")
        #expect(try await store.playlist(road.id)?.title == "Long Drive")
    }

    @Test func deleteHidesAtOnceAndComesBackOnFailure() async throws {
        let road = try await seeded("Road Trip", ["t1"])
        server.failNext(MediaError.serverUnreachable)
        await model.delete(road.id)
        #expect(model.playlists.map(\.title) == ["Road Trip"])
        #expect(model.alert != nil)

        await model.delete(road.id)
        #expect(model.playlists.isEmpty)
        #expect(try await store.playlist(road.id) == nil)
        #expect(try await server.playlists().isEmpty)
    }

    @Test func playStartsFromTheChosenSongAndCountsAsPlayed() async throws {
        let road = try await seeded("Road Trip", ["t1", "t2", "t3"])
        await model.open(road.id)
        await model.play(road.id, from: model.entries[road.id]![1].id)
        #expect(played.songs == ["t1", "t2", "t3"])
        #expect(played.index == 1)
        await model.play(road.id, shuffled: true)
        #expect(played.index == nil && played.shuffled)
        #expect(try await store.playlist(road.id)?.lastPlayedAt != nil)
    }

    /// Smart playlists refill on the server without saying: opening one fetches it.
    @Test func openingASmartPlaylistFetchesIt() async throws {
        let smart = try await seeded("Most Played", ["t1"], smart: true)
        server.tamper(smart.id, touch: false) { $0 = [PlaylistEntry(id: PlaylistEntryID(rawValue: "item-t2"), item: Self.song("t2", album: "b"))] }
        await model.open(smart.id)
        #expect(shown(smart.id) == ["t2"])
    }

    @Test func aPlaylistDeletedElsewhereGoesAwayWhenOpened() async throws {
        let road = try await seeded("Road Trip", ["t1"])
        try await server.delete(road.id)
        await model.refresh(road.id)
        #expect(model.playlist(road.id) == nil)
        #expect(model.playlists.isEmpty)
    }
}
