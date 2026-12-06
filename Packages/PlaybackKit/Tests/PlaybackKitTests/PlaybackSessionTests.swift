import Observation
import Foundation
import MediaCore
import MediaCoreTestSupport
import Testing
@testable import PlaybackKit

// MARK: Fakes

@MainActor
final class FakePlayer: PlayerAdapter {
    let engine: EngineChoice
    let events: AsyncStream<PlayerEvent>
    var state: PlayerState = .idle
    var currentTime: TimeInterval = 0
    var duration: TimeInterval? = 1_000
    var availableAudioTracks: [Track]
    var availableSubtitleTracks: [Track] = []
    var selectedAudioTrack: TrackID?
    var selectedSubtitleTrack: TrackID?
    var subtitleOffset: Double = 0
    var supportsAudioDelay: Bool { engine == .mpv }
    var drawsSubtitles: Bool { engine == .mpv }
    var currentSubtitle: SubtitleText?
    var networkSpeed: Double?
    var bufferedAhead: TimeInterval?
    private(set) var loaded: (source: PlayerSource, startAt: TimeInterval)?
    /// Thrown by `load`, to test engine fallback.
    var loadError: PlaybackError?
    private(set) var calls: [String] = []
    private let embeddedSubtitles: Int
    private let continuation: AsyncStream<PlayerEvent>.Continuation
    /// Sends an event as the engine would.
    func emit(_ event: PlayerEvent) { continuation.yield(event) }
    /// Takes catch-up rates (`setCatchUpRate`); each one moves the clock as 100 ms at that rate
    /// would, relative to normal speed.
    var catchesUp = false
    private(set) var catchUpRates: [Double] = []
    func setCatchUpRate(_ rate: Double) -> Bool {
        guard catchesUp else { return false }
        catchUpRates.append(rate)
        currentTime += (rate - 1) * 0.1
        return true
    }
    private(set) var handoverMuted = false
    func setHandoverMuted(_ muted: Bool) { handoverMuted = muted }

    init(engine: EngineChoice, audioTracks: Int = 3, embeddedSubtitles: Int = 2) {
        self.engine = engine
        (events, continuation) = AsyncStream.makeStream()
        availableAudioTracks = (0..<audioTracks).map { Track(id: TrackID(rawValue: "a\($0)"), kind: .audio) }
        self.embeddedSubtitles = embeddedSubtitles
    }

    func load(_ source: PlayerSource, startAt: TimeInterval) async throws {
        if let loadError { throw loadError }
        loaded = (source, startAt)
        currentTime = startAt
        availableSubtitleTracks = (0..<embeddedSubtitles).map { Track(id: TrackID(rawValue: "s\($0)"), kind: .subtitle) }
            + source.sidecarSubtitles.filter { SubtitlePolicy.isOffered($0, on: engine) }
                .map { Track(id: $0.trackID, kind: .subtitle, isExternal: true) }
        state = .paused
    }
    func play() { calls.append("play"); state = .playing }
    /// False: told to play, it only ever buffers (a stream that never gets going).
    var startsPlaying = true
    func playImmediately() { calls.append("play immediately"); state = startsPlaying ? .playing : .buffering }
    func pause() { calls.append("pause"); state = .paused }
    /// Runs during each seek, before it lands (another player moving on meanwhile, say).
    var whileSeeking: (() -> Void)?
    /// How long each seek takes (a conversion's seek ahead waits for the server).
    var seekDelay: Duration = .zero
    func seek(to time: TimeInterval) async {
        calls.append("seek \(time)")
        if seekDelay > .zero { try? await Task.sleep(for: seekDelay) }
        whileSeeking?()
        currentTime = time
    }
    func stop() { calls.append("stop"); state = .idle }
    func selectAudioTrack(_ id: TrackID?) { selectedAudioTrack = id }
    func selectSubtitleTrack(_ id: TrackID?) async throws { selectedSubtitleTrack = id }
    func setSubtitleOffset(_ seconds: Double) { subtitleOffset = seconds }
    func setAudioDelay(_ seconds: Double) {}
    private(set) var readAheadHeld = false
    func holdReadAhead(_ held: Bool) { readAheadHeld = held }
    private(set) var forwardBuffer: TimeInterval?
    func setForwardBuffer(_ seconds: TimeInterval?) { forwardBuffer = seconds }
}

/// Waits for the switch being prepared, bounded: a stream that never finishes opening fails the
/// test instead of stalling the whole run (`preparedSwitch` itself waits as long as it takes).
/// Resumes as soon as it's prepared (no polling: several tests depend on what happens next).
@MainActor
func prepared(_ session: PlaybackSession, timeout: Duration = .seconds(5)) async throws {
    do {
        try await ResumeOnce<Void>.wait(timeout: timeout, timeoutError: .engine("prepare timed out")) { once in
            Task { @MainActor in
                await session.switcher.preparedSwitch()
                once.resume()
            }
        }
    } catch {
        Issue.record("Timed out waiting for the new stream to be prepared")
        throw error
    }
}

/// Plays to a prepared switch point and waits for the handover: the new stream starts underneath,
/// gets in step, then takes over.
@MainActor
func reachSwitchPoint(_ session: PlaybackSession, _ time: TimeInterval) async throws {
    let standby = session.standbyPlayer
    // The playing engine's clock is there too (a handover never jumps between streams far apart).
    if let old = session.player as? FakePlayer, old.state == .playing,
       time - old.currentTime > QualitySwitcher.maximumCatchUpDrift { old.currentTime = time }
    await session.handle(.time(time))
    try await waitUntil("the new stream takes over", timeout: 2) { standby == nil || session.player === standby }
}

final class FakeServer: MediaServerBackend, @unchecked Sendable {
    let serverID = "server-1"
    private let lock = NSLock()
    private var _progress: [PlaybackProgress] = []
    var failProgress = false
    var progress: [PlaybackProgress] { lock.withLock { _progress } }

    func libraries() async throws -> [Library] { [] }
    func items(in library: Library, type: ItemType?, updatedSince: Date?) -> AsyncThrowingStream<[MediaItem], Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func itemCount(in library: Library, type: ItemType?) async throws -> Int { 0 }
    func item(_ id: ItemID) async throws -> MediaItemDetail { throw MediaError.notFound }
    func children(of id: ItemID) async throws -> [MediaItem] { [] }
    func imageURL(for image: ImageRef, width: Int, height: Int) -> URL? { nil }
    /// Thrown by `playbackSource` (the server unreachable for the original).
    var playbackSourceError: MediaError?
    func playbackSource(for part: MediaPart) async throws -> PlaybackSource {
        if let playbackSourceError { throw playbackSourceError }
        return PlaybackSource(url: URL(string: "https://server.test\(part.key)?token=t")!, playSessionID: "session-1")
    }
    func subtitleURL(for stream: MediaStream) -> URL? {
        stream.key.map { URL(string: "https://server.test\($0)?token=t")! }
    }
    func reportProgress(_ progress: PlaybackProgress) async throws {
        if failProgress { throw MediaError.serverUnreachable }
        lock.withLock { _progress.append(progress) }
    }
    func markWatched(_ id: ItemID, watched: Bool) async throws {}

    private var _transcodes: [TranscodeRequest] = []
    private var _stopped: [String] = []
    var transcodes: [TranscodeRequest] { lock.withLock { _transcodes } }
    var stoppedTranscodes: [String] { lock.withLock { _stopped } }
    var refusesTranscode = false
    /// What a refused conversion throws.
    var transcodeRefusal = MediaError.http(status: 400)
    /// The answer to `convertsVideo()` (nil: can't tell).
    var hasTranscoder: Bool?
    func convertsVideo() async -> Bool? { hasTranscoder }
    /// How long the server takes to start a conversion. Not cut short by cancellation: like a
    /// request already sent, the answer still arrives.
    var transcodeDelay: TimeInterval = 0
    func transcodedSource(_ request: TranscodeRequest) async throws -> PlaybackSource {
        if refusesTranscode { throw transcodeRefusal }
        if transcodeDelay > 0 {
            let delay = transcodeDelay
            await withCheckedContinuation { done in
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) { done.resume() }
            }
        }
        let count = lock.withLock { _transcodes.append(request); return _transcodes.count }
        return PlaybackSource(url: URL(string: "https://server.test/transcode/\(count).m3u8")!, playSessionID: "t\(count)")
    }
    func stopTranscode(_ source: PlaybackSource) async {
        lock.withLock { _stopped.append(source.playSessionID ?? "") }
    }
}

// MARK: Test data

enum Episode {
    static func stream(_ id: String, _ kind: MediaStream.Kind, codec: String, language: String? = nil,
                       external: Bool = false, forced: Bool = false, configure: (inout MediaStream) -> Void = { _ in }) -> MediaStream {
        var stream = MediaStream(id: id, kind: kind)
        stream.codec = codec
        stream.languageTag = language
        stream.forced = forced
        if external { stream.key = "/library/streams/\(id)"; stream.format = codec }
        configure(&stream)
        return stream
    }

    /// An MP4 that AVPlayer plays: HEVC hvc1, English AAC + French EAC3 + DTS, two embedded mov_text,
    /// a sidecar SRT and a sidecar ASS (not offered on AVPlayer).
    static func detail(markers: [Marker] = [], resume: TimeInterval? = nil) -> MediaItemDetail {
        var part = MediaPart(id: "p1", key: "/library/parts/1/file.mp4")
        part.container = "mp4"
        part.streams = [
            stream("v", .video, codec: "hevc") { $0.codecTag = "hvc1"; $0.dynamicRange = .dolbyVision(profile: 8) },
            stream("a-en", .audio, codec: "aac", language: "en") { $0.selected = true },
            stream("a-fr", .audio, codec: "eac3", language: "fr"),
            stream("a-dts", .audio, codec: "dca", language: "en"),
            stream("s-en", .subtitle, codec: "mov_text", language: "en"),
            stream("s-fr", .subtitle, codec: "mov_text", language: "fr"),
            stream("pgs", .subtitle, codec: "pgs", language: "en"),
            stream("x-srt", .subtitle, codec: "srt", language: "de", external: true),
            stream("x-ass", .subtitle, codec: "ass", language: "ja", external: true),
        ]
        var version = MediaVersion(id: "m1")
        version.container = "mp4"
        version.parts = [part]
        var item = MediaItem(id: ItemID(serverID: "server-1", key: "100"), type: .episode, title: "Pilot")
        item.duration = 1_000
        item.resumePosition = resume
        item.media = [version]
        return MediaItemDetail(item: item, markers: markers)
    }

    static let next = MediaItem(id: ItemID(serverID: "server-1", key: "101"), type: .episode, title: "Episode 2")
    static let intro = Marker(kind: .intro, start: 30, end: 90, isFinal: false)
    static let credits = Marker(kind: .credits, start: 950, end: 1_000, isFinal: true)
}

// MARK: Tests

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
    /// Subtitles or Audio menu flickered, 2026-12-01).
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

    // MARK: Quality

    /// Plays, then runs dry for `seconds` at clock time `at`.
    func stall(_ session: PlaybackSession, at time: TimeInterval, for seconds: TimeInterval) async {
        clock.time = time
        await session.handle(.state(.playing))
        await session.handle(.state(.buffering))
        clock.time = time + seconds
        await session.handle(.state(.playing))
    }

    func bitrateDetail(_ kbps: Int) -> MediaItemDetail {
        var detail = Episode.detail()
        detail.item.media[0].bitrate = kbps
        return detail
    }

    @Test func twoLongStallsInAMinuteOfferALowerQuality() async throws {
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        await stall(session, at: 100, for: 2.5)
        #expect(session.suggestedQuality == nil, "one stall is not enough")
        await stall(session, at: 130, for: 3)
        #expect(session.suggestedQuality == StreamQuality(maxBitrate: 8_000, maxHeight: 1080))
    }

    @Test func aServerWithoutATranscoderIsNeverAskedToConvert() async throws {
        server.hasTranscoder = false
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        for _ in 0..<100 where session.serverConverts { await Task.yield() }
        #expect(!session.serverConverts)
        #expect(session.qualityChoices == [.original])
        await stall(session, at: 100, for: 2.5)
        await stall(session, at: 130, for: 3)
        #expect(session.suggestedQuality == nil, "nothing to offer")
        #expect(server.transcodes.isEmpty)
    }

    @Test func aServerThatCantConvertStopsOfferingAfterItsFirstRefusal() async throws {
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        await stall(session, at: 100, for: 2.5)
        await stall(session, at: 130, for: 3)
        let offered = try #require(session.suggestedQuality)
        server.refusesTranscode = true
        server.transcodeRefusal = .unsupported
        await #expect(throws: PlaybackSession.SessionError.server(.unsupported)) { try await session.selectQuality(offered) }
        #expect(!session.serverConverts)
        #expect(session.qualityChoices == [.original])
        #expect(session.suggestedQuality == nil)
        await stall(session, at: 200, for: 2.5)
        await stall(session, at: 230, for: 3)
        #expect(session.suggestedQuality == nil, "not offered again")
    }

    @Test func aOneOffConversionFailureKeepsConversionsOn() async throws {
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        server.refusesTranscode = true
        await #expect(throws: PlaybackSession.SessionError.server(.http(status: 400))) {
            try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        }
        #expect(session.serverConverts)
        #expect(session.qualityChoices.count > 1)
    }

    @Test func inAutoOneStallOnASlowConnectionStepsDown() async throws {
        let (session, _) = try await autoSession()
        let old = try player(session)
        old.networkSpeed = 6_000_000   // a 10 Mbps file
        clock.time = 400
        await session.handle(.state(.buffering))
        clock.time = 402.5
        session.switcher.checkStalls()
        await session.switcher.finishedSwitch()
        #expect(session.player !== old)
        #expect(session.quality == StreamQuality(maxBitrate: 4_000, maxHeight: 720), "the best within 70 % of 6 Mbps")
    }

    @Test func inAutoOneStallWithSpeedToSpareWaitsForAnother() async throws {
        let (session, _) = try await autoSession()
        try player(session).networkSpeed = 40_000_000   // a server hiccup, not the connection
        clock.time = 400
        await session.handle(.state(.buffering))
        clock.time = 402.5
        session.switcher.checkStalls()
        await session.switcher.finishedSwitch()
        #expect(server.transcodes.isEmpty)
        #expect(session.quality == .original)
    }

    @Test func turningAutoOnWhileStalledStepsDownAtOnce() async throws {
        // Auto's samples only judge a playing stream, and one stall isn't enough for the
        // detector: a stream already dry when Auto came on stayed stuck buffering.
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000), startAt: 300)
        await session.handle(.state(.playing))
        let old = try player(session)
        old.networkSpeed = 6_000_000
        clock.time = 400
        await session.handle(.state(.buffering))
        clock.time = 405
        session.switcher.checkStalls()
        #expect(server.transcodes.isEmpty, "Auto off: nothing yet")
        session.setAutoQuality(true)
        await session.switcher.finishedSwitch()
        #expect(session.player !== old)
        #expect(session.quality == StreamQuality(maxBitrate: 4_000, maxHeight: 720))
    }

    @Test func shortOrDistantStallsDontCount() async throws {
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        await stall(session, at: 100, for: 1.5)
        await stall(session, at: 110, for: 1.9)
        await stall(session, at: 200, for: 3)
        await stall(session, at: 300, for: 3)
        #expect(session.suggestedQuality == nil)
    }

    @Test func bufferingAfterASeekIsNotAStall() async throws {
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        for start in [100.0, 120] {
            clock.time = start
            await session.handle(.state(.playing))
            await session.seek(to: 500)
            await session.handle(.state(.buffering))
            clock.time = start + 5
            await session.handle(.state(.playing))
        }
        #expect(session.suggestedQuality == nil)
    }

    @Test func aStallStillGoingOnCounts() async throws {
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        await stall(session, at: 100, for: 3)
        clock.time = 120
        await session.handle(.state(.playing))
        await session.handle(.state(.buffering))
        clock.time = 122.5
        session.switcher.checkStalls()
        #expect(session.suggestedQuality != nil)
    }

    @Test func choosingAQualityPlaysTheConversionWithTheSameTracks() async throws {
        let (session, players) = session()
        try await session.start(Episode.detail(), startAt: 300)
        let subtitle = try #require(session.subtitleStreams.first { $0.id == "s-en" })
        try await session.selectSubtitle(subtitle)
        let quality = StreamQuality(maxBitrate: 4_000, maxHeight: 720)
        try await session.selectQuality(quality)
        let request = try #require(server.transcodes.last)
        #expect(request.quality == quality)
        #expect(request.audioStreamID == "a-en")
        #expect(request.subtitleStreamID == "s-en", "burned in")
        #expect(request.offset == 300, "converted from where playback is")
        #expect(session.quality == quality)
        #expect(session.engine == .avPlayer)
        let player = try player(session)
        #expect(player.loaded?.startAt == 300)
        #expect(player.loaded?.source.source.url.absoluteString == "https://server.test/transcode/1.m3u8")
        try await waitUntil("the original stops once the conversion has taken over", timeout: 2) {
            players().first?.calls.last == "stop"
        }
        // Changing audio while converted asks the server again; back to Original stops the conversion.
        try await session.selectAudio(try #require(session.audioStreams.first { $0.id == "a-fr" }))
        #expect(server.transcodes.last?.audioStreamID == "a-fr")
        #expect(session.selectedAudio?.id == "a-fr")
        #expect(server.stoppedTranscodes == ["t1"])
        try await session.selectQuality(.original)
        #expect(session.quality == .original)
        #expect(server.stoppedTranscodes == ["t1", "t2"])
        #expect(try self.player(session).loaded?.source.source.url.absoluteString.contains("/library/parts/1") == true)
    }

    // MARK: Auto quality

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

    /// Real markers from the owner's server (canonical fixture).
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
