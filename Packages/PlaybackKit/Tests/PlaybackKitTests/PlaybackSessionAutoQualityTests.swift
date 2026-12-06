import Observation
import Foundation
import MediaCore
import MediaCoreTestSupport
import Testing
@testable import PlaybackKit

@MainActor
extension PlaybackSessionTests {
    /// Auto on, playing at 300 s of a 10 Mbps file.
    func autoSession(configure: @escaping @MainActor (FakePlayer) -> Void = { _ in }) async throws -> (PlaybackSession, () -> [FakePlayer]) {
        let (session, players) = session(configure: configure)
        try await session.start(bitrateDetail(10_000), startAt: 300, preferences: .init(autoQuality: true))
        await session.handle(.state(.playing))
        return (session, players)
    }

    func tick(_ session: PlaybackSession, times: Int, speed mbps: Double, buffer: TimeInterval) throws {
        let player = try player(session)
        for _ in 0..<times {
            clock.time += 1
            player.networkSpeed = mbps * 1_000_000
            player.bufferedAhead = buffer
            session.switcher.autoQualityTick()
        }
    }

    @Test func autoStepsDownSeamlesslyInsideTheBuffer() async throws {
        let (session, players) = try await autoSession()
        let old = try player(session)
        try tick(session, times: 5, speed: 6, buffer: 30)
        try await prepared(session)
        let standby = try #require(session.standbyPlayer as? FakePlayer)
        #expect(server.transcodes.last?.quality == StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        #expect(standby.loaded?.startAt == 320, "20 s ahead, inside the 30 s buffer")
        #expect(server.transcodes.last?.offset == 320)
        #expect(!old.calls.contains("stop"), "the original keeps playing meanwhile")
        #expect(old.readAheadHeld, "without reading ahead, so the conversion gets the bandwidth")
        #expect(session.player === old)
        await session.handle(.time(319.5))
        #expect(session.player === old)
        try await reachSwitchPoint(session, 320)
        #expect(session.player === standby)
        #expect(standby.calls.contains("play immediately"), "no wait to judge a buffer it loaded ahead")
        #expect(!old.calls.contains("stop"), "plays on, muted, until its layer is off screen")
        try await waitUntil("the old stream stops", timeout: 2) { old.calls.last == "stop" }
        #expect(session.quality == StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        #expect(session.standbyPlayer == nil)
        #expect(players().count == 2)
    }

    @Test func theStandbysOwnLoadingNeverReachesTheSession() async throws {
        // Replayed at the handover, its `.loading` would flash the spinner and its seek move the timeline.
        let (session, _) = try await autoSession()
        try tick(session, times: 5, speed: 6, buffer: 30)
        try await prepared(session)
        let standby = try #require(session.standbyPlayer as? FakePlayer)
        standby.emit(.state(.loading))
        standby.emit(.seeked(5))
        standby.emit(.state(.paused))
        // A fixed sleep raced the event reader on a busy machine.
        let events = try #require(session.switcher.pendingStandbyEvents)
        try await waitUntil("the backlog is read and dropped", timeout: 2) { events.dropped >= 3 }
        try await reachSwitchPoint(session, 320)
        #expect(session.player === standby)
        #expect(session.state == .playing)
        #expect(session.currentTime == 320)
        standby.emit(.state(.buffering))
        try await waitUntil("its events count once it has taken over", timeout: 1) { session.state == .buffering }
    }

    @Test func aSwitchAtOncesOwnLoadingNeverReachesTheSession() async throws {
        // Replayed once it took over, its `.loading` showed the spinner over a stream that was
        // playing (each `.state` waiting on a progress report kept it up), and told the server it buffered.
        var created = 0
        let (session, _) = try await autoSession { player in
            created += 1
            guard created > 1 else { return }
            player.emit(.state(.loading))
            player.emit(.state(.buffering))
            player.emit(.seeked(5))
        }
        let old = try player(session)
        old.networkSpeed = 6_000_000
        clock.time = 400
        await session.handle(.state(.buffering))
        clock.time = 402.5
        session.switcher.checkStalls()
        await session.switcher.finishedSwitch()
        let next = try player(session)
        #expect(next !== old)
        let reportsBefore = server.progress.count
        next.emit(.state(.playing))
        try await waitUntil("its events count once it has taken over", timeout: 2) { session.state == .playing }
        let reports = server.progress.dropFirst(reportsBefore).map(\.state)
        #expect(!reports.contains(.buffering), "its loading was never reported")
        #expect(session.currentTime != 5, "nor its seek on the timeline")
    }

    @Test func theNewStreamCatchesUpUnderneathBeforeTakingOver() async throws {
        let (session, _) = try await autoSession()
        let old = try player(session)
        try tick(session, times: 5, speed: 6, buffer: 30)
        try await prepared(session)
        let standby = try #require(session.standbyPlayer as? FakePlayer)
        standby.catchesUp = true
        old.currentTime = 320 - 0.08   // it started 80 ms early: ahead of the old stream
        try await reachSwitchPoint(session, 320)
        #expect(session.player === standby)
        #expect(standby.catchUpRates.first.map { $0 < 1 } == true, "slowed down to let the old one catch up")
        #expect(abs(standby.currentTime - old.currentTime) <= QualitySwitcher.inStep)
        #expect(standby.catchUpRates.last == 1)
        #expect(!standby.handoverMuted, "its sound comes on as it takes over")
        #expect(old.handoverMuted, "the old one's goes off")
    }

    @Test func theNewStreamWaitsUntilItHasBufferPastThePoint() async throws {
        // Taking over with too little loaded, it ran dry right after the cut (the spinner at a switch up).
        let (session, _) = try await autoSession { $0.bufferedAhead = 1 }
        try tick(session, times: 5, speed: 6, buffer: 30)
        try await waitUntil("the new stream is open", timeout: 2) { session.standbyPlayer != nil }
        let standby = try #require(session.standbyPlayer as? FakePlayer)
        try await Task.sleep(for: .milliseconds(300))
        #expect(session.switcher.pendingSwitchPoint == nil, "not ready with 1 s loaded")
        standby.bufferedAhead = QualitySwitcher.handoverBuffer
        try await prepared(session)
        #expect(session.switcher.pendingSwitchPoint == 320)
    }

    @Test func aNewStreamStillShortOfBufferAtThePointIsGivenUp() async throws {
        let (session, _) = try await autoSession { $0.bufferedAhead = 1 }
        let old = try player(session)
        try tick(session, times: 5, speed: 6, buffer: 30)
        try await waitUntil("the new stream is open", timeout: 2) { session.standbyPlayer != nil }
        let standby = try #require(session.standbyPlayer as? FakePlayer)
        old.currentTime = 319.5   // the point is 320
        try await prepared(session)
        #expect(session.switcher.pendingSwitchPoint == nil)
        #expect(session.standbyPlayer == nil)
        #expect(standby.calls.last == "stop")
        #expect(!old.readAheadHeld, "the playing stream reads ahead again")
        #expect(session.player === old)
    }

    @Test func aNewStreamThatNeverStartsPlayingIsGivenUpNotInstalled() async throws {
        // Installed anyway, its buffering became the session's: the spinner, after the cut.
        let (session, _) = try await autoSession()
        let old = try player(session)
        try tick(session, times: 5, speed: 6, buffer: 30)
        try await prepared(session)
        let standby = try #require(session.standbyPlayer as? FakePlayer)
        standby.startsPlaying = false
        old.currentTime = 320
        await session.handle(.time(320))
        try await waitUntil("the handover gives up", timeout: QualitySwitcher.handoverTimeout + 2) { session.standbyPlayer == nil }
        #expect(session.player === old, "the old stream plays on")
        #expect(session.state == .playing)
        #expect(standby.calls.last == "stop")
        #expect(!old.readAheadHeld)
        #expect(session.quality == .original)
        #expect(session.lastQualityHandover?.hasPrefix("given up") == true)
    }

    @Test func runningDryLongBeforeTheSwitchPointSwitchesAtOnce() async throws {
        // Its read-ahead held for the standby, the playing stream stalled 15 s short of the
        // point, and stayed frozen: nothing handed over or released it (seen on Apple TV).
        let (session, players) = try await autoSession()
        let old = try player(session)
        try tick(session, times: 5, speed: 6, buffer: 30)
        try await prepared(session)
        let standby = try #require(session.standbyPlayer as? FakePlayer)
        #expect(old.readAheadHeld)
        old.currentTime = 305
        old.state = .buffering
        await session.handle(.state(.buffering))
        try await waitUntil("a new stream opens from where it stopped", timeout: 2) {
            players().count == 3 && session.player === players().last
        }
        #expect(players().last?.loaded?.startAt == 305)
        #expect(standby.calls.last == "stop", "the standby at 320 is dropped")
        #expect(session.quality == StreamQuality(maxBitrate: 4_000, maxHeight: 720))
    }

    @Test func autoWithAnEmptyBufferSwitchesAtOnce() async throws {
        let (session, _) = try await autoSession()
        let old = try player(session)
        try tick(session, times: 1, speed: 9, buffer: 2)
        await session.switcher.finishedSwitch()
        #expect(server.transcodes.count == 1)
        #expect(session.player !== old)
        #expect(session.standbyPlayer == nil)
    }

    @Test func seekingCancelsAPreparedSwitch() async throws {
        let (session, _) = try await autoSession()
        try tick(session, times: 5, speed: 6, buffer: 30)
        try await prepared(session)
        let standby = try #require(session.standbyPlayer as? FakePlayer)
        await session.seek(to: 600)
        #expect(session.standbyPlayer == nil)
        #expect(try player(session).readAheadHeld == false, "released on cancel")
        #expect(standby.calls.last == "stop")
        try await Task.sleep(for: .milliseconds(20))
        #expect(server.stoppedTranscodes == ["t1"])
        await session.handle(.time(316))
        #expect(session.quality == .original)
    }

    @Test func autoClimbsBackToTheOriginalAndStopsTheConversion() async throws {
        let (session, _) = try await autoSession()
        try tick(session, times: 1, speed: 3, buffer: 1)      // urgent: 2 Mbps now
        await session.switcher.finishedSwitch()
        #expect(session.quality == StreamQuality(maxBitrate: 2_000, maxHeight: 720))
        session.setAutoQuality(true)
        // Plenty of speed for a long while: straight back up.
        var rungs: [StreamQuality] = []
        for _ in 0..<12 {
            try tick(session, times: 21, speed: 40, buffer: 20)
            try await prepared(session)
            if let at = session.switcher.pendingSwitchPoint {
                try await reachSwitchPoint(session, at)
                rungs.append(session.quality)
            }
            if session.quality == .original { break }
        }
        #expect(rungs == [.original], "in one jump")
        #expect(session.plan != nil, "the original is planned again")
        try await waitUntil("every conversion stopped", timeout: 2) {
            server.stoppedTranscodes.count == server.transcodes.count
        }
    }

    @Test func aStreamAutoLoweredBuffersShortSoItCanClimbBackSoon() async throws {
        let (session, _) = try await autoSession()
        let original = try player(session)
        #expect(original.forwardBuffer == nil, "the original buffers deep")
        try tick(session, times: 1, speed: 3, buffer: 1)      // urgent: lowered
        await session.switcher.finishedSwitch()
        let lowered = try player(session)
        #expect(lowered !== original)
        #expect(lowered.forwardBuffer == QualitySwitcher.reactiveBuffer)
        session.setAutoQuality(false)
        #expect(lowered.forwardBuffer == nil, "a quality kept by hand buffers deep")
        session.setAutoQuality(true)
        #expect(lowered.forwardBuffer == QualitySwitcher.reactiveBuffer)
        try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        #expect(try player(session).forwardBuffer == nil, "chosen by hand: Auto is off")
    }

    @Test func aRefusedConversionLeavesTheOriginalPlaying() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), startAt: 300)
        let original = try player(session)
        server.refusesTranscode = true
        await #expect(throws: PlaybackSession.SessionError.server(.http(status: 400))) {
            try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        }
        #expect(session.player === original)
        #expect(!original.readAheadHeld)
        #expect(original.state == .playing)
        #expect(!original.calls.contains("stop"))
        #expect(session.quality == .original)
    }

    @Test func aConversionTheServerIsTooSlowToStartDoesntFallBackToMPV() async throws {
        // Seen on Apple TV at 20 Mbps: AVPlayer timed out waiting for Plex, MPV then waited on the
        // same server with a black screen. A slow server is no reason to try another engine.
        var timesOut = false
        let (session, players) = session { if timesOut { $0.loadError = .openTimedOut } }
        try await session.start(Episode.detail(), startAt: 300)
        let original = try player(session)
        let before = players().count
        timesOut = true
        await #expect(throws: (any Error).self) {
            try await session.selectQuality(StreamQuality(maxBitrate: 20_000, maxHeight: 1080))
        }
        #expect(players().dropFirst(before).map(\.engine) == [.avPlayer], "no MPV attempt")
        #expect(session.player === original, "the original carries on")
        #expect(session.quality == .original)
        try await waitUntil("the conversion is stopped on the server", timeout: 2) { server.stoppedTranscodes.count == 1 }
    }

    @Test func aConversionOpensWithALongerDeadlineThanTheOriginal() async throws {
        // The server can take its time starting a conversion, but not forever: a server that never
        // answered left the spinner up for good (a subtitle burned into a new conversion, 2026-12).
        let (session, players) = session()
        try await session.start(Episode.detail(), startAt: 300)
        let original = try player(session)
        #expect(original.loaded?.source.isServerConversion == false)
        #expect(Timeouts.load(for: try #require(original.loaded?.source)) == Timeouts.load)
        try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        let converted = try #require(players().last?.loaded?.source)
        #expect(converted.isServerConversion)
        #expect(Timeouts.load(for: converted) == Timeouts.conversionLoad)
        #expect(Timeouts.conversionLoad > Timeouts.load)
    }

    @Test func startsStraightOnTheChosenQuality() async throws {
        let (session, players) = session()
        let q4 = StreamQuality(maxBitrate: 4_000, maxHeight: 720)
        try await session.start(bitrateDetail(10_000), startAt: 300,
                                preferences: .init(subtitleLanguage: "en", autoQuality: true, startQuality: q4))
        #expect(players().count == 1, "the original is never opened")
        #expect(session.quality == q4)
        #expect(session.engine == .avPlayer)
        let request = try #require(server.transcodes.first)
        #expect(request.offset == 300)
        #expect(request.audioStreamID == "a-en", "the plan's audio")
        #expect(request.subtitleStreamID == "s-en", "the plan's subtitle, burned in")
        #expect(try player(session).calls.contains("play"))
    }

    @Test func aRefusedStartConversionPlaysTheOriginal() async throws {
        let (session, _) = session()
        server.refusesTranscode = true
        try await session.start(bitrateDetail(10_000), startAt: 300,
                                preferences: .init(autoQuality: true, startQuality: StreamQuality(maxBitrate: 4_000, maxHeight: 720)))
        #expect(session.quality == .original)
        #expect(try player(session).loaded?.source.source.url.absoluteString.contains("/library/parts/1") == true)
    }

    @Test func scrubbingKeepsTheQuality() async throws {
        let (session, _) = try await autoSession()
        await session.seek(to: 900)
        // The empty buffer right after the seek is expected: no switch for 10 s.
        try tick(session, times: 9, speed: 6, buffer: 1)
        try await Task.sleep(for: .milliseconds(30))
        #expect(server.transcodes.isEmpty)
        #expect(session.quality == .original)
    }

    @Test func choosingAQualityByHandTurnsAutoOff() async throws {
        let (session, _) = try await autoSession()
        try await session.selectQuality(StreamQuality(maxBitrate: 8_000, maxHeight: 1080))
        #expect(!session.isAutoQuality)
        try tick(session, times: 120, speed: 100, buffer: 60)
        try await prepared(session)
        #expect(session.standbyPlayer == nil)
    }

    @Test func autoOpensOneConversionAtATime() async throws {
        let (session, _) = try await autoSession()
        server.transcodeDelay = 0.2
        // The buffer nearly empty every second while the first conversion opens.
        try tick(session, times: 5, speed: 3, buffer: 2)
        await session.switcher.finishedSwitch()
        #expect(server.transcodes.count == 1)
        #expect(session.quality == StreamQuality(maxBitrate: 2_000, maxHeight: 720))
    }

    @Test func aFailedReturnToTheOriginalKeepsTheConversionPlaying() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), startAt: 300)
        let q4 = StreamQuality(maxBitrate: 4_000, maxHeight: 720)
        try await session.selectQuality(q4)
        let conversion = try player(session)
        server.playbackSourceError = .serverUnreachable
        await #expect(throws: PlaybackSession.SessionError.server(.serverUnreachable)) {
            try await session.selectQuality(.original)
        }
        #expect(session.player === conversion)
        #expect(!conversion.calls.contains("stop"))
        #expect(session.quality == q4)
        #expect(server.stoppedTranscodes.isEmpty, "the conversion is still in use")
    }

    @Test func aSwitchCarriesOnFromWherePlaybackIsNotWhereItBegan() async throws {
        let (session, players) = session()
        try await session.start(bitrateDetail(10_000), startAt: 300, preferences: .init(autoQuality: true))
        let original = try player(session)
        #expect(original.state == .playing)
        server.transcodeDelay = 0.1
        try tick(session, times: 1, speed: 3, buffer: 1)   // Auto, urgent: at once
        let switching = Task { await session.switcher.finishedSwitch() }
        try await waitUntil("the original holds its read-ahead", timeout: 1) { original.readAheadHeld }
        // The original plays on while the conversion opens.
        original.currentTime = 306
        try await waitUntil("the conversion is open", timeout: 2) { players().count == 2 }
        let converted = players()[1]
        try await waitUntil("the conversion meets the original ahead", timeout: 2) {
            converted.calls.contains("seek \(306 + QualitySwitcher.catchUpLead)")
        }
        #expect(session.player === original, "the swap waits for the original to get there")
        #expect(!original.calls.contains("stop"))
        original.currentTime = 306 + QualitySwitcher.catchUpLead
        await switching.value
        #expect(session.player === converted)
        #expect(converted.currentTime == 306 + QualitySwitcher.catchUpLead)
        try await waitUntil("the original stops", timeout: 2) { original.calls.last == "stop" }
    }

    @Test func aSlowSeekAimsFurtherAheadUntilTheNewStreamIsAhead() async throws {
        // The conversion's first seek takes long enough for the original to pass where it lands;
        // later ones don't. (The original's own seek on opening doesn't count.)
        var seeks = 0
        var original: FakePlayer?
        let (session, players) = session { player in
            guard let first = original else { original = player; return }
            player.whileSeeking = {
                seeks += 1
                if seeks == 1 { first.currentTime = 313 }
            }
        }
        try await session.start(bitrateDetail(10_000), startAt: 300, preferences: .init(autoQuality: true))
        let originalPlayer = try player(session)
        server.transcodeDelay = 0.1
        try tick(session, times: 1, speed: 3, buffer: 1)   // Auto, urgent: at once
        let switching = Task { await session.switcher.finishedSwitch() }
        try await waitUntil("the original holds its read-ahead", timeout: 1) { originalPlayer.readAheadHeld }
        originalPlayer.currentTime = 306
        try await waitUntil("the conversion is open", timeout: 2) { players().count == 2 }
        let converted = players()[1]
        try await waitUntil("a second, further seek", timeout: 2) { seeks == 2 }
        let landed = converted.currentTime
        #expect(landed > 313, "met the original ahead of where it is now")
        #expect(session.player === originalPlayer)
        originalPlayer.currentTime = landed
        await switching.value
        #expect(session.player === converted)
        #expect(converted.currentTime == landed)
    }

    @Test func aQualityChosenByHandRestartsRightHere() async throws {
        // Like a seek: playback stops, the spinner shows, the new stream plays once it is ready,
        // from where it stopped. Nothing of the old buffer is played out first.
        let (session, players) = session()
        try await session.start(Episode.detail(), startAt: 300)
        await session.handle(.state(.playing))
        let original = try player(session)
        original.bufferedAhead = 30
        server.transcodeDelay = 0.1
        let quality = StreamQuality(maxBitrate: 4_000, maxHeight: 720)
        let switching = Task { try await session.selectQuality(quality) }
        try await waitUntil("playback stops", timeout: 1) { original.calls.last == "pause" }
        #expect(session.state == .loading, "the spinner shows at once")
        #expect(original.readAheadHeld, "the old stream stops downloading")
        #expect(session.switchingToQuality == quality)
        #expect(!session.isAutoQuality)
        try await switching.value
        let converted = try player(session)
        #expect(converted === players().last)
        #expect(converted !== original)
        #expect(server.transcodes.last?.offset == 300, "from where it stopped")
        #expect(converted.loaded?.startAt == 300)
        #expect(!converted.calls.contains { $0.hasPrefix("seek") }, "no catching up")
        #expect(converted.calls.last == "play")
        #expect(session.standbyPlayer == nil)
        #expect(session.quality == quality)
        #expect(session.switchingToQuality == nil)
        try await waitUntil("the original stops", timeout: 2) { original.calls.last == "stop" }
    }

    @Test func aQualityChosenByHandThatCantOpenCarriesOnWhereItPaused() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), startAt: 300)
        await session.handle(.state(.playing))
        let original = try player(session)
        server.refusesTranscode = true
        await #expect(throws: PlaybackSession.SessionError.server(.http(status: 400))) {
            try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        }
        #expect(session.player === original)
        #expect(original.calls.suffix(2) == ["pause", "play"])
        #expect(!original.readAheadHeld)
        #expect(session.quality == .original)
        #expect(session.switchingToQuality == nil)
    }

    @Test func aSwitchAtOnceOpensNoFurtherAheadThanThePlayingStreamHasBuffered() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), startAt: 300)
        await session.handle(.state(.playing))
        let original = try player(session)
        let quality = StreamQuality(maxBitrate: 4_000, maxHeight: 720)
        original.bufferedAhead = 4
        #expect(session.switcher.openLead(for: quality, on: original) == 4 - QualitySwitcher.openBufferMargin)
        original.bufferedAhead = nil
        #expect(session.switcher.openLead(for: quality, on: original) == 0, "unknown buffer: where playback is")
        original.bufferedAhead = 30
        original.pause()
        #expect(session.switcher.openLead(for: quality, on: original) == 0, "paused: where it stopped")
    }

    @Test func autoLearnsHowLongOpeningTakes() async throws {
        let (session, _) = try await autoSession()
        let q2 = StreamQuality(maxBitrate: 2_000, maxHeight: 720)
        let before = session.switcher.openTimes.expected(for: q2)
        server.transcodeDelay = 0.1
        try tick(session, times: 1, speed: 3, buffer: 1)      // urgent: at once
        await session.switcher.finishedSwitch()
        #expect(session.quality == q2)
        let after = session.switcher.openTimes.expected(for: q2)
        #expect(after < before, "a quick server: the next switch opens less far ahead")
        #expect(after >= OpenTimes.range.lowerBound)
        #expect(session.switcher.openTimes.expected(for: .original) == OpenTimes().original, "the original's apart")
    }

    @Test func chasingThePlayingStreamStopsAfterItsBudget() async throws {
        // Each seek ahead takes long and the playing stream moves past where it lands: without a
        // budget every try aims further ahead (seen on Apple TV: the switch came 20-40 s late).
        let current = FakePlayer(engine: .avPlayer)
        current.state = .playing
        current.currentTime = 300
        let next = FakePlayer(engine: .avPlayer)
        next.seekDelay = .seconds(QualitySwitcher.catchUpBudget * 0.6)
        next.whileSeeking = { current.currentTime += 30 }
        let started = ContinuousClock.now
        _ = try await QualitySwitcher.meetAhead(next, of: current)
        #expect(next.calls.filter { $0.hasPrefix("seek") }.count == 2, "no try starts past the budget")
        #expect(ContinuousClock.now - started < .seconds(QualitySwitcher.catchUpBudget * 1.5))
    }

    @Test func aSeekWhileAChosenQualityOpensIsWhereItStarts() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), startAt: 300)
        await session.handle(.state(.playing))
        let original = try player(session)
        server.transcodeDelay = 0.1
        let quality = StreamQuality(maxBitrate: 4_000, maxHeight: 720)
        let switching = Task { try await session.selectQuality(quality) }
        try await waitUntil("playback stops", timeout: 1) { original.calls.last == "pause" }
        await session.seek(to: 500)
        try await switching.value
        let converted = try player(session)
        #expect(converted !== original)
        #expect(converted.calls.contains("seek 500.0"))
        #expect(converted.calls.last == "play")
        #expect(session.quality == quality)
        #expect(session.switchingToQuality == nil)
    }

    @Test func turningAutoOnDropsAQualityStillToCome() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), startAt: 300)
        await session.handle(.state(.playing))
        let original = try player(session)
        server.transcodeDelay = 0.1
        let switching = Task { try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720)) }
        try await waitUntil("the original holds its read-ahead", timeout: 1) { original.readAheadHeld }
        session.setAutoQuality(true)
        #expect(session.switchingToQuality == nil)
        await #expect(throws: CancellationError.self) { try await switching.value }
        #expect(session.player === original)
        #expect(session.quality == .original)
        #expect(session.isAutoQuality)
        #expect(!original.calls.contains("stop"))
    }

    @Test func aSwitchWhilePausedOpensWherePlaybackIs() async throws {
        let (session, players) = session()
        try await session.start(Episode.detail(), startAt: 300)
        let original = try player(session)
        server.transcodeDelay = 0.1
        let switching = Task { try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720)) }
        try await waitUntil("the original holds its read-ahead", timeout: 1) { original.readAheadHeld }
        original.pause()
        original.currentTime = 280   // sought back while it opened
        try await switching.value
        #expect(session.player === players()[1])
        #expect(players()[1].currentTime == 280)
    }

    @Test func aCancelledConversionLeavesTheOriginalReadingAhead() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), startAt: 300)
        let original = try player(session)
        server.transcodeDelay = 0.1
        let switching = Task { try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720)) }
        // Waits for the switch to start (a fixed sleep raced it on a busy machine).
        try await waitUntil("the original holds its read-ahead", timeout: 1) { original.readAheadHeld }
        // A subtitle change cancels the switch and waits for it to clean up.
        try await session.selectSubtitle(nil)
        await #expect(throws: CancellationError.self) { try await switching.value }
        #expect(session.player === original)
        #expect(!original.readAheadHeld)
        #expect(!original.calls.contains("stop"))
        #expect(session.quality == .original)
        #expect(server.stoppedTranscodes == ["t1"], "the conversion that arrived late is stopped")
    }

    @Test func aCancelledPreparationLeavesTheNextOneAlone() async throws {
        let (session, _) = try await autoSession()
        server.transcodeDelay = 0.1
        session.switcher.prepareSeamlessSwitch(to: StreamQuality(maxBitrate: 4_000, maxHeight: 720), lead: 20)
        session.setAutoQuality(false)   // cancels it
        session.switcher.prepareSeamlessSwitch(to: StreamQuality(maxBitrate: 2_000, maxHeight: 720), lead: 20)
        try await prepared(session)
        try await Task.sleep(for: .milliseconds(50))
        // The fake numbers conversions as they finish, which the two may do in either order.
        let number = { (kbps: Int) in (self.server.transcodes.firstIndex { $0.quality.maxBitrate == kbps } ?? -2) + 1 }
        let standby = try #require(session.standbyPlayer as? FakePlayer)
        #expect(standby.loaded?.source.source.url.absoluteString == "https://server.test/transcode/\(number(2_000)).m3u8",
                "the newer preparation's stream")
        #expect(session.switcher.pendingSwitchPoint != nil)
        #expect(server.stoppedTranscodes == ["t\(number(4_000))"], "the cancelled one is stopped")
    }

    @Test func pausingBeforeTheSwitchPointStaysPaused() async throws {
        let (session, _) = try await autoSession()
        try tick(session, times: 5, speed: 6, buffer: 30)
        try await prepared(session)
        let old = try player(session)
        let standby = try #require(session.standbyPlayer as? FakePlayer)
        session.pause()
        await session.handle(.time(320))
        #expect(session.player === old, "no handover while paused")
        session.switcher.completeSwitch()
        #expect(session.player === standby)
        #expect(!standby.calls.contains { $0.hasPrefix("play") })
    }

    @Test func backOnTheOriginalReportsItsOwnPlaybackSession() async throws {
        let (session, _) = try await autoSession()
        session.switcher.prepareSeamlessSwitch(to: StreamQuality(maxBitrate: 4_000, maxHeight: 720), lead: 20)
        try await prepared(session)
        try await reachSwitchPoint(session, try #require(session.switcher.pendingSwitchPoint))
        session.switcher.prepareSeamlessSwitch(to: .original, lead: 20)
        try await prepared(session)
        try await reachSwitchPoint(session, try #require(session.switcher.pendingSwitchPoint))
        #expect(session.quality == .original)
        await session.handle(.state(.paused))
        #expect(server.progress.last?.playSessionID == "session-1")
    }

    @Test func seekingIntoTheCreditsPastTheCountdownWaitsForTheEnd() async throws {
        let (session, _) = session()
        var autoplayed: [MediaItem] = []
        session.onAutoplayNext = { autoplayed.append($0) }
        try await session.start(Episode.detail(markers: [Episode.credits]), next: Episode.next, preferences: .init(autoplayNext: true))
        await session.handle(.seeked(980))
        await session.handle(.time(980.25))
        #expect(autoplayed.isEmpty, "the user chose to watch the credits")
        #expect(session.nextUpAutoplayAt == 1_000)
        await session.handle(.state(.ended))
        #expect(autoplayed == [Episode.next])
    }

    @Test func subtitlesOnAConversionComeOnRightHereLikeASeek() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), startAt: 300)
        try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        let conversion = try player(session)
        conversion.currentTime = 400
        server.transcodeDelay = 0.1
        let subtitle = try #require(session.subtitleStreams.first { $0.id == "s-en" })
        let selecting = Task { try await session.selectSubtitle(subtitle) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(conversion.calls.last == "pause", "held where it was turned on, not played on")
        #expect(session.state == .loading, "the spinner shows at once")
        try await selecting.value
        #expect(server.transcodes.last?.subtitleStreamID == "s-en", "burned in")
        #expect(server.transcodes.last?.offset == 400, "from right here")
        let burned = try player(session)
        #expect(burned !== conversion)
        #expect(burned.loaded?.startAt == 400)
        #expect(burned.calls.last == "play")
        #expect(session.selectedSubtitle == subtitle)
        try await waitUntil("the old conversion stops", timeout: 2) { conversion.calls.last == "stop" }
    }

    @Test func subtitlesOnAPausedConversionStayPaused() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), startAt: 300)
        try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        session.pause()
        try await session.selectSubtitle(try #require(session.subtitleStreams.first { $0.id == "s-en" }))
        #expect(server.transcodes.last?.offset == 300)
        #expect(!(try player(session)).calls.contains { $0.hasPrefix("play") }, "stays paused")
        #expect(session.selectedSubtitle?.id == "s-en")
    }

    @Test func aSeekWhileSubtitlesOpenIsWhereTheyStart() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), startAt: 300)
        try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        server.transcodeDelay = 0.1
        let selecting = Task { try await session.selectSubtitle(try #require(session.subtitleStreams.first { $0.id == "s-en" })) }
        try await Task.sleep(for: .milliseconds(20))
        await session.seek(to: 700)
        try await selecting.value
        let burned = try player(session)
        #expect(burned.calls.contains("seek 700.0"))
        #expect(burned.calls.last == "play")
    }

    @Test func subtitlesThatCantOpenLeaveTheConversionPlayingOn() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), startAt: 300)
        try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        let conversion = try player(session)
        server.refusesTranscode = true
        await #expect(throws: PlaybackSession.SessionError.server(.http(status: 400))) {
            try await session.selectSubtitle(try #require(session.subtitleStreams.first { $0.id == "s-en" }))
        }
        #expect(session.player === conversion)
        #expect(conversion.calls.last == "play", "resumed from where it paused")
        #expect(session.selectedSubtitle == nil)
    }

    @Test func whileOpeningTheTimelineShowsTheStartAndSeeksMoveIt() async throws {
        let (session, _) = session()
        server.transcodeDelay = 0.1
        let starting = Task {
            try await session.start(bitrateDetail(10_000), startAt: 300,
                                    preferences: .init(autoQuality: true, startQuality: StreamQuality(maxBitrate: 4_000, maxHeight: 720)))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(session.player == nil, "still opening")
        #expect(session.currentTime == 300, "where it will start, not 0")
        #expect(session.duration == 1_000)
        #expect(!session.hidesPicture, "no seek yet: the opening frame is the right one")
        await session.seek(to: 700)
        #expect(session.currentTime == 700)
        #expect(session.hidesPicture, "the frame it opens on isn't where it's going")
        try await starting.value
        #expect(session.currentTime == 700, "not back to where it opened")
        #expect(session.hidesPicture, "until it lands there")
        let player = try player(session)
        #expect(player.calls.contains("seek 700.0"), "goes there once open")
        #expect(player.calls.last == "play")
        // The opening's own reports, delivered late, don't pull the timeline back.
        await session.handle(.seeked(300))
        await session.handle(.time(300.1))
        #expect(session.currentTime == 700)
        #expect(session.hidesPicture)
        await session.handle(.seeked(700))
        #expect(!session.hidesPicture, "there: the picture shows")
        await session.handle(.time(700.25))
        #expect(session.currentTime == 700.25)
    }

    @Test func aSeekDuringOpeningBackToTheStartNeedsNoWait() async throws {
        let (session, _) = session()
        server.transcodeDelay = 0.1
        let starting = Task {
            try await session.start(bitrateDetail(10_000), startAt: 300,
                                    preferences: .init(autoQuality: true, startQuality: StreamQuality(maxBitrate: 4_000, maxHeight: 720)))
        }
        try await Task.sleep(for: .milliseconds(30))
        await session.seek(to: 700)
        await session.seek(to: 300)
        try await starting.value
        #expect(!session.hidesPicture, "it opened right there")
    }

    @Test func aSeekShowsItsTargetUntilTheEngineLands() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(), startAt: 300)
        await session.seek(to: 600)
        #expect(session.currentTime == 600, "not the old position while the engine seeks")
        await session.handle(.time(300.5))   // from before the seek
        #expect(session.currentTime == 600)
        await session.handle(.seeked(599.96))
        #expect(session.currentTime == 599.96, "where it actually landed")
        await session.handle(.time(300.75))   // the filter is done once landed: later times count
        #expect(session.currentTime == 300.75)
    }

    @Test func timeFromBeforeAnAutoSkipLandsIsIgnored() async throws {
        let (session, _) = session()
        try await session.start(Episode.detail(markers: [Episode.intro]), startAt: 0, preferences: .init(autoSkip: [.intro]))
        await session.handle(.time(31))
        await session.handle(.time(31.25))   // sent before the seek landed
        #expect(session.autoSkipped == Episode.intro)
        #expect(session.skipMarker == nil)
        #expect(try player(session).calls.filter { $0.hasPrefix("seek") } == ["seek 90.0"])
        await session.handle(.seeked(90))
        await session.handle(.time(90.5))
        #expect(session.autoSkipped == Episode.intro)
    }

    /// Real markers from the test server (canonical fixture).
    @Test func serverMarkers() async throws {
        let detail = try CanonicalFixtures.load(MediaItemDetail.self, "detail-episode-intro")
        let intro = try #require(detail.markers.first { $0.kind == .intro })
        let (session, _) = session()
        try await session.start(detail, startAt: 0)
        await session.handle(.time(intro.start + 1))
        #expect(session.skipMarker == intro)
    }

    @Test func noVersionIsAnError() async {
        let (session, _) = session()
        let empty = MediaItemDetail(item: MediaItem(id: ItemID(serverID: "s", key: "1"), type: .movie, title: "M"))
        await #expect(throws: PlaybackSession.SessionError.noPlayableVersion) { try await session.start(empty) }
    }
}
