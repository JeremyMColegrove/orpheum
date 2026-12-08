import Foundation
import MediaCore
import PlaybackKit
import Synchronization
@testable import AppCore

/// A server with a fixed set of libraries and items. Counts its listings, can fail on demand,
/// and records watched changes.
final class FakeLibraryServer: MediaServerBackend, @unchecked Sendable {
    let serverID: String
    let state: Mutex<State>

    struct State {
        var libraries: [Library] = []
        var items: [String: [MediaItem]] = [:]   // by library ID
        var children: [ItemID: [MediaItem]] = [:]
        var details: [ItemID: MediaItemDetail] = [:]
        var fail: MediaError?
        var listings = 0
        var watched: [(ItemID, Bool)] = []
        var progress: [PlaybackProgress] = []
        var transcodes: [TranscodeRequest] = []
        /// Conversions asked for, and where each is (the test moves them on); a missing one is gone.
        var conversionRequests: [ConversionRequest] = []
        var conversions: [String: ConversionState] = [:]
        var removedConversions: [String] = []
        /// Thrown when the finished conversion's description is read.
        var convertedMediaError: MediaError?
        /// Listed in the finished conversion's description, after its video.
        var convertedStreams: [MediaStream] = []
        /// Listings wait for `release()` while set.
        var hold = false
    }

    private let gate = AsyncStream<Void>.makeStream()

    init(id: String = "s1", movies: [String] = []) {
        serverID = id
        let library = Library(id: "1", serverID: id, title: "Movies", type: .movie, updatedAt: nil)
        state = Mutex(State(libraries: [library], items: ["1": movies.enumerated().map { Self.movie($1, key: "\($0 + 1)", server: id) }]))
    }

    static func movie(_ title: String, key: String, server: String = "s1", imdb: String? = nil) -> MediaItem {
        var item = MediaItem(id: ItemID(serverID: server, key: key), type: .movie, title: title)
        item.duration = 6000
        item.updatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        if let imdb { item.externalIDs = [ExternalID(provider: .imdb, value: imdb)] }
        var version = MediaVersion(id: "m\(key)")
        var part = MediaPart(id: "p\(key)", key: "/parts/\(key)")
        part.container = "mp4"
        part.streams = [
            { var s = MediaStream(id: "v\(key)", kind: .video); s.codec = "h264"; return s }(),
            { var s = MediaStream(id: "a\(key)", kind: .audio); s.codec = "aac"; s.languageTag = "en"; return s }(),
            { var s = MediaStream(id: "s\(key)a", kind: .subtitle); s.codec = "mov_text"; s.languageTag = "en"; return s }(),
            { var s = MediaStream(id: "s\(key)b", kind: .subtitle); s.codec = "mov_text"; s.languageTag = "fr"; return s }(),
        ]
        version.container = "mp4"
        version.parts = [part]
        item.media = [version]
        return item
    }

    func release() { gate.continuation.yield() }

    func libraries() async throws -> [Library] {
        try state.withLock { state in
            if let fail = state.fail { throw fail }
            return state.libraries
        }
    }

    func items(in library: Library, type: ItemType?, updatedSince: Date?) -> AsyncThrowingStream<[MediaItem], Error> {
        let (items, hold, fail) = state.withLock { state in
            state.listings += 1
            return (state.items[library.id] ?? [], state.hold, state.fail)
        }
        let gate = gate.stream
        return AsyncThrowingStream { continuation in
            Task {
                if hold { for await _ in gate { break } }
                if let fail { continuation.finish(throwing: fail); return }
                let page = items.filter { item in
                    guard let since = updatedSince else { return true }
                    return (item.updatedAt ?? .distantPast) >= since
                }
                if !page.isEmpty { continuation.yield(page) }
                continuation.finish()
            }
        }
    }

    func itemCount(in library: Library, type: ItemType?) async throws -> Int {
        state.withLock { $0.items[library.id]?.count ?? 0 }
    }

    func item(_ id: ItemID) async throws -> MediaItemDetail {
        try state.withLock { state in
            if let fail = state.fail { throw fail }
            if let detail = state.details[id] { return detail }
            if let item = state.items.values.joined().first(where: { $0.id == id }) { return MediaItemDetail(item: item) }
            throw MediaError.notFound
        }
    }

    func children(of id: ItemID) async throws -> [MediaItem] { state.withLock { $0.children[id] ?? [] } }
    func imageURL(for image: ImageRef, width: Int, height: Int) -> URL? {
        URL(string: "https://\(serverID).test/image/\(image.rawValue)?w=\(width)")
    }
    func playbackSource(for part: MediaPart) async throws -> PlaybackSource {
        PlaybackSource(url: URL(string: "https://\(serverID).test\(part.key)")!)
    }
    func subtitleURL(for stream: MediaStream) -> URL? {
        stream.key.flatMap { URL(string: "https://\(serverID).test\($0)") }
    }
    func downloadSource(for part: MediaPart) async throws -> PlaybackSource {
        PlaybackSource(url: URL(string: "https://\(serverID).test/download\(part.key)")!, headers: ["X-Token": "t"])
    }
    func reportProgress(_ progress: PlaybackProgress) async throws { state.withLock { $0.progress.append(progress) } }
    func markWatched(_ id: ItemID, watched: Bool) async throws { state.withLock { $0.watched.append((id, watched)) } }
    func transcodedSource(_ request: TranscodeRequest) async throws -> PlaybackSource {
        let count = state.withLock { $0.transcodes.append(request); return $0.transcodes.count }
        return PlaybackSource(url: URL(string: "https://\(serverID).test/transcode/\(count).m3u8")!, playSessionID: "t\(count)")
    }
}

extension MediaServer {
    static func fake(_ id: String, name: String? = nil) -> MediaServer {
        MediaServer(id: id, backend: .fake, name: name ?? "Server \(id)", owned: true, accessToken: nil,
                    connections: [.init(uri: URL(string: "https://\(id).test")!, local: true, relay: false)])
    }
}

/// A player that "plays" by having its state set from the test.
@MainActor
final class FakePlayer: PlayerAdapter {
    let engine: EngineChoice
    let events: AsyncStream<PlayerEvent>
    let continuation: AsyncStream<PlayerEvent>.Continuation
    var state: PlayerState = .idle
    var currentTime: TimeInterval = 0
    var duration: TimeInterval? = 6000
    var availableAudioTracks: [Track] = [Track(id: TrackID(rawValue: "a1"), kind: .audio)]
    var availableSubtitleTracks: [Track] = [Track(id: TrackID(rawValue: "t1"), kind: .subtitle), Track(id: TrackID(rawValue: "t2"), kind: .subtitle)]
    var selectedAudioTrack: TrackID?
    var selectedSubtitleTrack: TrackID?
    var subtitleOffset: Double = 0
    var supportsAudioDelay = true
    var drawsSubtitles = false
    var currentSubtitle: SubtitleText?
    var stopped = false

    init(engine: EngineChoice) {
        self.engine = engine
        (events, continuation) = AsyncStream.makeStream()
    }

    /// Where `load` opened it.
    private(set) var openedAt: TimeInterval?
    /// What `load` opened.
    private(set) var source: PlayerSource?

    func load(_ source: PlayerSource, startAt: TimeInterval) async throws {
        openedAt = startAt
        self.source = source
        currentTime = startAt
        state = .paused
    }
    func play() { state = .playing; continuation.yield(.state(.playing)) }
    func pause() { state = .paused; continuation.yield(.state(.paused)) }
    func seek(to time: TimeInterval) async { currentTime = time; continuation.yield(.seeked(time)) }
    func stop() { stopped = true; state = .idle }
    func selectAudioTrack(_ id: TrackID?) { selectedAudioTrack = id }
    func selectSubtitleTrack(_ id: TrackID?) async throws { selectedSubtitleTrack = id }
    func setSubtitleOffset(_ seconds: Double) { subtitleOffset = seconds }
    func setAudioDelay(_ seconds: Double) {}

    /// Moves the clock and tells the session.
    func advance(to time: TimeInterval) {
        currentTime = time
        continuation.yield(.time(time))
    }
}

extension PlaybackFactory {
    /// Every engine is a `FakePlayer`; `players` collects them.
    @MainActor
    /// - Parameter speedDelay: how long the connection check takes.
    static func fake(_ players: PlayerBox, speed: Double? = nil, speedDelay: Duration = .zero,
                     music: MusicBox = MusicBox()) -> PlaybackFactory {
        PlaybackFactory(environment: { .conservative(platform: .macOS) }, makePlayer: { engine in
            let player = FakePlayer(engine: engine)
            players.all.append(player)
            return player
        }, measureSpeed: { _ in
            if speedDelay > .zero { try? await Task.sleep(for: speedDelay) }
            return speed
        }, probeSpeed: nil, watchesNetwork: false, makeMusicOutput: {
            let output = FakeMusicOutput()
            music.all.append(output)
            return output
        })
    }
}

@MainActor
final class MusicBox: @unchecked Sendable {
    var all: [FakeMusicOutput] = []
}

/// A music engine that plays nothing: records what it's told; tests move it on.
@MainActor
final class FakeMusicOutput: MusicOutput {
    let events: AsyncStream<MusicEvent>
    private let continuation: AsyncStream<MusicEvent>.Continuation
    private(set) var state: PlayerState = .idle
    private(set) var currentTrackID: String?
    var currentTime: TimeInterval = 0
    var duration: TimeInterval?
    var format: MusicFormat?
    var volume: Float = 1
    private(set) var loads: [(track: MusicTrack, startAt: TimeInterval, play: Bool)] = []
    private(set) var next: MusicTrack?
    private(set) var seeks: [TimeInterval] = []

    init() { (events, continuation) = AsyncStream.makeStream() }

    var current: MusicTrack? { loads.last?.track }

    func load(_ track: MusicTrack, startAt: TimeInterval, play: Bool) {
        loads.append((track, startAt, play))
        next = nil
        currentTrackID = track.id
        currentTime = startAt
        duration = track.duration
        set(play ? .playing : .paused)
    }
    func setNext(_ track: MusicTrack?) { next = track }
    func play() { set(.playing) }
    func pause() { set(.paused) }
    func seek(to time: TimeInterval) { seeks.append(time); currentTime = time }
    func stop() { set(.idle) }

    /// The current track ran out: the next one starts, gapless (or the queue ends).
    func finishTrack() {
        guard let next else { return set(.ended) }
        self.next = nil
        currentTrackID = next.id
        currentTime = 0
        duration = next.duration
        continuation.yield(.trackStarted(id: next.id))
    }

    func fail(_ id: String) { continuation.yield(.trackFailed(id: id, .cannotOpen("not found"))) }

    private func set(_ new: PlayerState) {
        guard new != state else { return }
        state = new
        continuation.yield(.state(new))
    }
}

@MainActor
final class PlayerBox: @unchecked Sendable {
    var all: [FakePlayer] = []
}

extension FakeLibraryServer {
    func startConversion(_ request: ConversionRequest) async throws -> String {
        state.withLock { state in
            state.conversionRequests.append(request)
            let id = "c\(state.conversionRequests.count)"
            state.conversions[id] = .converting(progress: 0)
            return id
        }
    }
    func conversionState(_ id: String) async throws -> ConversionState {
        guard let found = state.withLock({ $0.conversions[id] }) else { throw MediaError.notFound }
        return found
    }
    func convertedMedia(_ id: String) async throws -> MediaVersion {
        if let error = state.withLock({ $0.convertedMediaError }) { throw error }
        var version = MediaVersion(id: "converted-\(id)")
        version.container = "mp4"
        version.videoCodec = "h264"
        version.audioCodec = "aac"
        version.bitrate = 3500
        var part = MediaPart(id: "server-part", key: "/converted/\(id)")
        part.container = "mp4"
        part.streams = [{ var s = MediaStream(id: "cv", kind: .video); s.codec = "h264"; return s }()]
            + state.withLock { $0.convertedStreams }
        version.parts = [part]
        return version
    }
    func convertedSource(_ id: String) async throws -> PlaybackSource {
        PlaybackSource(url: URL(string: "https://\(serverID).test/converted/\(id)")!, headers: ["X-Token": "t"])
    }
    func removeConversion(_ id: String) async {
        state.withLock { state in
            state.removedConversions.append(id)
            state.conversions[id] = nil
        }
    }
    /// Moves a conversion on.
    func setConversion(_ id: String, _ state: ConversionState) {
        self.state.withLock { $0.conversions[id] = state }
    }
}
