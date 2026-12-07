import Foundation
import LibraryStore
import MediaCore
import PlaybackKit
import Testing
@testable import AppCore

@MainActor
@Suite struct NetworkEstimatesTests {
    final class Clock { var now = Date(timeIntervalSince1970: 1_800_000_000) }

    @Test func averagesForgetsWhenOldAndOnANewNetwork() {
        let clock = Clock()
        let estimates = NetworkEstimates(now: { clock.now }, watchesNetwork: false)
        #expect(estimates.estimate(for: "s1") == nil)
        estimates.record(10_000_000, for: "s1")
        estimates.record(20_000_000, for: "s1")
        #expect(estimates.estimate(for: "s1") == 15_000_000, "halfway towards the new reading")
        #expect(estimates.estimate(for: "s2") == nil, "per server")
        clock.now += 31 * 60
        #expect(estimates.estimate(for: "s1") == nil, "stale after 30 minutes")
        estimates.record(8_000_000, for: "s1")
        estimates.pathChanged(to: "wifi")
        #expect(estimates.estimate(for: "s1") == 8_000_000, "the first path seen is not a change")
        estimates.pathChanged(to: "wired")
        #expect(estimates.estimate(for: "s1") == nil)
    }
}

/// Titles start on what the connection carries (Auto).
@MainActor
@Suite struct StartQualityTests {
    /// A 10 Mbps movie on server s1.
    func library(speed: Double?, settings: AppSettings = AppSettings(store: InMemorySettingsStore()),
                 players: PlayerBox = PlayerBox(), speedDelay: Duration = .zero,
                 resume: TimeInterval? = nil) async throws -> (LibraryModel, FakeLibraryServer) {
        let server = FakeLibraryServer(id: "s1", movies: ["Alien"])
        server.state.withLock { state in
            var item = state.items["1"]![0]
            item.media[0].bitrate = 10_000
            item.duration = 6_000
            item.resumePosition = resume
            state.items["1"] = [item]
        }
        let (library, _) = try LibraryModel.test(servers: [.fake("s1")], backends: [server], settings: settings,
                                                          players: players, speed: speed, speedDelay: speedDelay)
        await library.start()
        await library.sync.waitUntilIdle()
        return (library, server)
    }

    func play(_ library: LibraryModel) async throws -> PlayerModel {
        library.play(PlayRequest(item: ItemID(serverID: "s1", key: "1")))
        let player = try #require(library.nowPlaying)
        #expect(await eventually { player.phase == .ready })
        return player
    }

    @Test func aSlowConnectionStartsOnAConversion() async throws {
        let (library, server) = try await library(speed: 6_000_000)
        let player = try await play(library)
        #expect(player.selectedQuality == StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        #expect(player.selectedQualityOption == .auto)
        #expect(server.state.withLock { $0.transcodes.count } == 1)
        #expect(library.network.estimate(for: "s1") == 6_000_000, "kept for the next title")
    }

    @Test func aFastConnectionStartsOnTheOriginal() async throws {
        let (library, server) = try await library(speed: 50_000_000)
        let player = try await play(library)
        #expect(player.selectedQuality == .original)
        #expect(server.state.withLock { $0.transcodes.isEmpty })
    }

    @Test func aConnectionTooSlowToMeasureStartsOnTheLowest() async throws {
        let (library, server) = try await library(speed: 0)   // nothing arrived within the check
        let player = try await play(library)
        #expect(player.selectedQuality == StreamQuality.choices(forFileBitrate: 10_000).last)
        #expect(server.state.withLock { $0.transcodes.count } == 1)
    }

    @Test func whileCheckingTheConnectionTheTimelineShowsTheResumePointAndSeeksMoveIt() async throws {
        let players = PlayerBox()
        let (library, _) = try await library(speed: 50_000_000, players: players, speedDelay: .milliseconds(300), resume: 2_400)
        library.play(PlayRequest(item: ItemID(serverID: "s1", key: "1")))
        let player = try #require(library.nowPlaying)
        #expect(await eventually { player.item != nil })
        #expect(player.phase == .loading)
        #expect(player.currentTime == 2_400, "the resume point, not the start of the movie")
        player.seek(to: 3_000)
        #expect(player.currentTime == 3_000)
        #expect(await eventually { player.phase == .ready })
        #expect(players.all.last?.openedAt == 3_000, "starts where the seek went")
    }

    @Test func theNextTitleUsesWhatWasMeasured() async throws {
        let (library, server) = try await library(speed: nil)   // no speed check available
        library.network.record(3_000_000, for: "s1")            // as measured while playing an earlier title
        let player = try await play(library)
        #expect(player.selectedQuality == StreamQuality(maxBitrate: 2_000, maxHeight: 720))
        #expect(server.state.withLock { $0.transcodes.count } == 1)
    }

    @Test func autoOffWithoutAMaximumPlaysTheOriginal() async throws {
        let settings = AppSettings(store: InMemorySettingsStore())
        settings.autoQuality = false
        let (library, server) = try await library(speed: 1_000_000, settings: settings)
        let player = try await play(library)
        #expect(player.selectedQuality == .original)
        #expect(server.state.withLock { $0.transcodes.isEmpty })
    }
}
