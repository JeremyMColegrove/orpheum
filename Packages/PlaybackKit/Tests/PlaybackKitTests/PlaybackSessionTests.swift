import Observation
import Foundation
import MediaCore
import MediaCoreTestSupport
import Testing
@testable import PlaybackKit

@MainActor
@Suite struct PlaybackSessionTests {
    final class Clock {
        var time: TimeInterval = 0
    }

    let server = FakeServer()
    let clock = Clock()
    private(set) var created: [FakePlayer] = []

    /// - Parameter failing: engines whose `load` throws that error.
    func session(failing: [EngineChoice: PlaybackError] = [:],
                 configure: @escaping @MainActor (FakePlayer) -> Void = { _ in }) -> (PlaybackSession, () -> [FakePlayer]) {
        var players: [FakePlayer] = []
        let clock = clock
        let session = PlaybackSession(backend: server, now: { clock.time }) { engine in
            let player = FakePlayer(engine: engine)
            player.loadError = failing[engine]
            configure(player)
            players.append(player)
            return player
        }
        return (session, { players })
    }

    func player(_ session: PlaybackSession) throws -> FakePlayer {
        try #require(session.player as? FakePlayer)
    }

    @Test func resumeRule() {
        var item = MediaItem(id: ItemID(serverID: "s", key: "1"), type: .movie, title: "M")
        item.duration = 1_000
        #expect(PlaybackSession.resumePosition(for: item) == 0)
        item.resumePosition = 3
        #expect(PlaybackSession.resumePosition(for: item) == 0, "the first seconds mean start over")
        item.resumePosition = 400
        #expect(PlaybackSession.resumePosition(for: item) == 400)
        item.resumePosition = 960
        #expect(PlaybackSession.resumePosition(for: item) == 0, "the last 5 % means finished")
    }

    @Test func startsAtTheResumePositionOnTheChosenEngine() async throws {
        let (session, players) = session()
        try await session.start(Episode.detail(resume: 400))
        let player = try player(session)
        #expect(players().map(\.engine) == [.avPlayer])
        #expect(player.loaded?.startAt == 400)
        #expect(player.loaded?.source.source.url.absoluteString == "https://server.test/library/parts/1/file.mp4?token=t")
        #expect(player.calls == ["play"])
        // Only the sidecars this engine can show are passed on as tracks; both are handed over.
        #expect(player.loaded?.source.sidecarSubtitles.map(\.id) == ["x-srt", "x-ass"])
        #expect(session.subtitleStreams.map(\.id) == ["s-en", "s-fr", "x-srt"], "PGS and ASS are not offered on AVPlayer")
        #expect(session.selectedAudio?.id == "a-en")
        #expect(player.selectedSubtitleTrack == nil, "subtitles off by default")
    }

    @Test func thePlanIsExposed() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail())
        let plan = try #require(session.plan)
        #expect(plan.engine == .avPlayer)
        #expect(plan.fallbacks == [.mpv])
        #expect(plan.audio?.streamID == "a-en")
        #expect(plan.video?.dolbyVision == .baseLayer, "the conservative environment assumes an SDR display")
    }

    /// An engine that can't open the file hands over to the plan's next engine, at the same position.
    @Test func failedOpenFallsBackToTheNextEngine() async throws {
        let (session, players) = session(failing: [.avPlayer: .cannotOpen("refused")])
        try await session.start(Episode.detail(resume: 400))
        #expect(players().map(\.engine) == [.avPlayer, .mpv])
        #expect(players()[0].calls == ["stop"], "the failed player is released")
        let mpv = try player(session)
        #expect(mpv.loaded?.startAt == 400)
        #expect(mpv.calls == ["play"])
        #expect(session.engine == .mpv)
        #expect(session.plan?.engine == .mpv)
        #expect(session.plan?.fallbacks == [])
        #expect(session.engineFailures.map(\.engine) == [.avPlayer], "the fallback is recorded for the stats overlay")
        #expect(session.engineFailures.first?.error == .cannotOpen("refused"))
        #expect(session.subtitleStreams.count == 5, "MPV's subtitles, not AVPlayer's")
    }

    @Test func networkFailuresDontTryAnotherEngine() async throws {
        let (session, players) = session(failing: [.avPlayer: .network("offline")])
        await #expect(throws: PlaybackSession.SessionError.playback(.network("offline"))) {
            try await session.start(Episode.detail())
        }
        #expect(players().map(\.engine) == [.avPlayer])
    }

    @Test func whenEveryEngineFailsTheLastErrorIsThrown() async throws {
        let (session, players) = session(failing: [.avPlayer: .unsupported("a"), .mpv: .engine("b")])
        await #expect(throws: PlaybackSession.SessionError.playback(.engine("b"))) {
            try await session.start(Episode.detail())
        }
        #expect(players().map(\.engine) == [.avPlayer, .mpv])
        #expect(session.player == nil)
    }

    @Test func explicitStartOverridesResume() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(resume: 400), startAt: 0)
        #expect(try player(session).loaded?.startAt == 0)
    }

    @Test func appliesRememberedTracks() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), preferences: .init(audioLanguage: "fre", subtitleLanguage: "eng", subtitleOffset: -0.5))
        let player = try player(session)
        #expect(session.selectedAudio?.id == "a-fr")
        #expect(player.selectedAudioTrack == TrackID(rawValue: "a1"), "second audio stream → engine's second audio track")
        #expect(session.selectedSubtitle?.id == "s-en")
        #expect(player.selectedSubtitleTrack == TrackID(rawValue: "s0"))
        #expect(player.subtitleOffset == -0.5)
    }

    /// Another episode: its stream IDs differ, so the remembered track is found by its description,
    /// here the second English track (DTS), which also takes the file to an engine that plays it.
    @Test func aRememberedTrackPicksTheSameKindOfTrackInAnotherEpisode() async throws {
        let (session, _) = session()
        let hint = TrackHint(streamID: "other-episode-dts", language: "en", codec: "dca")
        try await session.start(Episode.detail(), preferences: .init(audioLanguage: "en", audioTrack: hint))
        #expect(session.selectedAudio?.id == "a-dts")
        #expect(session.engine == .mpv)
    }

    @Test func aRememberedSubtitleWinsOverTheAutomaticOne() async throws {
        let (session, _) = session()
        let hint = TrackHint(streamID: "s-fr", language: "fr")
        try await session.start(Episode.detail(), preferences: .init(subtitleLanguage: "en", subtitleMode: .always,
                                                                     subtitleTrack: hint))
        #expect(session.selectedSubtitle?.id == "s-fr")
    }

    @Test func subtitlesOffEverywhereIgnoreARememberedSubtitle() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), preferences: .init(subtitleMode: .off, subtitleTrack: TrackHint(streamID: "s-fr")))
        #expect(session.selectedSubtitle == nil)
    }

    @Test func trackHintMatching() {
        let streams = [
            Episode.stream("1", .audio, codec: "truehd", language: "en") { $0.title = "Main"; $0.channels = 8 },
            Episode.stream("2", .audio, codec: "ac3", language: "en") { $0.title = "Commentary"; $0.channels = 2 },
            Episode.stream("3", .audio, codec: "ac3", language: "ja") { $0.channels = 2 },
        ]
        #expect(TrackHint(streamID: "2").match(in: streams)?.id == "2", "same file: by stream ID")
        #expect(TrackHint(language: "eng", title: "commentary").match(in: streams)?.id == "2", "title, any case")
        #expect(TrackHint(language: "en", codec: "ac3", channels: 2).match(in: streams)?.id == "2")
        #expect(TrackHint(language: "en", codec: "eac3").match(in: streams)?.id == "1", "no better match: the first")
        #expect(TrackHint(language: "de").match(in: streams) == nil, "language not in the file")
        let subtitles = [Episode.stream("f", .subtitle, codec: "srt", language: "en", forced: true),
                         Episode.stream("n", .subtitle, codec: "srt", language: "en")]
        #expect(TrackHint(language: "en", forced: false).match(in: subtitles)?.id == "n")
        #expect(TrackHint(language: "en", forced: true).match(in: subtitles)?.id == "f")
    }

    @Test func sidecarSubtitleMapsByStreamID() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), preferences: .init(subtitleLanguage: "de"))
        #expect(try player(session).selectedSubtitleTrack == TrackID(rawValue: "sidecar-x-srt"))
    }

    @Test func rememberedTrackChoicesAreReported() async throws {
        let (session, _) = session()
        var choices: [PlaybackSession.TrackChoice] = []
        session.onTrackChoice = { choices.append($0) }
        try await session.start(Episode.detail())
        try await session.selectSubtitle(session.subtitleStreams[1])
        session.setSubtitleOffset(1.5)
        try await session.selectSubtitle(nil)
        #expect(choices.map(\.subtitleLanguage) == ["fr", "fr", nil])
        #expect(choices.map(\.subtitlesOn) == [true, true, false])
        #expect(choices.last?.subtitleOffset == 1.5)
        #expect(choices.first?.subtitle?.streamID == "s-fr")
        #expect(choices.last?.subtitle == nil)
        #expect(choices.last?.audio?.streamID == "a-en")
    }

    /// DTS can't play in AVPlayer: choosing it reopens the file in MPV where it was.
    @Test func audioAVPlayerCantPlayReopensInMPV() async throws {
        let (session, players) = session()
        try await session.start(Episode.detail())
        try player(session).currentTime = 321
        try await session.selectAudio(try #require(session.audioStreams.first { $0.id == "a-dts" }))
        #expect(players().map(\.engine) == [.avPlayer, .mpv])
        #expect(players()[0].calls.last == "stop")
        let mpv = try player(session)
        #expect(mpv.loaded?.startAt == 321)
        #expect(mpv.selectedAudioTrack == TrackID(rawValue: "a2"))
        #expect(session.engine == .mpv)
        #expect(session.subtitleStreams.map(\.id) == ["s-en", "s-fr", "pgs", "x-srt", "x-ass"], "MPV offers every subtitle")
    }

    @Test func playableAudioSwitchesInPlace() async throws {
        let (session, players) = session()
        try await session.start(Episode.detail())
        try await session.selectAudio(session.audioStreams[1])
        #expect(players().count == 1)
        #expect(try player(session).selectedAudioTrack == TrackID(rawValue: "a1"))
    }

    // MARK: Timeline

    @Test func timelineCadenceAndEvents() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(resume: 100))
        let player = try player(session)

        await session.handle(.state(.playing))
        for second in stride(from: 101.0, through: 125, by: 1) {
            clock.time += 1
            player.currentTime = second
            await session.handle(.time(second))
        }
        player.state = .paused
        await session.handle(.state(.paused))
        await session.handle(.seeked(500))
        player.state = .playing
        await session.handle(.state(.playing))
        await session.handle(.state(.ended))

        let reports = server.progress.map { "\($0.state.rawValue)@\(Int($0.position))" }
        #expect(reports == ["playing@100", "playing@110", "playing@120", "paused@125", "paused@500", "playing@125", "stopped@1000"])
        #expect(server.progress.allSatisfy { $0.playSessionID == "session-1" && $0.duration == 1_000 && $0.item.key == "100" })
    }

    /// Time reports come several times a second. What views read must change only when it really
    /// does: every needless notification redrew the player screen and its controls (an open
    /// Subtitles or Audio menu flickered).
    @Test func timeTicksDontNotifyWhatTheyDontChange() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(resume: 100))
        let player = try player(session)
        await session.handle(.state(.playing))
        await session.handle(.time(100))

        let notified = Notified()
        withObservationTracking {
            _ = session.hidesPicture
            _ = session.skipMarker
            _ = session.nextUp
            _ = session.nextUpAutoplayAt
            _ = session.autoSkipped
            _ = session.state
            // What the player screen reads (its picture layers, the window's shape, the menus).
            _ = session.player
            _ = session.loadingPlayer
            _ = session.standbyPlayer
            _ = session.videoAspectRatio
            _ = session.duration
            _ = session.subtitleStreams
            _ = session.selectedSubtitle
            _ = session.audioStreams
            _ = session.selectedAudio
        } onChange: {
            notified.fired = true
        }
        for tick in 1...20 {
            let time = 100 + Double(tick) * 0.1
            clock.time += 0.1
            player.currentTime = time
            await session.handle(.time(time))
        }
        #expect(!notified.fired)
    }

    final class Notified: @unchecked Sendable { var fired = false }

    @Test func noReportsWhilePausedAndStopReportsTheEnd() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail())
        let player = try player(session)
        await session.handle(.state(.playing))
        player.state = .paused
        await session.handle(.state(.paused))
        clock.time += 60
        await session.handle(.time(0))
        player.currentTime = 42
        await session.stop()
        #expect(server.progress.map(\.state) == [.playing, .paused, .stopped])
        #expect(server.progress.last?.position == 42)
        #expect(player.calls.last == "stop")
        #expect(session.player == nil)
    }

    @Test func progressFailuresNeverInterruptPlayback() async throws {
        server.failProgress = true
        let (session, _) = session()
        try await session.start(Episode.detail())
        await session.handle(.state(.playing))
        #expect(try player(session).state == .playing)
    }

    // MARK: Prompts

    @Test func introSkipPrompt() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(markers: [Episode.intro]))
        await session.handle(.time(29))
        #expect(session.skipMarker == nil)
        await session.handle(.time(30))
        #expect(session.skipMarker == Episode.intro)
        await session.handle(.time(89.5))
        #expect(session.skipMarker == nil, "not offered in the last second")
        await session.handle(.time(45))
        await session.skip()
        #expect(try player(session).calls.last == "seek 90.0")
        #expect(session.skipMarker == nil)
    }

    @Test func finalCreditsOfferTheNextEpisodeInsteadOfSkipping() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(markers: [Episode.intro, Episode.credits]), next: Episode.next)
        await session.handle(.time(940))
        #expect(session.nextUp == nil)
        await session.handle(.time(951))
        #expect(session.nextUp == Episode.next)
        #expect(session.skipMarker == nil)
        session.dismissNextUp()
        await session.handle(.time(955))
        #expect(session.nextUp == nil, "stays dismissed")
    }

    @Test func creditsWithoutANextEpisodeCanBeSkipped() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(markers: [Episode.credits]))
        await session.handle(.time(951))
        #expect(session.skipMarker == Episode.credits)
        #expect(session.nextUp == nil)
    }

    @Test func withoutMarkersNextUpComesInTheLast30Seconds() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), next: Episode.next)
        await session.handle(.time(960))
        #expect(session.nextUp == nil)
        await session.handle(.time(975))
        #expect(session.nextUp == Episode.next)
        await session.handle(.seeked(100))
        #expect(session.nextUp == nil, "seeking back withdraws it")
    }

    @Test func autoSkipJumpsOverTheIntroOnceAndOffersWatch() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(markers: [Episode.intro]), startAt: 0,
                                preferences: .init(autoSkip: [.intro]))
        await session.handle(.time(31))
        #expect(try player(session).calls.last == "seek 90.0")
        #expect(session.autoSkipped == Episode.intro)
        #expect(session.skipMarker == nil)
        await session.handle(.time(91))
        #expect(session.autoSkipped == Episode.intro, "the Watch undo stays for a few seconds")
        await session.handle(.time(96))
        #expect(session.autoSkipped == nil)
        // Seeking back into the intro plays it, with the manual skip button.
        await session.handle(.seeked(40))
        #expect(try player(session).calls.last == "seek 90.0", "no second auto-skip")
        #expect(session.skipMarker == Episode.intro)
    }

    @Test func watchSkippedGoesBackAndPlaysTheIntro() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(markers: [Episode.intro]), startAt: 0, preferences: .init(autoSkip: [.intro]))
        await session.handle(.time(31))
        await session.watchSkipped()
        #expect(try player(session).calls.last == "seek 30.0")
        await session.handle(.seeked(30))
        await session.handle(.time(31))
        #expect(try player(session).calls.last == "seek 30.0", "not skipped again")
        #expect(session.skipMarker == nil, "nor offered: the user chose to watch it")
    }

    @Test func autoSkipLeavesTheFinalCreditsToNextUp() async throws {
        let (session, _) = session()
        let early = Marker(kind: .credits, start: 500, end: 520, isFinal: false)
        try await session.start(Episode.detail(markers: [early, Episode.credits]), startAt: 0, next: Episode.next,
                                preferences: .init(autoSkip: [.credits]))
        await session.handle(.time(501))
        #expect(try player(session).calls.last == "seek 520.0")
        await session.handle(.seeked(520))
        await session.handle(.time(951))
        #expect(try player(session).calls.last == "seek 520.0", "final credits are not auto-skipped")
        #expect(session.nextUp == Episode.next)
    }

    @Test func autoplayCountsDownFromTheFinalCredits() async throws {
        let (session, _) = session()
        var autoplayed: [MediaItem] = []
        session.onAutoplayNext = { autoplayed.append($0) }
        try await session.start(Episode.detail(markers: [Episode.credits]), next: Episode.next, preferences: .init(autoplayNext: true))
        await session.handle(.time(951))
        #expect(session.nextUpAutoplayAt == 960)
        await session.handle(.time(959))
        #expect(autoplayed.isEmpty)
        await session.handle(.time(960))
        await session.handle(.time(961))
        #expect(autoplayed == [Episode.next], "fires once")
    }

    @Test func dismissingStopsTheCountdown() async throws {
        let (session, _) = session()
        var autoplayed: [MediaItem] = []
        session.onAutoplayNext = { autoplayed.append($0) }
        try await session.start(Episode.detail(markers: [Episode.credits]), next: Episode.next, preferences: .init(autoplayNext: true))
        await session.handle(.time(951))
        session.dismissNextUp()
        #expect(session.nextUpAutoplayAt == nil)
        await session.handle(.time(970))
        await session.handle(.state(.ended))
        #expect(autoplayed.isEmpty)
    }

    @Test func withoutMarkersAutoplayWaitsForTheEnd() async throws {
        let (session, _) = session()
        var autoplayed: [MediaItem] = []
        session.onAutoplayNext = { autoplayed.append($0) }
        try await session.start(Episode.detail(), next: Episode.next, preferences: .init(autoplayNext: true))
        await session.handle(.time(975))
        #expect(session.nextUp == Episode.next)
        #expect(session.nextUpAutoplayAt == 1_000)
        #expect(autoplayed.isEmpty)
        await session.handle(.state(.ended))
        #expect(autoplayed == [Episode.next])
    }

    @Test func withoutAutoplayNothingPlaysByItself() async throws {
        let (session, _) = session()
        var autoplayed: [MediaItem] = []
        session.onAutoplayNext = { autoplayed.append($0) }
        try await session.start(Episode.detail(markers: [Episode.credits]), next: Episode.next)
        await session.handle(.time(990))
        await session.handle(.state(.ended))
        #expect(session.nextUpAutoplayAt == nil)
        #expect(autoplayed.isEmpty)
    }
}
