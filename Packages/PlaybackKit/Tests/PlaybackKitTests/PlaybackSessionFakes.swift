import Observation
import Foundation
import MediaCore
import MediaCoreTestSupport
import Testing
@testable import PlaybackKit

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
