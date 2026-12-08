import Foundation
import MediaCore
import Testing
@testable import PlexKit

/// Reads a server's playlists: `FakePlexServer` on every run, the real one too with
/// `PLEX_TEST_LIVE=1`. Never writes: `GET /playlists/{id}` (which marks a playlist changed) is
/// never called. RECORD=1 re-records Fixtures/plex/server/playlists*.json (scrubbed) from the live run.
@Suite(.tags(.integration))
struct PlexPlaylistReadIntegrationTests {
    @Test(arguments: PlexTestAccount.modes())
    func listsPlaylistsAndReadsEntries(_ mode: PlexTestAccount.Mode) async throws {
        let account = try PlexTestAccount.make(mode)
        let server = try await account.backend()
        let api = try #require(server.playlists as? PlexPlaylistAPI)
        let before = try await api.playlists()
        try await account.record(server, PlexPlaylistAPI.Endpoint.list(server), as: "server/playlists.json")
        if !account.isLive { #expect(before.contains { $0.itemCount > 0 }, "the fake has playlists with entries") }
        guard let playlist = before.first(where: { $0.itemCount > 0 }) else { return }
        try await account.record(server, PlexPlaylistAPI.Endpoint.items(server, playlist: playlist.id.key, start: 0, size: 2),
                                 as: "server/playlist-items.json")
        var entries: [PlaylistEntry] = []
        for try await page in api.entries(of: playlist.id) { entries += page }
        #expect(entries.count == playlist.itemCount)
        #expect(Set(entries.map(\.id)).count == entries.count, "entry IDs are unique")
        if playlist.contentsAreEditable {
            #expect(entries.allSatisfy { Int($0.id.rawValue) != nil }, "manual playlists have Plex's numeric entry IDs")
        }
        #expect(entries.allSatisfy { playlist.kind.accepts($0.item.type) })
        #expect(entries.allSatisfy { !$0.item.media.isEmpty }, "entries are playable as they are")

        // Reading changed nothing.
        let after = try await api.playlists()
        #expect(after.map(\.updatedAt) == before.map(\.updatedAt))
    }
}

/// Creates, edits and deletes throwaway playlists ("Orpheum test — delete me"); never touches
/// existing ones. Each is deleted afterwards, even when a check fails. Runs against
/// `FakePlexServer` every time, and against the real server too with PLEX_TEST_MUTATIONS=1.
@Suite(.tags(.integration))
struct PlexPlaylistMutationIntegrationTests {
    static let title = "Orpheum test — delete me"
    static let modes = PlexTestAccount.modes(live: ProcessInfo.processInfo.environment["PLEX_TEST_MUTATIONS"] == "1")

    func firstItems(_ server: PlexServerAPI, library type: ItemType, of itemType: ItemType, count: Int) async throws -> [MediaItem] {
        let library = try #require(try await server.libraries().first { $0.type == type }, "no \(type.rawValue) library")
        var items: [MediaItem] = []
        for try await page in server.pages(in: library, type: itemType, filters: []) {
            items += page
            if items.count >= count { break }
        }
        return Array(items.prefix(count))
    }

    func entries(_ api: PlexPlaylistAPI, _ playlist: Playlist) async throws -> [PlaylistEntry] {
        var entries: [PlaylistEntry] = []
        for try await page in api.entries(of: playlist.id) { entries += page }
        return entries
    }

    /// Runs `body` on a new playlist and deletes it afterwards.
    func withPlaylist(_ api: PlexPlaylistAPI, kind: Playlist.Kind, items: [MediaItem] = [],
                      _ body: (Playlist) async throws -> Void) async throws {
        let playlist = try await api.create(title: Self.title, kind: kind, items: items)
        do {
            try await body(playlist)
        } catch {
            try? await api.delete(playlist.id)
            throw error
        }
        try await api.delete(playlist.id)
        await #expect(throws: MediaError.notFound) { try await api.playlist(playlist.id) }
    }

    @Test(arguments: Self.modes)
    func audioPlaylistLifecycle(_ mode: PlexTestAccount.Mode) async throws {
        let account = try PlexTestAccount.make(mode)
        let server = try await account.backend()
        let api = try #require(server.playlists as? PlexPlaylistAPI)
        let tracks = try await firstItems(server, library: .artist, of: .track, count: 5)
        try #require(tracks.count == 5, "needs 5 songs")

        try await withPlaylist(api, kind: .audio) { created in
            #expect(created.itemCount == 0 && created.kind == .audio && !created.isSmart)
            #expect(created.title == Self.title)

            // Add, in order.
            let added = try await api.add(Array(tracks.prefix(4)), to: created)
            #expect(added.requested == 4 && added.added == 4)
            #expect(added.playlist.itemCount == 4)
            var current = try await entries(api, created)
            #expect(current.map(\.item.id) == tracks.prefix(4).map(\.id))

            // A song already there is skipped, and said so.
            let duplicate = try await api.add([tracks[0]], to: created)
            #expect(duplicate.requested == 1 && duplicate.added == 0 && duplicate.skipped == 1)

            // Reorder: reversed, through the planned moves.
            let target = current.map(\.id).reversed() as [PlaylistEntryID]
            let moves = try #require(PlaylistReorder.moves(from: current.map(\.id), to: target))
            for move in moves { try await api.move(move.entry, after: move.after, in: created) }
            current = try await entries(api, created)
            #expect(current.map(\.id) == target)

            // One entry to the start (no `after`).
            let last = try #require(current.last)
            try await api.move(last.id, after: nil, in: created)
            current = try await entries(api, created)
            #expect(current.first?.id == last.id)

            // Remove one, then the same one again (already gone: no error).
            let removed = current[1].id
            try await api.remove([removed], from: created)
            try await api.remove([removed], from: created)
            current = try await entries(api, created)
            #expect(current.count == 3 && !current.map(\.id).contains(removed))

            // Rename and describe; edits move updatedAt.
            let renamed = try await api.update(created.id, title: Self.title + " (renamed)", summary: "From the integration tests")
            #expect(renamed.title == Self.title + " (renamed)")
            #expect(renamed.summary == "From the integration tests")
            #expect(renamed.itemCount == 3)

            // Picture: the playlist's own mosaic, uploaded back as its picture.
            let mosaic = try #require(renamed.image.flatMap { server.imageURL(for: $0, width: 200, height: 200) })
            let (jpeg, _) = try await account.session.data(from: mosaic)
            try await api.setImage(jpeg, for: created.id)
            #expect(try await api.playlist(created.id).hasCustomImage)

            // Empty it; the playlist stays.
            try await api.removeAll(from: created)
            #expect(try await api.playlist(created.id).itemCount == 0)
            #expect(try await entries(api, created).isEmpty)
        }
    }

    @Test(arguments: Self.modes)
    func videoPlaylistTakesMoviesAndSeasons(_ mode: PlexTestAccount.Mode) async throws {
        let server = try await PlexTestAccount.make(mode).backend()
        let api = try #require(server.playlists as? PlexPlaylistAPI)
        let movie = try #require(try await firstItems(server, library: .movie, of: .movie, count: 1).first)
        let season = try #require(try await firstItems(server, library: .show, of: .season, count: 1).first)
        let episodes = try await server.children(of: season.id)

        try await withPlaylist(api, kind: .video, items: [movie, season]) { created in
            #expect(created.kind == .video)
            #expect(created.itemCount == 1 + episodes.count, "a season adds its episodes")
            let current = try await entries(api, created)
            #expect(current.first?.item.id == movie.id)
            #expect(current.dropFirst().map(\.item.id) == episodes.map(\.id))
        }
    }
}
