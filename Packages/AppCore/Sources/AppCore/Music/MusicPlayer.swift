import DesignSystem
import Foundation
import MediaCore
import Observation
import os
import PlaybackKit

/// Music: the queue, one music engine playing it gapless (`MusicOutput`), the server told
/// where playback is, and the system's Now Playing. Lives as long as the library, independent of
/// the video player: music keeps playing while you browse, and pauses when a video starts.
///
/// The queue is the truth for what plays; the engine is told the current song and what follows it
/// (`setNext`) whenever that changes, and reports back when it reaches the next one.
@MainActor
@Observable
public final class MusicPlayer {
    public private(set) var queue = MusicQueue()
    public private(set) var state: PlayerState = .idle
    /// Seconds into the current song, refreshed a few times a second.
    public private(set) var currentTime: TimeInterval = 0
    /// The current file's format ("FLAC · 24/96"), once open.
    public private(set) var format: MusicFormat?
    /// The Now Playing screen is showing.
    public var showsNowPlaying = false

    public var current: MediaItem? { queue.current?.item }
    /// There's a song loaded (playing, paused or finished): the mini player shows.
    public var isActive: Bool { queue.current != nil }
    public var isPlaying: Bool { state == .playing || state == .buffering || (isStarting && wantsToPlay) }
    public var isBuffering: Bool { state == .buffering || state == .loading || isStarting }
    /// A song is being opened and hasn't started yet (its stream resolving, the engine loading, or
    /// a slow connection's wait up front): the play button shows a spinner rather than play or
    /// pause. A stall partway through a song isn't this; pause stays available then.
    public var isLoading: Bool { isStarting || state == .loading || (state == .buffering && awaitingStart) }
    public var duration: TimeInterval { output?.duration ?? current?.duration ?? 0 }
    public var canSkipForward: Bool {
        var probe = queue
        return probe.skipForward(excluding: failed) != nil
    }

    @ObservationIgnored private var output: (any MusicOutput)?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var nextTask: Task<Void, Never>?
    @ObservationIgnored private var failed: Set<MusicQueue.Entry.ID> = []
    /// Resolved stream URLs by queue entry.
    @ObservationIgnored private var sources: [MusicQueue.Entry.ID: PlaybackSource] = [:]
    /// The engine's ID for the play of a song now going (a new one each time, so a repeat counts).
    @ObservationIgnored private var playingTrackID: String?
    @ObservationIgnored private var trackSerial = 0
    @ObservationIgnored private var loadToken = 0
    private var isStarting = false
    /// Set when a song is opened, cleared once it plays, pauses or stops (`isLoading`).
    private var awaitingStart = false
    @ObservationIgnored private var wantsToPlay = false
    @ObservationIgnored private let system = MusicSystem()
    /// A video is playing: music handed it the system's Now Playing.
    @ObservationIgnored private var yieldedToVideo = false
    @ObservationIgnored private var pausedByInterruption = false
    @ObservationIgnored private var lastReport = Date.distantPast
    /// Weak: the library owns this player.
    private weak var library: LibraryModel?
    private let makeOutput: @MainActor () -> any MusicOutput
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Music")

    /// Seconds between timeline reports while playing (as for video).
    static let reportInterval: TimeInterval = 10
    /// Previous restarts the song after this many seconds of it, else goes to the one before.
    static let restartThreshold: TimeInterval = 3

    init(library: LibraryModel, makeOutput: @escaping @MainActor () -> any MusicOutput) {
        self.library = library
        self.makeOutput = makeOutput
    }

    /// Now Playing is on screen with music playing: the screen stays on (no screen saver, no
    /// display sleep), since it's the TV everyone watches at a party. Music in the background never
    /// holds the screen. The Now Playing screen calls this as it appears, plays, pauses and closes.
    public func keepScreenOn(_ on: Bool) {
        ScreenAwake.hold(on, for: .nowPlaying)
    }

    // MARK: Starting

    /// Plays `items` (songs) from the one at `index`; shuffled, from a random one when `index` is nil.
    public func play(_ items: [MediaItem], startingAt index: Int? = 0, shuffled: Bool = false) {
        let all = items.filter { $0.type == .track }
        let chosen: ItemID? = all.isEmpty ? nil : index.map { all[min(max(0, $0), all.count - 1)].id }
        // Without their server only downloaded songs play: the rest stay out of the queue.
        let tracks = all.filter { library?.canPlay($0) ?? true }
        guard !tracks.isEmpty else { return }
        reportStopped()
        let repeatMode = queue.repeatMode
        let startIndex: Int? = index == nil ? nil : (chosen.flatMap { id in tracks.firstIndex(where: { $0.id == id }) } ?? 0)
        queue = MusicQueue(tracks, startAt: startIndex, shuffled: shuffled)
        queue.repeatMode = repeatMode
        failed = []
        sources = [:]
        if let entry = queue.current { start(entry) }
        // Starting music opens Now Playing, on every device: it's the screen
        // for music, made to be seen.
        showsNowPlaying = true
    }

    /// An album, an artist (all their albums, oldest first) or a song.
    public func play(_ item: MediaItem, shuffled: Bool = false) async {
        guard let songs = await songsOrAlert(of: item, retry: { [weak self] in await self?.play(item, shuffled: shuffled) }) else { return }
        play(songs, startingAt: shuffled ? nil : 0, shuffled: shuffled)
    }

    /// Right after the current song (or now, when nothing is playing).
    public func playNext(_ item: MediaItem) async {
        guard let songs = await songsOrAlert(of: item, retry: { [weak self] in await self?.playNext(item) }) else { return }
        guard isActive else { return play(songs) }
        queue.playNext(songs)
        prepareNext()
    }

    /// At the end of the queue (or now, when nothing is playing).
    public func addToQueue(_ item: MediaItem) async {
        guard let songs = await songsOrAlert(of: item, retry: { [weak self] in await self?.addToQueue(item) }) else { return }
        guard isActive else { return play(songs) }
        queue.append(songs)
        prepareNext()
    }

    /// `item`'s songs, or nil after telling the user why there are none: the server couldn't be
    /// asked (with Try Again), or the album or artist really has no songs. Every Play, Shuffle,
    /// Play Next and Add to Queue button comes through here, so none of them can silently do nothing.
    private func songsOrAlert(of item: MediaItem, retry: @escaping @MainActor () async -> Void) async -> [MediaItem]? {
        do {
            let songs = try await tracks(of: item)
            if !songs.isEmpty { return songs }
            library?.showAlert(AlertContent(title: "Nothing to Play", message: "“\(item.title)” has no songs on the server.", code: "MU-EMPTY"))
        } catch is CancellationError {
        } catch {
            ErrorReporter.shared.record(error, context: "Music.songs", shown: true)
            library?.showAlert(.forError(error, serverName: library?.serverName(item.id.serverID))) { Task { await retry() } }
        }
        return nil
    }

    /// The songs of an album (disc by disc), of an artist (album by album, oldest first), or the
    /// song. Throws when the server had to be asked and couldn't answer.
    func tracks(of item: MediaItem) async throws -> [MediaItem] {
        switch item.type {
        case .track:
            return [item]
        case .album:
            return Self.inAlbumOrder(try await children(of: item.id))
        case .artist:
            let albums = try await children(of: item.id).filter { $0.type == .album }
                .sorted { ($0.year ?? .max, $0.title) < ($1.year ?? .max, $1.title) }
            var songs: [MediaItem] = []
            for album in albums { songs += Self.inAlbumOrder(try await children(of: album.id)) }
            return songs
        default:
            return []
        }
    }

    /// Cached children, else the server's.
    private func children(of id: ItemID) async throws -> [MediaItem] {
        guard let library else { throw CancellationError() }   // the library closed (signed out)
        do {
            let cached = try await library.store.children(of: id)
            if !cached.isEmpty { return cached }
        } catch {
            // The server is asked next; only worth noting.
            ErrorReporter.shared.record(error, context: "Music.children.cache")
        }
        return try await library.backend(for: id.serverID).children(of: id)
    }

    public static func inAlbumOrder(_ items: [MediaItem]) -> [MediaItem] {
        items.filter { $0.type == .track }.enumerated().sorted {
            ($0.element.parentIndex ?? 1, $0.element.index ?? .max, $0.offset) < ($1.element.parentIndex ?? 1, $1.element.index ?? .max, $1.offset)
        }.map(\.element)
    }

    // MARK: Transport

    public func togglePlayPause() {
        isPlaying ? pause() : resume()
    }

    public func resume() {
        guard let entry = queue.current else { return }
        wantsToPlay = true
        pausedByInterruption = false
        reclaimSystem()
        switch state {
        case .ended, .idle, .failed:
            // The queue had finished (or never started): this song again.
            start(entry)
        default:
            output?.play()
            state = output?.state ?? state
        }
        publish()
    }

    public func pause() {
        wantsToPlay = false
        output?.pause()
        // At once, not when the engine's event arrives: the buttons follow the press.
        state = output?.state ?? state
        publish()
    }

    public func next() {
        reportStopped()
        guard let entry = queue.skipForward(excluding: failed) else { return }
        start(entry)
    }

    public func previous() {
        if currentTime > Self.restartThreshold || queue.history.isEmpty && queue.repeatMode != .all {
            return seek(to: 0)
        }
        reportStopped()
        guard let entry = queue.skipBack() else { return seek(to: 0) }
        start(entry)
    }

    public func seek(to time: TimeInterval) {
        guard isActive else { return }
        if state == .ended, let entry = queue.current { return start(entry, at: time, play: false) }
        output?.seek(to: time)
        currentTime = time
        report(output?.state == .playing ? .playing : .paused)
    }

    /// Plays this entry of the queue now.
    public func jump(to id: MusicQueue.Entry.ID) {
        guard id != queue.current?.id, let entry = queue.entry(id) else { return }
        reportStopped()
        failed.remove(id)
        queue.jump(to: id)
        start(entry)
    }

    /// A song chosen in Up Next plays now; the rest of Up Next stays as it was.
    public func playNow(_ id: MusicQueue.Entry.ID) {
        guard id != queue.current?.id, let entry = queue.entry(id) else { return }
        reportStopped()
        failed.remove(id)
        queue.playNow(id)
        start(entry)
    }

    public func remove(_ id: MusicQueue.Entry.ID) {
        queue.remove(id)
        prepareNext()
    }

    public func moveUpNext(fromOffsets source: IndexSet, toOffset destination: Int) {
        queue.moveUpNext(fromOffsets: source, toOffset: destination)
        prepareNext()
    }

    public func clearUpNext() {
        queue.clearUpNext()
        prepareNext()
    }

    public func setShuffled(_ on: Bool) {
        queue.setShuffled(on)
        prepareNext()
    }

    public func setRepeat(_ mode: MusicQueue.RepeatMode) {
        queue.repeatMode = mode
        prepareNext()
    }

    public func cycleRepeat() { setRepeat(queue.repeatMode.cycled) }

    /// Stops and empties the queue (sign-out, or the user closing music).
    public func stop() {
        reportStopped()
        loadToken += 1
        nextTask?.cancel()
        tickTask?.cancel()
        tickTask = nil
        output?.stop()
        queue = MusicQueue()
        state = .idle
        currentTime = 0
        format = nil
        isStarting = false
        awaitingStart = false
        wantsToPlay = false
        showsNowPlaying = false
        playingTrackID = nil
        system.deactivate()
    }

    /// Fades the music out, then stops (switching to Watch). A song started meanwhile (media
    /// keys, a remote command, Listen) cancels it: full volume back, nothing stopped.
    public func fadeOutAndStop(over duration: Duration = .milliseconds(700)) async {
        guard isActive else { return }
        let token = loadToken
        if isPlaying, let output {
            let steps = 14
            for step in 1...steps {
                output.volume = Float(steps - step) / Float(steps)
                try? await Task.sleep(for: duration / steps)
                guard token == loadToken else {
                    output.volume = 1
                    return
                }
            }
        }
        let output = output
        stop()
        output?.volume = 1
    }

    // MARK: Video

    /// A video is starting: music pauses and lets it have Now Playing.
    func yieldToVideo() {
        guard isActive else { return }
        pause()
        showsNowPlaying = false
        system.deactivate()
        yieldedToVideo = true
    }

    /// The video closed: music's Now Playing comes back (paused).
    func videoDidClose() {
        guard yieldedToVideo else { return }
        yieldedToVideo = false
        reclaimSystem()
    }

    private func reclaimSystem() {
        guard isActive, !system.isActive else { return }
        yieldedToVideo = false
        activateSystem()
        publish()
    }

    // MARK: Playing a song

    private func ensureOutput() -> any MusicOutput {
        if let output { return output }
        let made = makeOutput()
        output = made
        eventsTask = Task { [weak self] in
            for await event in made.events { self?.handle(event) }
        }
        return made
    }

    /// Opens `entry` and plays it from `time`, then lines up what follows.
    private func start(_ entry: MusicQueue.Entry, at time: TimeInterval = 0, play: Bool = true) {
        loadToken += 1
        let token = loadToken
        wantsToPlay = play
        isStarting = true
        awaitingStart = true
        currentTime = time
        format = nil
        nextTask?.cancel()
        activateSystem()
        system.setArtwork(artworkURL(for: entry.item))
        publish()
        Task {
            let track = await self.track(for: entry)
            guard token == loadToken else { return }
            isStarting = false
            guard let track else { return songFailed(entry.id) }
            playingTrackID = track.id
            ensureOutput().load(track, startAt: time, play: wantsToPlay)
            startTicking()
            report(.playing)
            prepareNext()
        }
    }

    /// Tells the engine what follows the current song (resolving its URL first).
    private func prepareNext() {
        nextTask?.cancel()
        guard let output else { return }
        guard let following = queue.following(excluding: failed) else { return output.setNext(nil) }
        nextTask = Task {
            let track = await track(for: following)
            guard !Task.isCancelled, queue.following(excluding: failed)?.id == following.id else { return }
            guard let track else {
                failed.insert(following.id)
                return prepareNext()
            }
            output.setNext(track)
        }
    }

    /// The engine's track for a queue entry: its stream URL from the server (checked there first,
    /// so a refusal is an error here rather than a silent player failure).
    private func track(for entry: MusicQueue.Entry) async -> MusicTrack? {
        trackSerial += 1
        let id = "\(entry.id).\(trackSerial)"
        if let source = sources[entry.id] {
            return MusicTrack(id: id, url: source.url, headers: source.headers, duration: entry.item.duration)
        }
        do {
            guard let library else { return nil }
            let backend = try await library.playbackBackend(for: entry.item.id.serverID)
            var item = entry.item
            if item.media.first?.parts.first == nil { item = try await backend.item(item.id).item }
            guard let part = item.media.first?.parts.first else { throw MediaError.notFound }
            let source = try await backend.playbackSource(for: part)
            sources[entry.id] = source
            return MusicTrack(id: id, url: source.url, headers: source.headers, duration: item.duration)
        } catch {
            Self.logger.error("Couldn't get a song's stream: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    static func entryID(of trackID: String) -> MusicQueue.Entry.ID? {
        trackID.split(separator: ".").first.flatMap { Int($0) }
    }

    // MARK: Engine events

    private func handle(_ event: MusicEvent) {
        switch event {
        case let .state(new):
            state = new
            currentTime = output?.currentTime ?? currentTime
            if new != .loading, new != .buffering { awaitingStart = false }
            switch new {
            case .playing: report(.playing)
            case .paused: report(.paused)
            case .buffering: report(.buffering)
            case .ended:
                // The queue is over: the last song counts as played.
                reportStopped(atEnd: true)
            default: break
            }
            publish()
        case let .trackStarted(id):
            guard id != playingTrackID, let entryID = Self.entryID(of: id) else { return }
            // The previous song ran to its end.
            reportStopped(atEnd: true)
            playingTrackID = id
            queue.moveOn(to: entryID, excluding: failed)
            currentTime = output?.currentTime ?? 0
            format = output?.format
            if let item = current { system.setArtwork(artworkURL(for: item)) }
            report(.playing)
            publish()
            prepareNext()
        case let .trackFailed(id, error):
            guard let entryID = Self.entryID(of: id) else { return }
            Self.logger.error("A song failed: \(String(describing: error), privacy: .public)")
            if id == playingTrackID, output?.state == .loading || output?.state == .ended {
                songFailed(entryID)
            } else {
                failed.insert(entryID)
                prepareNext()
            }
        }
    }

    /// The current song can't play: on to the next playable one, or stop with a message.
    private func songFailed(_ entryID: MusicQueue.Entry.ID) {
        failed.insert(entryID)
        if let next = queue.skipForward(excluding: failed) {
            start(next, play: wantsToPlay)
        } else {
            output?.stop()
            state = .failed(.cannotOpen("no playable songs"))
            library?.alert = AlertContent(title: "Couldn't Play",
                                          message: "These songs couldn't be played from \(library?.serverName(current?.id.serverID ?? "") ?? "the server").",
                                          code: "MU-NOPLAY")
            publish()
        }
    }

    private func startTicking() {
        guard tickTask == nil else { return }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func tick() {
        guard let output, isActive else { return }
        if !isStarting {
            currentTime = output.currentTime
            if format == nil { format = output.format }
        }
        if output.state == .playing, Date().timeIntervalSince(lastReport) >= Self.reportInterval { report(.playing) }
        publish()
    }

    // MARK: The server

    private func report(_ state: PlaybackProgress.State) {
        guard let item = current else { return }
        send(PlaybackProgress(item: item.id, state: state, position: currentTime, duration: duration))
    }

    /// The current song stopped (a skip, a new queue) or ended (`atEnd`: reported at its full length,
    /// which is what makes the server count it as played).
    private func reportStopped(atEnd: Bool = false) {
        guard let item = current, playingTrackID != nil else { return }
        let length = duration
        send(PlaybackProgress(item: item.id, state: .stopped, position: atEnd ? length : currentTime, duration: length))
        if atEnd { countPlayed(item) }
    }

    /// A song played to its end counts in the cache now (the server counts it from the report;
    /// the next sync agrees), so the Music home's Recently Played and top songs follow along.
    private func countPlayed(_ item: MediaItem) {
        guard let library else { return }
        Task {
            let cached = try? await library.store.item(item.id)
            do {
                try await library.store.updateWatchState(item.id, playCount: ((cached ?? item).playCount ?? 0) + 1,
                                                         resumePosition: nil, lastPlayedAt: Date())
            } catch {
                Self.logger.info("Couldn't count a song as played: \(String(describing: error), privacy: .public)")
                return
            }
            await library.musicHome.reloadListening()
        }
    }

    private func send(_ progress: PlaybackProgress) {
        lastReport = Date()
        guard let library else { return }
        Task {
            do {
                try await library.backend(for: progress.item.serverID).reportProgress(progress)
            } catch {
                Self.logger.info("Music progress report failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    // MARK: Now Playing

    private func activateSystem() {
        guard !yieldedToVideo else { return }
        system.activate(.init(
            play: { [weak self] in self?.resume() },
            pause: { [weak self] in self?.pause() },
            toggle: { [weak self] in self?.togglePlayPause() },
            seek: { [weak self] in self?.seek(to: $0) },
            nextTrack: { [weak self] in self?.next() },
            previousTrack: { [weak self] in self?.previous() },
            setShuffle: { [weak self] in self?.setShuffled($0) },
            setRepeat: { [weak self] in self?.setRepeat($0) }
        ), interruptions: .init(
            pause: { [weak self] in
                guard let self, isPlaying else { return }
                pausedByInterruption = true
                pause()
            },
            resume: { [weak self] in
                guard let self, pausedByInterruption else { return }
                resume()
            }
        ))
    }

    private func publish() {
        guard let item = current, let index = queue.currentIndex else { return }
        system.update(.init(title: item.title, subtitle: Self.artist(of: item), duration: duration, position: currentTime,
                            playing: isPlaying && state != .buffering, album: item.parentTitle, isMusic: true,
                            queueIndex: index, queueCount: queue.entries.count, shuffled: queue.isShuffled,
                            repeatMode: queue.repeatMode))
    }

    /// The song's own artist where it has one (a compilation), else the album's.
    public static func artist(of item: MediaItem) -> String? {
        let own = item.originalTitle?.trimmingCharacters(in: .whitespaces)
        return own?.isEmpty == false ? own : item.grandparentTitle
    }

    /// The album cover (a song's own picture is its album's on Plex), else the artist's picture.
    public func artworkURL(for item: MediaItem, size: Int = 600) -> URL? {
        library?.imageURL(item.primaryImage ?? item.grandparentImage, serverID: item.id.serverID, width: size, height: size)
    }
}
