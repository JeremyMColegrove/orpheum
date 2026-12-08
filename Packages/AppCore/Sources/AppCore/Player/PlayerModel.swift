#if os(iOS) || os(tvOS)
import AVFoundation
#endif
import DesignSystem
import Foundation
import MediaCore
import Observation
import os
import PlaybackKit
import QuartzCore

/// The player screen's state: one `PlaybackSession` plus what the controls show (time, tracks,
/// skip and next-up prompts, the stats overlay). The app's view hosts `videoLayer` and draws
/// `subtitleText` over it.
@MainActor
@Observable
public final class PlayerModel: Identifiable {
    public enum Phase: Equatable {
        case loading
        case ready
        case failed(AlertContent)
    }

    /// An audio or subtitle choice in a picker.
    public struct TrackOption: Identifiable, Equatable, Sendable {
        public let id: String
        public let title: String
        public let isSelected: Bool
    }

    public struct StatsLine: Identifiable, Equatable, Sendable {
        public var id: String { label }
        public let label: String
        public let value: String
    }

    public let id = UUID()
    public private(set) var request: PlayRequest
    public private(set) var phase: Phase = .loading
    public private(set) var item: MediaItem?
    /// The server's chapters for the item (times and pictures; Plex leaves the names out).
    private var serverChapters: [Chapter] = []
    @ObservationIgnored private var mergedChapters: (server: [Chapter], file: [Chapter], merged: [Chapter])?
    /// Chapters for the timeline: the server's, named from the file once it's open (`ChapterNames`).
    public var chapters: [Chapter] {
        let file = session?.fileChapters ?? []
        if let cached = mergedChapters, cached.server == serverChapters, cached.file == file { return cached.merged }
        let merged = ChapterNames.merged(server: serverChapters, file: file)
        mergedChapters = (serverChapters, file, merged)
        return merged
    }
    /// The TV's mode change for the video; the first play waits for it (`DisplaySwitchGate`).
    public let displaySwitch = DisplaySwitchGate()
    /// Shown while the player controls are visible: the stats overlay.
    public var showsStats = false

    private(set) var session: PlaybackSession?
    /// The server's scrubber pictures for the current file, once downloaded.
    private let thumbnails = ScrubThumbnails()
    @ObservationIgnored private var speedTask: Task<Void, Never>?
    /// While the downloaded copy plays: the connection kept measured, the server tried again.
    @ObservationIgnored private var connectionWatch: ConnectionWatch?
    /// Control Center's Now Playing and its commands; the screen kept awake while playing.
    @ObservationIgnored private let system = SystemPlayback()
    private let sleep = SleepTimerClock()
    private unowned let library: LibraryModel
    private var backend: (any MediaServerBackend)?
    private var closed = false
    /// The title loading now (`runLoad`): cancelled when the player closes or another load starts,
    /// so Back never waits for a server that has stopped answering.
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Player")

    init(request: PlayRequest, library: LibraryModel) {
        self.request = request
        self.library = library
    }

    // MARK: What the controls show

    /// "Movie title", or the show's name for an episode.
    public var title: String {
        guard let item else { return "" }
        return item.type == .episode ? (item.grandparentTitle ?? item.title) : item.title
    }

    /// "S1 · E3 · Episode title" for episodes; the year for movies.
    public var subtitle: String? {
        guard let item else { return nil }
        if item.type == .episode { return ItemText.episodeLabel(item, includeTitle: true) }
        return item.year.map(String.init)
    }

    public var isPlaying: Bool { session?.state == .playing }
    public var isBuffering: Bool { session?.state == .buffering || session?.state == .loading || phase == .loading }
    public var currentTime: TimeInterval { pendingStart ?? session?.currentTime ?? 0 }
    /// Where playing will start, from when the item is known until the session takes over (the
    /// connection check runs first): shown on the timeline, and moved by a seek meanwhile.
    private var pendingStart: TimeInterval?

    /// Cover the video with black: during the first load, after a seek, until it gets there (the
    /// frame it opened on would flash by first).
    public var hidesPicture: Bool { session?.hidesPicture ?? false }
    public var duration: TimeInterval { session?.duration ?? item?.duration ?? 0 }

    /// The file is opening (not a stall or a resume): show the spinner at once.
    public var isOpening: Bool { phase == .loading || session?.state == .loading }
    /// Show the spinner only once buffering has lasted this long: engines report a moment of it on
    /// every resume (AVPlayer checks its buffer before playing), which isn't worth a flash.
    public static let spinnerDelay: Duration = .milliseconds(500)

    /// The layer to show: the current engine's (it changes when the session falls back to another engine).
    /// The engine still opening the file counts: its layer goes into the window before frames arrive.
    public var videoLayer: CALayer? { (session?.player ?? session?.loadingPlayer)?.videoLayer }

    /// The picture's width ÷ height once the file is open: the Mac window locks to it.
    public var videoAspectRatio: Double? { phase == .ready ? session?.videoAspectRatio : nil }

    #if os(tvOS)
    /// The TV mode this video wants (dynamic range such as Dolby Vision, and frame rate), for the
    /// window's `avDisplayManager`; nil when nothing is playing or the display should be left alone.
    /// Asked for as soon as the session knows it, while the file still opens: the TV changes mode
    /// then, and the first play waits for it (`displaySwitch`).
    /// Before the session has it, the mode worked out when the title was picked (`prepareDisplay`).
    public var displayCriteria: AVDisplayCriteria? { displaySession?.displayCriteria ?? earlyDisplay?.criteria }
    /// The TV mode worked out from the title's details the moment it was picked.
    private var earlyDisplay: ExpectedDisplayMode?
    /// The session whose mode counts: this title's (nil while the next one loads, so the previous
    /// episode's session doesn't stand in for it).
    private var displaySession: PlaybackSession?

    /// Asks the TV for the title's mode at once, from its server details and the last measured
    /// device (no HDMI query): the TV switches while the player connects, probes and opens the file.
    private func prepareDisplay(_ detail: MediaItemDetail, versionID: String?) {
        guard let environment = CapabilityProbe.quickEnvironment() else { return }
        let version = versionID.flatMap { id in detail.item.media.first { $0.id == id } }
        guard let mode = PlaybackSession.expectedDisplayMode(for: detail, version: version, environment: environment) else { return }
        // The same mode again (fresh details): keep the request already made.
        if earlyDisplay?.display != mode.display { earlyDisplay = mode }
    }
    #endif

    /// Text to draw over the video, for engines that leave subtitles to the app.
    public var subtitleText: AttributedString? {
        guard let player = session?.player, !player.drawsSubtitles,
              let text = session?.subtitle?.attributed, !text.characters.isEmpty else { return nil }
        return text
    }

    /// Picture subtitles (PGS, VobSub) to draw over the video at their own places.
    public var subtitlePictures: [SubtitlePicture] {
        guard let player = session?.player, !player.drawsSubtitles else { return [] }
        return session?.subtitle?.images ?? []
    }

    public var audioOptions: [TrackOption] {
        guard let session else { return [] }
        return session.audioStreams.map { TrackOption(id: $0.id, title: ItemText.trackTitle($0), isSelected: $0 == session.selectedAudio) }
    }

    public var subtitleOptions: [TrackOption] {
        guard let session else { return [] }
        return session.subtitleStreams.map { TrackOption(id: $0.id, title: ItemText.trackTitle($0), isSelected: $0 == session.selectedSubtitle) }
    }

    public var subtitlesOff: Bool { session?.selectedSubtitle == nil }
    public var subtitleOffset: Double { session?.player?.subtitleOffset ?? 0 }
    public private(set) var audioDelay: Double = 0
    public var supportsAudioDelay: Bool { session?.player?.supportsAudioDelay ?? false }

    /// "Skip Intro" / "Skip Credits" while a marker is current.
    public var skipTitle: String? {
        guard let marker = session?.skipMarker else { return nil }
        return switch marker.kind {
        case .intro: "Skip Intro"
        case .credits: "Skip Credits"
        case .commercial: "Skip Ad"
        case .other: "Skip"
        }
    }

    /// The next episode, offered near the end.
    public var nextUp: MediaItem? { session?.nextUp }

    /// Whole seconds until the next episode plays by itself (autoplay on); nil without a countdown.
    public var nextUpCountdown: Int? {
        guard nextUp != nil, let at = session?.nextUpAutoplayAt else { return nil }
        return max(0, Int((at - currentTime).rounded(.up)))
    }

    /// "Intro skipped" for a few seconds after auto-skip jumped over one (with a Watch button).
    public var autoSkippedTitle: String? {
        guard let marker = session?.autoSkipped else { return nil }
        return switch marker.kind {
        case .intro: "Intro skipped"
        case .credits: "Credits skipped"
        case .commercial: "Ad skipped"
        case .other: "Skipped"
        }
    }

    /// Goes back to what auto-skip just jumped over.
    public func watchSkipped() {
        guard let session else { return }
        Task { await session.watchSkipped() }
    }

    /// How the app draws text subtitles (and MPV draws its own).
    public var subtitleStyle: SubtitleStyle { library.settings.subtitleStyle }

    /// How long the controls stay up without input while a video plays (Settings → Playback).
    public var controlsHideDelay: Duration { .seconds(library.settings.controlsHideDelay) }
    /// Off: the controls never hide by themselves ("Hide controls after: Never").
    public var hidesIdleControls: Bool { library.settings.controlsHideDelay != AppSettings.neverHideControls }

    /// Hands a changed subtitle style (Settings) to the playing engine.
    public func subtitleStyleChanged() {
        session?.subtitleStyle = library.settings.subtitleStyle
    }

    /// One choice in the quality picker.
    public enum QualityOption: Hashable, Identifiable, Sendable {
        /// The session switches by itself.
        case auto
        case fixed(StreamQuality)
        public var id: String { if case let .fixed(quality) = self { quality.id } else { "auto" } }
    }

    /// The quality picker: Auto, Original, the server's conversions below the file's bitrate, and
    /// a downloaded copy's step (nothing below it). Empty when the original is all there is; a
    /// download alone shows as its one step, so the player says it plays from the device.
    public var qualityOptions: [QualityOption] {
        let choices = session?.qualityChoices ?? [.original]
        guard choices.count > 1 else { return session?.localCopy != nil ? choices.map { .fixed($0) } : [] }
        return [.auto] + choices.map { .fixed($0) }
    }
    /// A quality chosen by hand shows as chosen at once, while it waits to take over.
    public var selectedQualityOption: QualityOption {
        if let chosen = session?.switchingToQuality { return .fixed(chosen) }
        return session?.isAutoQuality ?? true ? .auto : .fixed(selectedQuality)
    }
    /// What is playing now (in Auto, what Auto picked).
    public var selectedQuality: StreamQuality { session?.quality ?? .original }

    public func selectQualityOption(_ option: QualityOption) {
        switch option {
        case .auto: session?.setAutoQuality(true)
        case let .fixed(quality):
            if session?.isAutoQuality == true, quality == selectedQuality {
                session?.setAutoQuality(false)   // keep what plays, stop switching
            } else {
                selectQuality(quality)
            }
        }
    }

    /// "Auto (Original)", "Original · 120 Mbps", "8 Mbps · 1080p (Downloaded)".
    public func title(for option: QualityOption) -> String {
        switch option {
        case .auto: "Auto (\(Self.qualityTitle(selectedQuality)))"
        case let .fixed(quality): stepTitle(quality)
        }
    }

    /// A step of the list: the original with its bitrate, and the downloaded step marked.
    func stepTitle(_ quality: StreamQuality) -> String {
        var title = Self.qualityTitle(quality)
        if quality.isOriginal, let kbps = session?.version?.bitrate { title += " · \(Self.bitrateTitle(kbps))" }
        if quality == session?.downloadedQuality { title += " (Downloaded)" }
        return title
    }

    /// The stream that will take over, shown underneath the playing one so its first frame is
    /// already up when it does (a layer that only enters the window then flashes black): the one
    /// Auto is preparing, or one opening to replace the current stream (a quality chosen, a track
    /// change on a conversion).
    public var standbyVideoLayer: CALayer? { underneathPlayer?.videoLayer }

    private var underneathPlayer: (any PlayerAdapter)? {
        guard let session else { return nil }
        if let standby = session.standbyPlayer { return standby }
        // Opening the first stream, it is the main layer itself (`videoLayer`).
        return session.player != nil ? session.loadingPlayer : nil
    }

    /// The player view while it is on screen: it cuts between streams on a frame boundary.
    @ObservationIgnored public weak var displayCutter: (any DisplayCutter)? {
        didSet { session?.displayCutter = displayCutter }
    }

    /// The layer underneath is in a window now.
    public func standbyLayerAttached() {
        guard let player = underneathPlayer else { return }
        Task { await player.videoLayerDidMoveToWindow() }
    }

    /// "Original", "8 Mbps · 1080p".
    public nonisolated static func qualityTitle(_ quality: StreamQuality) -> String {
        guard let kbps = quality.maxBitrate else { return "Original" }
        let rate = bitrateTitle(kbps)
        return quality.maxHeight.map { "\(rate) · \($0)p" } ?? rate
    }

    /// "8 Mbps", "700 kbps".
    nonisolated static func bitrateTitle(_ kbps: Int) -> String {
        kbps >= 1000 ? "\(kbps / 1000) Mbps" : "\(kbps) kbps"
    }

    /// After repeated stalls: "Playback keeps pausing to load. Switch to 8 Mbps · 1080p?"
    /// Nil when the offer is turned off (Settings → Playback, or "Keep Original" once).
    public var qualitySuggestion: StreamQuality? {
        library.settings.offerLowerQuality ? session?.suggestedQuality : nil
    }

    /// "Keep Original": dismisses the offer and stops offering (it can be turned back on in Settings).
    public func dismissQualitySuggestion() {
        session?.dismissQualitySuggestion()
        library.settings.offerLowerQuality = false
    }

    /// Switches to `quality` at the current position (Original plays the file directly again).
    public func selectQuality(_ quality: StreamQuality) {
        guard let session, quality != session.quality || session.isAutoQuality else { return }
        change("Quality", in: session, title: "Couldn't Change Quality",
               message: { "\(UserMessage.qualityFailureReason($0)) Playback continues as before." },
               retry: { [weak self] in self?.selectQuality(quality) }) { try await $0.selectQuality(quality) }
    }

    /// Runs a track or quality change. A cancelled change was replaced by a newer choice, or the
    /// player closed: not a failure. Any other failure leaves playback as it was and offers a retry.
    private func change(_ what: String, in session: PlaybackSession, title: String,
                        message: @escaping @MainActor (Error) -> String, retry: @escaping @MainActor () -> Void,
                        _ work: @escaping @MainActor (PlaybackSession) async throws -> Void) {
        Task {
            do {
                try await work(session)
            } catch is CancellationError {
            } catch {
                guard !closed, self.session === session else { return }
                Self.logger.error("\(what, privacy: .public) change failed: \(String(describing: error), privacy: .public)")
                library.showAlert(AlertContent(title: title, message: message(error), retryTitle: "Try Again",
                                               code: UserMessage.code(for: error)), retry: retry)
            }
        }
    }

    /// Engine, file and plan facts for the stats overlay.
    public var stats: [StatsLine] {
        guard let session, let version = session.version else { return [] }
        return PlaybackStats.lines(session: session, version: version, connection: backend?.connectionKind)
    }

    // MARK: Starting

    func start() async {
        HangMonitor.shared.start()
        await runLoad(request)
    }

    /// Loads `request` in a task of its own that closing (or a newer load) cancels.
    private func runLoad(_ request: PlayRequest) async {
        loadTask?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.load(request)
        }
        loadTask = task
        await task.value
    }

    private func load(_ request: PlayRequest) async {
        self.request = request
        phase = .loading
        pendingStart = nil
        #if os(tvOS)
        displaySession = nil
        earlyDisplay = nil
        // From a title page the details are here already: the TV starts switching on the click.
        if let known = library.recentDetail(request.item) { prepareDisplay(known, versionID: request.versionID) }
        #endif
        let signposter = AppLog.signposter
        let opening = signposter.beginInterval("Open player", id: signposter.makeSignpostID())
        defer { signposter.endInterval("Open player", opening) }
        do {
            let backend = try await signposter.interval("Backend") {
                try await library.playbackBackend(for: request.item.serverID)
            }
            self.backend = backend
            let detail: MediaItemDetail
            if let known = request.known {
                let paths = known.media.flatMap(\.parts).map { URLComponents(string: $0.key)?.path ?? "?" }
                Self.logger.debug("Extra \(known.id.key, privacy: .public): \(known.media.count) versions, parts \(paths, privacy: .public)")
            }
            if let known = request.known, !known.media.isEmpty {
                detail = MediaItemDetail(item: known)
            } else {
                detail = try await signposter.interval("Item detail") {
                    try await backend.item(request.item)
                }
            }
            guard !closed else { return }
            library.remember(detail)
            #if os(tvOS)
            prepareDisplay(detail, versionID: request.versionID)
            #endif
            item = detail.item
            serverChapters = detail.chapters
            let artwork = detail.item.primaryImage ?? detail.item.backdrop
            system.loadArtwork(library.imageURL(artwork, serverID: detail.item.id.serverID, width: 600, height: 900))
            pendingStart = request.startAt ?? PlaybackSession.resumePosition(for: detail.item)
            let version = request.versionID.flatMap { id in detail.item.media.first { $0.id == id } }
            let next = await signposter.interval("Next episode") { await nextEpisode(after: detail.item) }
            let session = await signposter.interval("Make session") { await library.playback.makeSession(backend) }
            guard !closed else { return }
            self.session = session
            session.displayCutter = displayCutter
            #if os(tvOS)
            session.preparedDisplayMode = earlyDisplay
            displaySession = session
            #endif
            let settings = library.settings
            let item = detail.item
            session.subtitleStyle = settings.subtitleStyle
            session.subtitleCanvasSize = subtitleCanvasSize
            session.outputRate = settings.matchSampleRate ? SystemOutputSampleRate.shared : nil
            session.onTrackChoice = { choice in settings.remember(choice, for: item) }
            session.beforeFirstPlay = { [displaySwitch] in await displaySwitch.settled() }
            let server = request.item.serverID
            session.lastMeasuredSpeed = { [library] in library.network.estimate(for: server) }
            session.onAutoplayNext = { [weak self] _ in
                guard let self else { return }
                // The sleep timer was set to stop here: the next episode doesn't start.
                if self.sleepTimer == .endOfItem { self.sleepTimerFired() } else { self.playNext() }
            }
            var preferences = settings.playbackPreferences(for: item, system: .current)
            preferences.startQuality = await signposter.interval("Start quality") {
                await startQuality(for: version ?? detail.item.media.first, preferences: preferences, backend: backend)
            }
            guard !closed else { return }
            // From here the session shows the position and takes seeks (also while it opens the file).
            let startAt = pendingStart
            pendingStart = nil
            try await signposter.interval("Session start") {
                try await session.start(detail, version: version, startAt: startAt, next: next, preferences: preferences)
            }
            guard !closed else {
                await session.stop()
                return
            }
            audioDelay = 0
            phase = .ready
            signposter.emitEvent("Player ready")
            thumbnails.load(backend: backend, part: session.part)
            watchSpeed(of: session, server: request.item.serverID)
            watchConnection(of: session, backend: backend, server: request.item.serverID)
            watchSystemState()
        } catch {
            // Closed, or replaced by a newer load (Try Again, the next episode): not a failure.
            guard !closed, !Task.isCancelled, !(error is CancellationError) else { return }
            Self.logger.error("Couldn't start playback: \(String(describing: error), privacy: .public)")
            phase = .failed(Self.alert(for: error, serverName: library.serverName(request.item.serverID)))
        }
    }

    static func alert(for error: Error, serverName: String?) -> AlertContent {
        .forError(error, serverName: serverName)
    }

    public func retry() {
        guard !closed else { return }
        Task { await runLoad(request) }
    }

    /// Watch progress isn't reaching the server: told once per player, without interrupting playback
    /// (progress reports are otherwise never shown, as one failure means nothing).
    @ObservationIgnored private var toldProgressProblem = false

    private func tellProgressProblem(_ error: Error) {
        toldProgressProblem = true
        ErrorReporter.shared.record(error, context: "Player.progress", shown: true)
        let server = library.serverName(request.item.serverID).map { "“\($0)”" } ?? "the server"
        library.showAlert(AlertContent(title: "Progress Isn't Being Saved",
                                       message: "Playback continues, but where you are isn't reaching \(server), so Continue Watching may be out of date.",
                                       code: AlertContent.errorCode(for: error)))
    }

    /// Playback that had started stopped with an error (the stream broke off, the decoder or audio
    /// output failed). Before, the picture just froze; now the failure panel shows why, and Try
    /// Again reopens the item where it stopped.
    private func playbackBroke(_ error: PlaybackError) {
        guard !closed, phase == .ready else { return }
        let position = session?.player?.currentTime ?? currentTime
        ErrorReporter.shared.record(error, context: "Player.broke", shown: true)
        var resume = request
        resume.startAt = position.isFinite && position > 1 ? position : nil
        request = resume
        phase = .failed(UserMessage.alert(for: PlaybackSession.SessionError.playback(error),
                                          serverName: library.serverName(request.item.serverID)))
        // The session stops (sending its final progress report) and the position is saved, as
        // when the player closes; Try Again opens a new session.
        Task { [library] in await finishCurrent(library: library) }
    }

    // MARK: Connection speed

    /// The step to start on, from the same list the player offers (`StreamQuality.playChoices`): a
    /// downloaded copy is one of its steps. In Auto: the best the connection carries, the download
    /// when nothing above it fits (or the server can't be reached). Without Auto: the original, or
    /// the download when only it can play. The connection comes from what earlier titles measured
    /// on this server, else a two-second download now.
    private func startQuality(for version: MediaVersion?, preferences: PlaybackSession.Preferences,
                              backend: any MediaServerBackend) async -> StreamQuality {
        guard let version, let part = version.parts.first else { return .original }
        let downloaded = backend.localCopy(of: request.item).flatMap { $0.originalPartID == part.id ? $0.quality : nil }
        let choices = StreamQuality.playChoices(fileBitrate: version.bitrate, serverConverts: true,
                                                canStream: backend.canStream, downloaded: downloaded)
        guard preferences.autoQuality, choices.count > 1 else { return choices.first ?? .original }
        let server = request.item.serverID
        var estimate = library.network.estimate(for: server)
        if estimate == nil, let measure = library.playback.measureSpeed,
           let source = try? await backend.playbackSource(for: part) {
            estimate = await measure(source)
            if let estimate { library.network.record(estimate, for: server) }
        }
        let quality = AutoQuality.startQuality(estimate: estimate, choices: choices, fileBitrate: version.bitrate, downloaded: downloaded)
        Self.logger.info("Starting on \(quality.id, privacy: .public) (connection \(estimate.map { String(format: "%.1f Mbps", $0 / 1_000_000) } ?? "unknown", privacy: .public))")
        return quality
    }

    /// While the downloaded copy plays, nothing measures the connection, so the watch does: a
    /// short download now and then (Auto needs a current speed to climb), and the server tried
    /// again if the play started without it, so its qualities are offered once it is back.
    private func watchConnection(of session: PlaybackSession, backend: any MediaServerBackend, server: String) {
        connectionWatch?.stop()
        connectionWatch = nil
        guard session.downloadedQuality != nil, let measure = library.playback.probeSpeed else { return }
        let settings = library.settings
        let watch = ConnectionWatch(serverID: server, estimates: library.network,
                                    allowsCellular: { settings.downloadsOverCellular }, measure: measure)
        let onDownload = { [weak session] in session.map { $0.quality == $0.downloadedQuality } ?? false }
        watch.start(
            needs: ConnectionWatch.Needs(
                server: { onDownload() && !backend.canStream },
                speed: { [weak session] in
                    guard let session, onDownload(), session.isAutoQuality, backend.canStream else { return false }
                    return session.qualityChoices.count > 1
                }),
            reconnect: { [weak self, weak session] in
                guard let self, let session, let local = backend as? LocalFirstBackend,
                      let reached = try? await self.library.backend(for: server) else { return false }
                local.connect(reached)
                if let detail = session.detail, let fresh = try? await local.item(detail.item.id) {
                    session.serverReturned(fresh)
                }
                return true
            },
            source: { [weak session] in
                guard let part = session?.part else { throw MediaError.notFound }
                return try await backend.playbackSource(for: part)
            })
        connectionWatch = watch
    }

    /// While playing, what the engine measures keeps the server's estimate current (MPV's figure
    /// drops to nothing when its cache is full, so it isn't used).
    private func watchSpeed(of session: PlaybackSession, server: String) {
        speedTask?.cancel()
        speedTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled, let player = session.player, session.state == .playing,
                      player.engine != .mpv, let speed = player.networkSpeed else { continue }
                self.library.network.record(speed, for: server)
            }
        }
    }

    // MARK: Scrubber pictures

    /// The server has scrubber pictures for this file and they have arrived.
    public var hasPreviewThumbnails: Bool { thumbnails.isReady }

    /// The scrubber picture for `time`, when the server made them.
    public func previewImage(at time: TimeInterval) -> CGImage? {
        thumbnails.image(at: time)
    }

    // MARK: Transport

    public func togglePlayPause() {
        guard let session else { return }
        system.noteToggle()
        if session.state == .playing || session.state == .buffering { session.pause() } else { session.play() }
    }

    public func play() { session?.play() }
    public func pause() { session?.pause() }

    /// The app went to the background (the TV button, another app): pause, so the position is
    /// reported and the film waits where it was. An app that isn't showing never keeps playing video.
    public func pauseForBackground() {
        guard let session, session.state == .playing || session.state == .buffering else { return }
        Self.logger.info("Paused: the app went to the background")
        session.pause()
    }

    // MARK: The system (Now Playing, screen saver)

    /// While open: Now Playing follows the player, and the screen stays on while it plays.
    private func watchSystemState() {
        system.start(.init(play: { [weak self] in self?.play() },
                           pause: { [weak self] in self?.pause() },
                           toggle: { [weak self] in self?.togglePlayPause() },
                           seek: { [weak self] time in self?.seek(to: time) },
                           skip: { [weak self] seconds in self?.seek(by: seconds) })) { [weak self] in
            guard let self else { return SystemPlayback.State(active: false) }
            // Only while open: these tell the user through the library, which (held unowned)
            // may already be gone once the player has closed.
            if !closed { reportSessionProblems() }
            if sleepTimer == .endOfItem, session?.state == .ended { sleepTimerFired() }
            let lastMinute = duration > 0 && duration - currentTime <= Self.sleepWarningLead
            if inLastMinute != lastMinute { inLastMinute = lastMinute }
            let active = session.map { [.playing, .buffering, .loading].contains($0.state) } ?? false
            guard item != nil else { return SystemPlayback.State(active: active) }
            return SystemPlayback.State(active: active, nowPlaying: .init(title: title, subtitle: subtitle, duration: duration,
                                                                          position: currentTime, playing: isPlaying))
        }
    }

    /// Problems the session noticed on its own (once a tick): playback broke off, progress isn't
    /// being saved, the subtitle it chose couldn't load.
    private func reportSessionProblems() {
        if phase == .ready, case let .failed(error)? = session?.state { playbackBroke(error) }
        if !toldProgressProblem, let problem = session?.progressProblem { tellProgressProblem(problem) }
        if let failure = session?.startSubtitleFailure {
            session?.clearStartSubtitleFailure()
            ErrorReporter.shared.record(failure.error, context: "Player.startSubtitle", shown: true)
            let id = failure.stream.id
            library.showAlert(AlertContent(title: "Subtitle Unavailable",
                                           message: "\(UserMessage.trackFailureReason(failure.error, track: "subtitle")) Playback continues.",
                                           retryTitle: "Try Again", code: AlertContent.errorCode(for: failure.error))) { [weak self] in
                self?.selectSubtitle(id)
            }
        }
    }

    public func seek(to time: TimeInterval) {
        let target = min(max(0, time), max(0, duration - 1))
        if pendingStart != nil { return pendingStart = target }   // not started yet: start there
        guard let session else { return }
        Task { await session.seek(to: target) }
    }

    public func seek(by seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    public func skip() {
        guard let session else { return }
        Task { await session.skip() }
    }

    public func dismissNextUp() { session?.dismissNextUp() }

    /// Plays the offered next episode in place.
    public func playNext() {
        guard let next = nextUp else { return }
        Task {
            await finishCurrent(library: library)
            guard !closed else { return }
            await runLoad(PlayRequest(item: next.id))
        }
    }

    // MARK: Tracks

    public func selectAudio(_ id: String) {
        guard !closed, let session, let stream = session.audioStreams.first(where: { $0.id == id }) else { return }
        change("Audio", in: session, title: "Audio Track Unavailable",
               message: { "\(UserMessage.trackFailureReason($0, track: "audio track")) Playback continues as before." },
               retry: { [weak self] in self?.selectAudio(id) }) { try await $0.selectAudio(stream) }
    }

    /// nil turns subtitles off.
    public func selectSubtitle(_ id: String?) {
        guard !closed, let session else { return }
        let stream = id.flatMap { id in session.subtitleStreams.first { $0.id == id } }
        // A track no longer offered (another engine took over meanwhile): leave things as they
        // are rather than turning subtitles off.
        if id != nil, stream == nil { return }
        change("Subtitle", in: session, title: "Subtitle Unavailable",
               message: { "\(UserMessage.trackFailureReason($0, track: "subtitle")) Playback continues." },
               retry: { [weak self] in self?.selectSubtitle(id) }) { try await $0.selectSubtitle(stream) }
    }

    /// The picture's size on screen in pixels: styled (ASS) subtitles are drawn at that size.
    public func setSubtitleCanvas(_ pixels: CGSize) {
        guard pixels.width >= 1, pixels.height >= 1, pixels != subtitleCanvasSize else { return }
        subtitleCanvasSize = pixels
        session?.subtitleCanvasSize = pixels
    }

    @ObservationIgnored private var subtitleCanvasSize: CGSize?

    /// Off → each subtitle in turn → off (the `s` key).
    public func cycleSubtitles() {
        let options = subtitleOptions
        guard !options.isEmpty else { return }
        guard let current = options.firstIndex(where: \.isSelected) else { return selectSubtitle(options[0].id) }
        selectSubtitle(current + 1 < options.count ? options[current + 1].id : nil)
    }

    /// Each audio track in turn (the `a` key).
    public func cycleAudio() {
        let options = audioOptions
        guard options.count > 1 else { return }
        let current = options.firstIndex(where: \.isSelected) ?? -1
        selectAudio(options[(current + 1) % options.count].id)
    }

    public func setSubtitleOffset(_ seconds: Double) {
        session?.setSubtitleOffset(seconds)
    }

    public func setAudioDelay(_ seconds: Double) {
        audioDelay = seconds
        session?.setAudioDelay(seconds)
    }

    /// Sizes an engine's `videoLayer` to the player view (the engines letterbox themselves).
    public static func layoutVideo(_ layer: CALayer, bounds: CGRect, scale: CGFloat) {
        VideoLayout.apply(layer, bounds: bounds, scale: scale)
    }

    /// The video layer is in a window now (the native engine re-shows its frame).
    public func videoLayerAttached() {
        guard let player = session?.player ?? session?.loadingPlayer else { return }
        Task { await player.videoLayerDidMoveToWindow() }
    }

    // MARK: Debug diagnostics

    /// Debug builds on macOS: where `saveDiagnostics` writes (the developer folder the sandbox may
    /// write to). nil in Release.
    public static var diagnosticsDirectory: URL? {
        DeveloperSession.liveDirectory?.appendingPathComponent("player-diagnostics", isDirectory: true)
    }

    /// Writes the stats, the engine's log and `extraFiles` (a window capture) into a new folder
    /// under `diagnosticsDirectory`. Returns the folder.
    public func saveDiagnostics(extraFiles: [String: Data] = [:]) throws -> URL? {
        guard let base = Self.diagnosticsDirectory else { return nil }
        let header = "\(item?.title ?? request.item.key) at \(String(format: "%.1f", currentTime)) s, state \(String(describing: session?.state))"
        return try PlayerDiagnostics.save(to: base, header: header, stats: stats.map { ($0.label, $0.value) }, videoLayer: videoLayer,
                                          engineLog: session?.player?.engineLog ?? [], extraFiles: extraFiles)
    }

    // MARK: Sleep timer

    /// Stops playback and leaves the player after a while, or when the current title ends. Wall-clock
    /// time (pausing doesn't stop it); it carries over to the next episode when autoplay plays one.
    public enum SleepTimer: Hashable, Sendable, Identifiable {
        case minutes(Int)
        /// At the end of the current episode or film: autoplay doesn't start the next one.
        case endOfItem

        public var id: String { if case let .minutes(minutes) = self { "\(minutes)" } else { "end" } }
        public static let choices: [SleepTimer] = [.minutes(15), .minutes(30), .minutes(45), .minutes(60), .minutes(90), .minutes(120), .endOfItem]
    }

    /// How long before the timer ends the "Sleep Timer" prompt appears, with Keep Watching.
    public static let sleepWarningLead: TimeInterval = 60

    public var sleepTimer: SleepTimer? { sleep.timer }
    /// When a timed sleep timer ends.
    public var sleepDeadline: Date? { sleep.deadline }

    public func setSleepTimer(_ timer: SleepTimer?) {
        sleep.set(timer, warningLead: Self.sleepWarningLead) { [weak self] in self?.sleepTimerFired() }
    }

    /// The prompt shows: the last minute of a timed timer, or for "end of episode" from the next-up
    /// point (final credits) or the last minute.
    public var showsSleepWarning: Bool {
        switch sleepTimer {
        case .none: false
        case .minutes: sleep.warningDue
        case .endOfItem: nextUp != nil || inLastMinute
        }
    }

    /// The title's last minute, checked twice a second: views asking `showsSleepWarning` must not
    /// be redrawn on every clock tick.
    private var inLastMinute = false

    /// "End of Episode" or "End of Movie", for the menu and the prompt.
    public var endOfItemTitle: String { item?.type == .episode ? "End of Episode" : "End of Movie" }

    /// Time's up: pause, then leave the player (reporting the position, as Back would).
    private func sleepTimerFired() {
        guard !closed else { return }
        Self.logger.info("Sleep timer ended: closing the player")
        sleep.cancel()
        session?.pause()
        close()
    }

    // MARK: Closing

    /// Reports the final position, updates the cache's watch state, and dismisses the player.
    /// Leaving is a fade, not a cut: the picture (paused) fades to black (`isClosing`); on Apple TV
    /// the TV gets its own mode back while the screen is black and the player waits for it to
    /// settle (`releasesDisplay`); then the black player fades out over Home. Without that, Home
    /// flashed up and then went black as the TV left Dolby Vision.
    public func close() {
        guard !closed else { return }
        stopWork()
        session?.pause()
        isClosing = true
        // However the steps below go (a server that stopped answering, a TV that never reports
        // its mode change), the player leaves the screen: a player stuck on a black screen with
        // Back already used up was the worst way to fail.
        Task { [weak self, weak library] in
            try? await Task.sleep(for: Self.closeWatchdog)
            guard let self, let library, library.nowPlaying === self else { return }
            Self.logger.error("Closing took longer than \(Self.closeWatchdog, privacy: .public): leaving the player anyway")
            library.playerDidClose(self)
        }
        // Held until the last position is saved: once told the player closed, the library may
        // otherwise go (signing out) while that save still needs it.
        Task { [library] in
            try? await Task.sleep(for: Self.closeFade)
            // Stopped once the picture is black: stopping blanks the video layer at once.
            async let finished: Void = finishCurrent(library: library)
            #if os(tvOS)
            releasesDisplay = true
            await displaySwitch.settled(startGrace: .milliseconds(600))
            #endif
            library.playerDidClose(self)
            await finished
        }
    }

    /// Back was pressed: the screen fades to black before the player goes.
    public private(set) var isClosing = false
    /// The screen is black: the display host gives the TV its own mode back (Apple TV).
    public private(set) var releasesDisplay = false
    /// The picture's fade to black when leaving.
    public static let closeFade: Duration = .milliseconds(350)
    /// The longest leaving may take before the player goes regardless (`close`): beyond the
    /// TV's mode change (`DisplaySwitchGate.limit`, 10 s), so it only ever catches a stuck close.
    static let closeWatchdog: Duration = .seconds(12)

    /// Stops without telling the server (sign-out, or another title replacing this one).
    func closeWithoutReporting() {
        stopWork()
        session?.player?.stop()
    }

    /// Ends everything the player runs besides the session itself.
    private func stopWork() {
        closed = true
        loadTask?.cancel()
        thumbnails.cancel()
        speedTask?.cancel()
        connectionWatch?.stop()
        sleep.cancel()
        system.stop()
        HangMonitor.shared.stop()
    }

    private func finishCurrent(library: LibraryModel) async {
        guard let session, let item = session.detail?.item else { return }
        // The engine's own clock: the session's copy lags by up to one event.
        let position = session.player?.currentTime ?? session.currentTime
        let length = session.player?.duration ?? session.duration ?? item.duration ?? 0
        let ended = session.player?.state == .ended || session.state == .ended
        await session.stop()
        self.session = nil
        await library.recordPlayback(of: item, position: position, duration: length, ended: ended)
    }

    // MARK: Next episode

    /// The episode after `item` in the cache: the next in its season, else the first of the next season.
    private func nextEpisode(after item: MediaItem) async -> MediaItem? {
        guard item.type == .episode, let season = item.parentID, let index = item.index else { return nil }
        let store = library.store
        do {
            if let next = try await store.children(of: season).first(where: { ($0.index ?? 0) > index }) {
                return next
            }
            guard let show = item.grandparentID, let seasonNumber = item.parentIndex else { return nil }
            for later in try await store.children(of: show) where (later.index ?? 0) > seasonNumber {
                if let first = try await store.children(of: later.id).first { return first }
            }
        } catch {
            // No Up Next card this time; recorded so a missing next episode can be explained.
            ErrorReporter.shared.record(error, context: "Player.nextEpisode")
        }
        return nil
    }
}

extension LibraryModel {
    /// After playback: the cache shows the new watch state straight away, and the server's own
    /// view (it applied our progress reports) arrives with a sync shortly after.
    func recordPlayback(of item: MediaItem, position: TimeInterval, duration: TimeInterval, ended: Bool) async {
        let finished = ended || (duration > 0 && position >= duration * 0.9)
        do {
            if finished {
                try await store.updateWatchState(item.id, playCount: (item.playCount ?? 0) + 1, resumePosition: nil, lastPlayedAt: Date())
            } else if position >= 5 {
                try await store.updateWatchState(item.id, playCount: item.playCount, resumePosition: position, lastPlayedAt: Date())
            }
        } catch {
            Self.logger.error("Couldn't update watch state: \(String(describing: error), privacy: .public)")
        }
        cacheChanged()
        let serverID = item.id.serverID
        Task {
            try? await Task.sleep(for: .seconds(3))
            if let backend = connectedBackend(for: serverID) { sync.sync(backend) }
        }
    }
}

/// One picture of a picture-based subtitle (PGS, VobSub, DVB), with its forced flag, for the apps
/// (which don't import PlaybackKit).
public typealias SubtitlePicture = SubtitleImage
