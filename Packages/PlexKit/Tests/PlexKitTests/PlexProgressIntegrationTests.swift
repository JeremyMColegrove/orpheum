import Foundation
import MediaCore
import Testing
@testable import PlexKit

extension LiveSession {
    /// Tests that write to the server run only when asked:
    /// PLEX_TEST_MUTATIONS=1 PLEX_TEST_ITEM=<ratingKey of a movie or episode>.
    static var mutationItem: String? {
        let env = ProcessInfo.processInfo.environment
        guard current != nil, env["PLEX_TEST_MUTATIONS"] == "1" else { return nil }
        return env["PLEX_TEST_ITEM"]
    }
}

/// Verifies progress reporting and watched state: against `FakePlexServer` (a recorded movie) every
/// run, and on the real server too with PLEX_TEST_MUTATIONS=1 PLEX_TEST_ITEM=<ratingKey>. The
/// item's original watched state and resume point are restored afterwards (even if a check fails),
/// but Plex keeps a play-history entry from the scrobble.
@Suite(.tags(.integration))
struct PlexProgressIntegrationTests {
    @Test(arguments: PlexTestAccount.modes(live: LiveSession.mutationItem != nil))
    func timelineAndWatchedStateRoundTrip(_ mode: PlexTestAccount.Mode) async throws {
        let account = try PlexTestAccount.make(mode)
        let ratingKey = try #require(account.isLive ? LiveSession.mutationItem : "3688")
        let api = try await account.backend()
        let id = ItemID(serverID: api.serverID, key: ratingKey)
        let original = try await api.item(id).item
        let duration = try #require(original.duration, "item has no duration")

        func restore() async throws {
            try await api.markWatched(id, watched: original.isWatched)
            if let offset = original.resumePosition {
                try await api.reportProgress(PlaybackProgress(item: id, state: .stopped, position: offset, duration: duration))
            }
        }

        do {
            // Progress: report a resume point and read it back.
            let point = min(120, duration / 2)
            try await api.reportProgress(PlaybackProgress(item: id, state: .playing, position: point, duration: duration))
            try await api.reportProgress(PlaybackProgress(item: id, state: .stopped, position: point, duration: duration))
            let resume = try await api.item(id).item.resumePosition
            #expect(abs((resume ?? 0) - point) < 2, "resume point should be ~\(point)s, got \(String(describing: resume))")

            // Watched, then unwatched.
            try await api.markWatched(id, watched: true)
            #expect(try await api.item(id).item.isWatched)
            try await api.markWatched(id, watched: false)
            #expect(try await !api.item(id).item.isWatched)
        } catch {
            try? await restore()
            throw error
        }
        try await restore()
    }
}
