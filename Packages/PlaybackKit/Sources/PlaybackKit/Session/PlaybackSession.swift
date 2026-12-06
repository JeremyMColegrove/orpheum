#if os(tvOS)
import AVFoundation
#endif
import Foundation
import MediaCore
import Observation
import os

/// Owns one viewing: plans it (`PlaybackPlanner`: engine, tracks, video and audio handling), opens
/// it in the planned engine (falling back to the next one if that fails), resumes, applies offsets,
/// reports progress to the server, and raises the skip and next-episode prompts from markers.
///
/// Tracks are chosen by the planner in the backend's terms (`MediaStream`s), then mapped to the
/// engine's tracks by position: the n-th audio stream of the file is the engine's n-th audio track.
/// Sidecar subtitles map by stream ID.
@MainActor
@Observable
public final class PlaybackSession {
    /// Choices to apply when playback starts (the app's settings, and what was remembered for the
    /// series or the item).
    public struct Preferences: Sendable, Equatable {
        public var audioLanguage: String?
        /// The language subtitles are wanted in.
        public var subtitleLanguage: String?
        /// When subtitles come on by themselves (`SubtitleMode`).
        public var subtitleMode: SubtitleMode
        public var subtitleOffset: Double
        /// Markers jumped over without asking (intro; credits that aren't the final ones).
        public var autoSkip: Set<Marker.Kind>
        /// Play the next episode when the next-up countdown ends.
        public var autoplayNext: Bool
        /// Auto quality: switch streams by themselves to keep playing (`AutoQuality`).
        public var autoQuality: Bool
        /// The stream to start on (Auto picks it from the measured connection; `AutoQuality.startQuality`).
        public var startQuality: StreamQuality
        /// The audio track remembered for this item or series: wins over `audioLanguage` when the
        /// file has a track in its language.
        public var audioTrack: TrackHint?
        /// The subtitle remembered for this item or series (subtitles on): wins over the automatic choice.
        public var subtitleTrack: TrackHint?
        /// The system's accessibility media preferences (`PlaybackPreferences.prefersSDH`, `.prefersAudioDescription`).
        public var prefersSDH = false
        public var prefersAudioDescription = false

        public init(audioLanguage: String? = nil, subtitleLanguage: String? = nil, subtitleMode: SubtitleMode = .always,
                    subtitleOffset: Double = 0, autoSkip: Set<Marker.Kind> = [], autoplayNext: Bool = false,
                    autoQuality: Bool = false, startQuality: StreamQuality = .original,
                    audioTrack: TrackHint? = nil, subtitleTrack: TrackHint? = nil) {
            self.audioTrack = audioTrack
            self.subtitleTrack = subtitleTrack
            self.autoQuality = autoQuality
            self.startQuality = startQuality
            self.audioLanguage = audioLanguage
            self.subtitleLanguage = subtitleLanguage
            self.subtitleMode = subtitleMode
            self.subtitleOffset = subtitleOffset
            self.autoSkip = autoSkip
            self.autoplayNext = autoplayNext
        }
    }

    /// How long the next-up card counts down at the final credits before the next episode plays.
    public nonisolated static let nextUpCountdown: TimeInterval = 10

    /// What the user just chose, for remembering (`onTrackChoice`).
    public struct TrackChoice: Sendable, Equatable {
        public var audioLanguage: String?
        public var subtitleLanguage: String?
        public var subtitlesOn: Bool
        /// The chosen subtitle is a forced track.
        public var subtitleForced: Bool
        public var subtitleOffset: Double
        /// The chosen tracks themselves (nil: none, or subtitles off).
        public var audio: TrackHint?
        public var subtitle: TrackHint?

        public init(audioLanguage: String?, subtitleLanguage: String?, subtitlesOn: Bool, subtitleForced: Bool = false,
                    subtitleOffset: Double, audio: TrackHint? = nil, subtitle: TrackHint? = nil) {
            self.audio = audio
            self.subtitle = subtitle
            self.audioLanguage = audioLanguage
            self.subtitleLanguage = subtitleLanguage
            self.subtitlesOn = subtitlesOn
            self.subtitleForced = subtitleForced
            self.subtitleOffset = subtitleOffset
        }
    }

    public enum SessionError: Error, Equatable, Sendable {
        case noPlayableVersion
        case playback(PlaybackError)
        case server(MediaError)
    }

    // MARK: State

    public private(set) var player: (any PlayerAdapter)?
    /// The engine opening the file, before it becomes `player`: the view shows its video layer
    /// already, so the layer is in a window before the first frame arrives (a frame sent to a layer
    /// outside a window is never shown, and showing it later costs a seek).
    public private(set) var loadingPlayer: (any PlayerAdapter)?
    /// When the stream a reopen opened was ready (`catchUp` starts), to time the opening.
    private var newStreamOpenedAt: ContinuousClock.Instant?
    public private(set) var detail: MediaItemDetail?
    public private(set) var version: MediaVersion?
    public private(set) var part: MediaPart?
    public private(set) var engine: EngineChoice?
    /// How the current file plays: engine, Dolby Vision/HDR handling, audio mode, notes (stats overlay).
    public private(set) var plan: PlaybackPlan?
    /// Engines that failed to open the current part before `engine` did, and why, in order
    /// (stats overlay: a fallback must never be silent).
    public private(set) var engineFailures: [(engine: EngineChoice, error: PlaybackError)] = []
    public private(set) var audioStreams: [MediaStream] = []
    /// Only the subtitles the current engine can show (`SubtitlePolicy`).
    public private(set) var subtitleStreams: [MediaStream] = []
    public private(set) var selectedAudio: MediaStream?
    public private(set) var selectedSubtitle: MediaStream?
    /// Show a "Skip intro" / "Skip credits" button while set.
    public private(set) var skipMarker: Marker?
    /// Offer the next episode while set (from the final credits, or the last 30 s without markers).
    public private(set) var nextUp: MediaItem?
    /// With autoplay on: the playback position at which the next episode starts (the countdown's end).
    /// Counted in playback time, so pausing pauses the countdown.
    public private(set) var nextUpAutoplayAt: TimeInterval?
    /// The marker just jumped over by auto-skip, while its "Watch" undo is offered (about 5 s).
    public private(set) var autoSkipped: Marker?
    /// A subtitle the session chose itself (the preferred or forced one at the start, or the one
    /// carried over to a new stream) that couldn't be loaded. The player tells the user and calls
    /// `clearStartSubtitleFailure()`.
    public struct StartSubtitleFailure: @unchecked Sendable {
        public let stream: MediaStream
        public let error: Error
    }
    public private(set) var startSubtitleFailure: StartSubtitleFailure?
    public func clearStartSubtitleFailure() { startSubtitleFailure = nil }

    /// Why watch progress isn't being saved on the server (it refused us, or reports keep failing);
    /// nil while it is. Not observed: the player checks it on its regular tick.
    public var progressProblem: Error? { progress.problem }
    /// The player's state, position and length, kept current from its events (for the UI).
    public private(set) var state: PlayerState = .idle
    public private(set) var currentTime: TimeInterval = 0
    public private(set) var duration: TimeInterval?
    /// The chapters in the file itself, with the names its container gives them (the server often
    /// leaves them out). Kept while a conversion plays (it has none); empty until the file opens.
    public private(set) var fileChapters: [Chapter] = []
    /// Keep the picture black: a seek during the first opening is under way, and the frame the
    /// file opened on (the old start) isn't worth a glimpse. Until it lands.
    public private(set) var hidesPicture = false
    /// The subtitle text the app should draw now (engines with `drawsSubtitles == false`).
    public private(set) var subtitle: SubtitleText?
    /// How text subtitles look; given to the engine now and to every engine opened later.
    public var subtitleStyle: SubtitleStyle = .standard {
        didSet { if subtitleStyle != oldValue { player?.setSubtitleStyle(subtitleStyle) } }
    }
    /// The picture's size on screen in pixels, for engines that draw subtitles as pictures (libass);
    /// given to the engine now and to every engine opened later.
    public var subtitleCanvasSize: CGSize? {
        didSet { if let subtitleCanvasSize, subtitleCanvasSize != oldValue { player?.setSubtitleCanvasSize(subtitleCanvasSize) } }
    }
    /// Original (direct play) or the server's conversion the user or a step-down chose.
    public var quality: StreamQuality { switcher.quality }
    /// Offered after repeated stalls: switch to this lower quality (not in Auto, which switches itself).
    public var suggestedQuality: StreamQuality? { switcher.suggestedQuality }
    /// The server converts files. False once the backend says it doesn't (`MediaServerBackend.convertsVideo`)
    /// or it refuses a conversion: the original is then the only choice, so nothing is offered after
    /// stalls and Auto has nothing to switch to.
    public private(set) var serverConverts = true
    /// Auto quality is on: the session picks the stream (`quality` is what it picked).
    public var isAutoQuality: Bool { switcher.isAuto }
    /// A quality chosen by hand that is still opening or waiting for its switch point.
    public var switchingToQuality: StreamQuality? { switcher.switchingTo }
    /// The stream being prepared for a seamless switch: loaded paused at the switch point, its
    /// layer shown under the current one. Becomes `player` when playback reaches that point.
    public var standbyPlayer: (any PlayerAdapter)? { switcher.standbyPlayer }
    /// The player view, which cuts from the playing stream to the standby on a frame boundary
    /// (`DisplayCutter`); set by the app while the view is on screen.
    public weak var displayCutter: (any DisplayCutter)?
    /// The last seamless handover, for the stats overlay.
    public var lastQualityHandover: String? { switcher.lastHandover }
    #if os(tvOS)
    /// The TV mode to ask for (dynamic range, frame rate): the playing stream's, except that a
    /// conversion keeps the original's, so changing quality doesn't switch the TV (it goes black
    /// while it does). Nil: leave the display alone.
    public var displayCriteria: AVDisplayCriteria? {
        // The original opened on the plan its mode was asked for up front: the request already made
        // stays, so the TV isn't asked again (a repeat would hold the first play for a switch that
        // never comes). Another plan (an engine fallback) asks for its own.
        if transcode == nil, let held = displayHold.held, let expectedDisplay, plan?.display == expectedDisplay {
            return held
        }
        return displayHold.mode(playing: player?.displayCriteria, isConversion: transcode != nil)
    }

    /// The mode the app asked the TV for when the title was picked (`expectedDisplayMode`), before
    /// the session existed. Taken over by `start` when its plan agrees, so the same request carries on.
    public var preparedDisplayMode: ExpectedDisplayMode?

    /// The TV mode for a title worked out from its server details alone, with no file open and no
    /// session: the app asks for it the moment a title is picked, so the TV changes mode while the
    /// player connects and loads (as Plex and Infuse do). The same plan `start` makes, with
    /// default track choices (the picture's mode doesn't depend on them).
    public static func expectedDisplayMode(for detail: MediaItemDetail, version: MediaVersion? = nil,
                                           environment: PlaybackEnvironment) -> ExpectedDisplayMode? {
        guard let version = version ?? detail.item.media.first, let part = version.parts.first else { return nil }
        let plan = PlaybackPlanner.plan(MediaFacts(version: version, part: part), environment: environment,
                                        preferences: PlaybackPreferences(), choice: TrackSelection())
        guard let display = plan.display,
              let criteria = DisplayCriteriaRequest.original(plan, stream: part.streams.first { $0.kind == .video })
        else { return nil }
        return ExpectedDisplayMode(display: display, criteria: criteria)
    }
    #endif
    /// Picks the stream: by hand, after stalls, or by itself in Auto (`QualitySwitcher`).
    let switcher: QualitySwitcher
    /// Sets the output to the decoded track's sample rate (nil: leave the output alone).
    public var outputRate: (any OutputSampleRateControl)?
    /// Called whenever the user changes tracks or the subtitle offset.
    public var onTrackChoice: (@MainActor (TrackChoice) -> Void)?
    /// Called once when the next-up countdown ends (or the file ends) with autoplay on: the app
    /// plays `nextUp`.
    public var onAutoplayNext: (@MainActor (MediaItem) -> Void)?
    /// Awaited once a file is open, before it first plays: the app waits there for the TV to
    /// finish changing mode (`DisplaySwitchGate.settled` in AppCore), so the film doesn't start into a black screen.
    public var beforeFirstPlay: (@MainActor () async -> Void)?

    private let backend: any MediaServerBackend
    private let attempts: EngineAttempts
    private let environment: PlaybackEnvironment
    private var facts: MediaFacts?
    /// Engines that couldn't open the current part: later re-plans (track switches) leave them out.
    private var failedEngines: Set<EngineChoice> = []
    /// Bumped by every subtitle selection, so a slow one (a sidecar download) can't win over a newer one.
    private var subtitleRequest = 0
    private var plannerPreferences = PlaybackPreferences()
    private let now: @MainActor () -> TimeInterval
    private var playbackSessionID: String?
    private var eventTask: Task<Void, Never>?
    /// A player opening to take over from the playing one, and its events, held until it does (`holdEvents`).
    private var openingEvents: (player: any PlayerAdapter, events: StandbyEvents)?
    // Working state, updated on every time report (several a second). Not observed: views see
    // only what it decides, published on change (`skipMarker`, `nextUp`, `hidesPicture`...).
    // Observed, every tick redrew whatever read anything from them: the player screen, its
    // controls, an open Subtitles or Audio menu, 10 times a second.

    /// The skip and next-up prompts for the current file.
    @ObservationIgnored private var prompts = MarkerPrompts() {
        didSet {
            publish(\.skipMarker, prompts.skipMarker)
            publish(\.nextUp, prompts.nextUp)
            publish(\.nextUpAutoplayAt, prompts.nextUpAutoplayAt)
            publish(\.autoSkipped, prompts.autoSkipped)
        }
    }
    /// Seeks in flight, and where playing starts while the file opens.
    @ObservationIgnored private var seeks = SeekTracker() {
        didSet { publish(\.hidesPicture, seeks.hidesPicture) }
    }

    /// Sets an observed property only when the value changes: an observed write notifies every
    /// view that read it, even when it writes the same value.
    private func publish<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<PlaybackSession, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
    private let progress: ProgressReporter
    /// The server conversion playing now, to stop when it's replaced.
    private var transcode: PlaybackSource?
    /// The backend has been asked whether it converts (once per session).
    private var askedServerConverts = false
    #if os(tvOS)
    /// The original stream's TV mode, kept while a conversion plays (`DisplayModeHold`).
    private var displayHold = DisplayModeHold<AVDisplayCriteria>()
    /// The plan's display criteria the held mode was made from, when complete (a frame rate known
    /// if one is matched): while the opened original's plan agrees, the held request is kept.
    private var expectedDisplay: DisplayCriteria?
    #endif
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "PlaybackKit.Session")

    /// - Parameters:
    ///   - environment: the device's capabilities, display and audio route, for the planner.
    ///   - makePlayer: builds the engine the plan chose. Throwing `PlaybackError` moves on to the
    ///     plan's next engine.
    ///   - timelineInterval: progress reports while playing (the brief: every 10 s).
    public init(backend: any MediaServerBackend,
                environment: PlaybackEnvironment = .conservative(platform: .current),
                timelineInterval: TimeInterval = 10,
                now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                makePlayer: @escaping @MainActor (EngineChoice) throws -> any PlayerAdapter) {
        self.backend = backend
        self.environment = environment
        self.now = now
        attempts = EngineAttempts(makePlayer: makePlayer)
        progress = ProgressReporter(backend: backend, interval: timelineInterval, now: now)
        switcher = QualitySwitcher(now: now)
        switcher.host = self
    }

    /// The current file's picture width ÷ height: the video stream's size, else the version's, else
    /// the backend's (rounded) aspect ratio. nil for audio-only files or when nothing is known.
    public var videoAspectRatio: Double? {
        guard let version else { return nil }
        let video = part?.streams.first { $0.kind == .video }
        if let width = video?.width ?? version.width, let height = video?.height ?? version.height, width > 0, height > 0 {
            return Double(width) / Double(height)
        }
        return version.aspectRatio.flatMap { $0 > 0 ? $0 : nil }
    }

    /// Where to start: the saved position, unless it is in the first 5 s or the last 5 %
    /// (that's "start over" or "already finished").
    public static func resumePosition(for item: MediaItem) -> TimeInterval {
        guard let position = item.resumePosition, position >= 5 else { return 0 }
        if let duration = item.duration, duration > 0, position >= duration * 0.95 { return 0 }
        return position
    }

    // MARK: Starting

    /// Loads `detail` (from `MediaServerBackend.item`) and starts playing.
    /// - Parameters:
    ///   - version: defaults to the first version.
    ///   - startAt: defaults to `resumePosition(for:)`.
    ///   - next: the next episode, for the next-up prompt.
    public func start(_ detail: MediaItemDetail, version: MediaVersion? = nil, startAt: TimeInterval? = nil,
                      next: MediaItem? = nil, preferences: Preferences = Preferences()) async throws {
        stopObserving()
        guard let version = version ?? detail.item.media.first, let part = version.parts.first else {
            throw SessionError.noPlayableVersion
        }
        self.detail = detail
        self.version = version
        self.part = part
        prompts = MarkerPrompts(markers: detail.markers, next: next, autoSkip: preferences.autoSkip,
                                autoplayNext: preferences.autoplayNext)
        switcher.reset(auto: preferences.autoQuality)
        if let previous = swapTranscode(nil) { let backend = backend; Task { await backend.stopTranscode(previous) } }
        askServerConverts()

        audioStreams = part.streams.filter { $0.kind == .audio }
        failedEngines = []
        engineFailures = []
        let facts = MediaFacts(version: version, part: part)
        self.facts = facts
        plannerPreferences = PlaybackPreferences(audioLanguage: preferences.audioLanguage,
                                                 subtitleLanguage: preferences.subtitleLanguage,
                                                 subtitleMode: preferences.subtitleMode,
                                                 prefersSDH: preferences.prefersSDH,
                                                 prefersAudioDescription: preferences.prefersAudioDescription)
        var selection = Self.remembered(preferences, audio: audioStreams, subtitles: part.streams.filter { $0.kind == .subtitle })
        var plan = PlaybackPlanner.plan(facts, environment: environment, preferences: plannerPreferences, choice: selection)
        if case .stream = selection.subtitle, plan.subtitles.streamID == nil {
            // The remembered subtitle can't show on this engine: the automatic choice instead.
            selection.subtitle = .automatic
            plan = PlaybackPlanner.plan(facts, environment: environment, preferences: plannerPreferences, choice: selection)
        }
        #if os(tvOS)
        // The TV goes to the file's mode now, while the file opens, rather than once it plays (the
        // switch blacks the screen out for a moment). On a conversion it keeps that mode, so going
        // up to Original later doesn't switch it either.
        let videoStream = part.streams.first { $0.kind == .video }
        let prepared = preparedDisplayMode.flatMap { $0.display == plan.display ? $0.criteria : nil }
        displayHold.expect(original: prepared ?? DisplayCriteriaRequest.original(plan, stream: videoStream))
        // Without the frame rate (the server didn't say) the engine's own request, which knows it, wins.
        expectedDisplay = plan.display.flatMap { $0.frameRate != nil || !$0.matchesFrameRate ? $0 : nil }
        #endif
        fileChapters = []
        let position = startAt ?? Self.resumePosition(for: detail.item)
        // Shown while the file opens (not 0), and where a seek meanwhile goes (`playFromStart`).
        currentTime = position
        duration = detail.item.duration
        seeks.beginOpening(at: position)
        defer { seeks.endOpening(opened: player != nil) }
        if !preferences.startQuality.isOriginal {
            // Straight onto the stream the connection carries, with the tracks the plan picked.
            let audio = plan.audio.flatMap { audio in audioStreams.first { $0.id == audio.streamID } }
            let subtitle = plan.subtitles.streamID.flatMap { id in part.streams.first { $0.id == id } }
            do {
                try await openTranscoded(preferences.startQuality, at: position, audio: audio, subtitle: subtitle)
                switcher.started(on: preferences.startQuality)
                await playFromStart(opened: position)
                switcher.startTicking()
                return
            } catch {
                Self.logger.error("Couldn't start on \(preferences.startQuality.id, privacy: .public) kbps; playing the original: \(String(describing: error), privacy: .public)")
            }
        }
        try await open(plan, at: position, selection: selection, subtitleOffset: preferences.subtitleOffset)
        await playFromStart(opened: position)
        switcher.startTicking()
    }

    /// The remembered tracks found in this file; what isn't found is left to the preferences.
    static func remembered(_ preferences: Preferences, audio: [MediaStream], subtitles: [MediaStream]) -> TrackSelection {
        let audio = preferences.audioTrack?.match(in: audio)
        let subtitle = preferences.subtitleMode == .off ? nil : preferences.subtitleTrack?.match(in: subtitles)
        return TrackSelection(audio: audio?.id, subtitle: subtitle.map { .stream($0.id) } ?? .automatic)
    }

    /// Plays the file just opened at `position`, from where a seek during the opening went instead.
    private func playFromStart(opened position: TimeInterval) async {
        // First, while the picture is still: the TV finishing its mode change. A seek meanwhile is
        // taken below.
        await beforeFirstPlay?()
        // The output switching to the track's rate (asked for as the engine opened): starting
        // mid-switch is heard as a pop or a stutter.
        await outputRate?.settled()
        if let target = seeks.takeStart(), abs(target - position) > 0.5 {
            await seek(to: target)
        } else {
            seeks.showPicture()   // back where it opened: nothing to wait for
        }
        player?.play()
    }

    /// Opens the part in the plan's engine at `position` and applies the plan's tracks. If the
    /// engine can't open it, re-plans without that engine and tries the next one; the error is
    /// thrown only when no engine is left (or the failure is the network's, which every engine shares).
    /// - Parameter keepCurrent: the current player plays on until the new one is open (a quality
    ///   switch), so a failure leaves it playing; otherwise it stops first.
    private func open(_ plan: PlaybackPlan, at position: TimeInterval, selection: TrackSelection,
                      subtitleOffset: Double, keepCurrent: Bool = false) async throws {
        do {
            try await openEngine(plan, at: position, selection: selection, subtitleOffset: subtitleOffset, keepCurrent: keepCurrent)
        } catch {
            dropHeldEvents()
            // Nothing new opened: the output rate goes back to what the playing stream needs, or
            // to the system's own when nothing plays on.
            if keepCurrent, player != nil, let current = self.plan {
                matchOutputRate(current)
            } else {
                outputRate?.restore()
            }
            throw error
        }
    }

    private func openEngine(_ plan: PlaybackPlan, at position: TimeInterval, selection: TrackSelection,
                            subtitleOffset: Double, keepCurrent: Bool) async throws {
        guard let part, let facts else { throw SessionError.noPlayableVersion }
        if !keepCurrent { player?.stop() }
        let source: PlaybackSource
        do {
            source = try await backend.playbackSource(for: part)
        } catch let error as MediaError {
            throw SessionError.server(error)
        }
        try Task.checkCancellation()
        let sidecars = sidecars(for: part)

        let selection = selection
        let (player, opened) = try await attempts.open(
            EngineAttempts.Attempt(engine: plan.engine, plan: plan), startAt: position,
            source: { PlayerSource(source: source, sidecarSubtitles: sidecars, plan: $0.plan, videoAspectRatio: videoAspectRatio) },
            willLoad: { player, attempt in
                loadingPlayer = player
                if keepCurrent { holdEvents(of: player) }
                // Before the engine opens its audio output, so it starts at the right rate; again for
                // each fallback, whose plan may decode another way.
                if let plan = attempt.plan { matchOutputRate(plan) }
            },
            didFail: { _ in
                loadingPlayer = nil
                dropHeldEvents()
            },
            next: { attempt, error in
                // The plan for the next engine, without every engine that couldn't open it.
                failedEngines.insert(attempt.engine)
                engineFailures.append((attempt.engine, error))
                let remaining = plannerEnvironment
                let next = PlaybackPlanner.plan(facts, environment: remaining, preferences: plannerPreferences, choice: selection)
                guard error.allowsEngineFallback, !remaining.device.engines.isEmpty, !failedEngines.contains(next.engine) else {
                    return nil
                }
                Self.logger.error("""
                    \(attempt.engine.rawValue, privacy: .public) couldn't open the file (\(String(describing: error), privacy: .public)); \
                    trying \(next.engine.rawValue, privacy: .public)
                    """)
                return EngineAttempts.Attempt(engine: next.engine, plan: next)
            })
        guard let plan = opened.plan else { throw SessionError.noPlayableVersion }
        if keepCurrent {
            // The chosen audio before it is heard (`adopt` selects it again: no change then); the
            // engine opens on the file's default track, which may be another one.
            if let audio = plan.audio.flatMap({ audio in audioStreams.first { $0.id == audio.streamID } }) {
                selectAudioTrack(audio, on: player)
            }
            // Its picture stays under the playing one meanwhile, so the swap shows no gap.
            do {
                try await catchUp(player, with: self.player, openedAt: position)
            } catch {
                loadingPlayer = nil
                player.stop()
                throw error
            }
        }
        loadingPlayer = nil
        if keepCurrent {
            stopObserving()
            if let old = self.player { takeOver(from: old, by: player) }
        }
        playbackSessionID = source.playSessionID
        await adopt(player, plan: plan, part: part, subtitleOffset: subtitleOffset)
    }

    /// The environment for planning the current part: without the engines that couldn't open it.
    private var plannerEnvironment: PlaybackEnvironment {
        var remaining = environment
        remaining.device.engines.subtract(failedEngines)
        return remaining
    }

    /// A quality switch: `current` played on while `next` opened at `position`, so `next` is now
    /// behind it. Moves `next` a little ahead of `current`, waits (on `current`'s own clock) for
    /// `current` to reach that point, then starts `next` underneath it, muted, and gets it in step
    /// (`QualitySwitcher.getInStep`): the swap (`takeOver`) carries on from this moment, to the
    /// frame, rather than jumping back to when the switch began or freezing while `next` starts.
    /// Paused, `next` just moves to `current`'s position.
    private func catchUp(_ next: any PlayerAdapter, with current: (any PlayerAdapter)?,
                         openedAt position: TimeInterval) async throws {
        newStreamOpenedAt = .now
        guard let current, current !== next else {
            Self.logger.info("Quality switch: no playing stream to catch up with")
            return
        }
        Self.logger.info("Quality switch: opened at \(position, format: .fixed(precision: 2)) s; playing stream at \(current.preciseTime, format: .fixed(precision: 2)) s, \(String(describing: current.state), privacy: .public)")
        guard current.state == .playing else {
            if abs(current.preciseTime - next.currentTime) > 0.001 { await next.seek(to: current.preciseTime) }
            return
        }
        var target = next.currentTime
        if current.preciseTime > target - 0.25 {
            target = try await QualitySwitcher.meetAhead(next, of: current)
        }
        await next.prepareToPlay()
        try Task.checkCancellation()
        // The current stream holds back its read-ahead during a switch, so its buffer reaches the
        // target; if it stalls first, the swap happens then (a short jump). A clock that stops
        // moving while the engine still says it's playing (a frozen engine) would leave the switch
        // waiting forever, and every switch after it: past `frozenClockTimeout` the new stream goes
        // back to where it stopped (as for a stall) and takes over.
        var lastTime = current.preciseTime
        var lastMoved = ContinuousClock.now
        var frozen = false
        while current.state == .playing, case let remaining = target - current.preciseTime, remaining > 0.002 {
            try await Task.sleep(until: .now + .seconds(min(0.25, remaining)), tolerance: .zero)
            if current.preciseTime != lastTime {
                lastTime = current.preciseTime
                lastMoved = .now
            } else if ContinuousClock.now - lastMoved >= .seconds(Self.frozenClockTimeout) {
                frozen = true
                break
            }
        }
        if frozen {
            Self.logger.error("Quality switch: the playing stream's clock stopped at \(current.preciseTime, format: .fixed(precision: 2)) s; taking over there")
            if abs(current.preciseTime - next.currentTime) > 0.001 { await next.seek(to: current.preciseTime) }
            try Task.checkCancellation()
        } else if current.state == .playing {
            let step = await QualitySwitcher.getInStep(next, with: current) { !Task.isCancelled }
            try Task.checkCancellation()
            QualitySwitcher.logHandover(step.drift)
        } else if current.state == .paused {
            // Paused while waiting: the new stream waits paused where the old one stopped.
            if abs(current.preciseTime - next.currentTime) > 0.001 { await next.seek(to: current.preciseTime) }
        }
        Self.logger.info("Quality switch: swapping with the playing stream at \(current.preciseTime, format: .fixed(precision: 3)) s (\(String(describing: current.state), privacy: .public)), new stream at \(next.preciseTime, format: .fixed(precision: 3)) s")
    }

    /// How long the playing stream's clock may stand still during a switch before the new stream
    /// takes over anyway (`catchUp`).
    static let frozenClockTimeout: TimeInterval = 1

    /// `next` takes over from `old` after a reopen: sound in this instant, picture as soon as the
    /// view puts its layer on top. `old` plays on silent until then (`retire`): stopped now, its
    /// layer would go black over the new one for a frame.
    private func takeOver(from old: any PlayerAdapter, by next: any PlayerAdapter) {
        next.setHandoverMuted(false)
        _ = next.setCatchUpRate(1)
        retire(old, transcode: nil)
    }

    /// Makes `player` the session's player and applies the plan's tracks.
    private func adopt(_ player: any PlayerAdapter, plan: PlaybackPlan, part: MediaPart, subtitleOffset: Double) async {
        self.player = player
        self.plan = plan
        engine = plan.engine
        state = player.state
        currentTime = seeks.starting ?? player.currentTime   // a seek during the opening shows its target
        duration = player.duration
        if !player.chapters.isEmpty { fileChapters = player.chapters }
        subtitle = nil
        let offered = Set(plan.subtitles.offered)
        subtitleStreams = part.streams.filter { $0.kind == .subtitle && offered.contains($0.id) }
        let audio = plan.audio.flatMap { audio in audioStreams.first { $0.id == audio.streamID } }
        if let audio { selectAudioTrack(audio, on: player) }
        selectedAudio = audio
        player.setSubtitleOffset(subtitleOffset)
        player.setSubtitleStyle(subtitleStyle)
        if let subtitleCanvasSize { player.setSubtitleCanvasSize(subtitleCanvasSize) }
        let subtitle = plan.subtitles.streamID.flatMap { id in subtitleStreams.first { $0.id == id } }
        do {
            try await selectSubtitleTrack(subtitle, on: player)
        } catch is CancellationError {
        } catch {
            // Playback goes on without it; the player tells the user (with Try Again).
            Self.logger.error("The starting subtitle couldn't be loaded: \(String(describing: error), privacy: .public)")
            if let subtitle { startSubtitleFailure = StartSubtitleFailure(stream: subtitle, error: error) }
        }
        observe(player)
    }

    // MARK: Transport

    public func play() { player?.play() }
    public func pause() {
        switcher.paused()
        player?.pause()
    }

    /// The position shows `time` at once: the engine takes a moment to land, and until it does
    /// its time events are from before the seek (ignored, `isStale`). `.seeked` then sets where it
    /// actually landed.
    public func seek(to time: TimeInterval) async {
        guard let player else {
            // Still opening: it starts there instead. Until then, the engine's reports from the
            // opening (its seek to the old start) are stale.
            if seeks.seekWhileOpening(to: time, now: now()) { currentTime = time }
            return
        }
        switcher.seekRequested(to: time)
        seeks.seek(to: time, now: now())
        currentTime = time
        await player.seek(to: time)
    }

    /// Jumps past the marker currently offered.
    public func skip() async {
        guard let target = prompts.skip() else { return }
        await seek(to: target)
    }

    public func dismissNextUp() {
        prompts.dismissNextUp()
    }

    /// Goes back to the start of the marker auto-skip just jumped over; it plays this time.
    public func watchSkipped() async {
        guard let target = prompts.watchSkipped() else { return }
        await seek(to: target)
    }

    /// Releases the player, then reports the final position.
    ///
    /// Everything local stops before anything waits on the network: a switch or reopen under way
    /// (a subtitle burned into a new conversion, say) is cancelled and cleans up its own player,
    /// and the player stops, so a server that has stopped answering can't keep any of it going
    /// after Back.
    public func stop() async {
        // First: a session whose file never opened has no player, but may have set the rate.
        outputRate?.restore()
        dropHeldEvents()
        switcher.stop()
        guard let player else { return }
        stopObserving()
        let position = player.currentTime
        let length = player.duration
        let previous = swapTranscode(nil)   // before the player stops: it reads the TV mode
        player.stop()
        self.player = nil
        state = .idle
        subtitle = nil
        await report(.stopped, position: position, duration: length)
        if let previous { await backend.stopTranscode(previous) }
    }

    /// Decoded audio only: a bitstream (passthrough) goes to the receiver as it is, at its own rate,
    /// so the output gets its original rate back at once (it may still be at an earlier decoded
    /// track's rate).
    private func matchOutputRate(_ plan: PlaybackPlan) {
        guard let outputRate, let audio = plan.audio else { return }
        guard case .decode = audio.mode else {
            outputRate.restoreNow()
            return
        }
        // An unknown rate: the engine resamples to whatever the output is at.
        guard let rate = audioStreams.first(where: { $0.id == audio.streamID })?.samplingRate, rate > 0 else { return }
        outputRate.match(Double(rate))
    }

    // MARK: Quality

    /// Original, then the conversions below the file's bitrate (only the original when the server
    /// doesn't convert).
    public var qualityChoices: [StreamQuality] {
        serverConverts ? StreamQuality.choices(forFileBitrate: version?.bitrate) : [.original]
    }

    /// Asks the backend, in the background, whether it converts at all.
    private func askServerConverts() {
        guard !askedServerConverts else { return }
        askedServerConverts = true
        let backend = backend
        Task { [weak self] in
            guard await backend.convertsVideo() == false else { return }
            self?.serverCannotConvert()
        }
    }

    private func serverCannotConvert() {
        guard serverConverts else { return }
        Self.logger.info("The server doesn't convert files: offering the original only")
        serverConverts = false
        switcher.dismissSuggestion()
    }

    /// The server's conversion for `request`. A refusal that means the server doesn't convert at
    /// all (rather than this once) turns conversions off for the session.
    private func convertedSource(_ request: TranscodeRequest) async throws -> PlaybackSource {
        do {
            return try await backend.transcodedSource(request)
        } catch let error as MediaError {
            if Self.meansNoConversions(error) { serverCannotConvert() }
            throw error
        }
    }

    /// The backend can't convert, or this user isn't allowed to.
    static func meansNoConversions(_ error: MediaError) -> Bool {
        switch error {
        case .unsupported, .serverAccessDenied, .http(status: 403), .http(status: 501): true
        default: false
        }
    }

    var fileBitrate: Int? { version?.bitrate }

    /// Plays the current file at `quality` from the current position: the original file directly,
    /// or the server's conversion (in AVPlayer, else MPV). The chosen tracks carry over; a subtitle
    /// is burned into a conversion. A failure leaves the current stream playing. Auto turns off.
    public func selectQuality(_ quality: StreamQuality) async throws {
        try await switcher.select(quality)
    }

    /// Auto quality on (from the current stream) or off (staying on the current stream).
    public func setAutoQuality(_ on: Bool) {
        switcher.setAuto(on)
    }

    public func dismissQualitySuggestion() {
        switcher.dismissSuggestion()
    }

    /// Makes `source` the conversion playing (nil: none); returns the one it replaced, for the
    /// caller to stop on the server. Called before the playing stream stops, so its TV mode can be kept.
    private func swapTranscode(_ source: PlaybackSource?) -> PlaybackSource? {
        let previous = transcode
        #if os(tvOS)
        displayHold.streamWillChange(playing: player?.displayCriteria, fromConversion: previous != nil,
                                     toConversion: source != nil)
        #endif
        transcode = source
        return previous == source ? nil : previous
    }

    /// The server's conversion of the current part at `quality`, from `position`.
    private func transcodeRequest(_ quality: StreamQuality, at position: TimeInterval, audio: MediaStream?,
                                  subtitle: MediaStream?) throws -> TranscodeRequest {
        guard let detail, let version, let part,
              let versionIndex = detail.item.media.firstIndex(of: version),
              let partIndex = version.parts.firstIndex(of: part) else { throw SessionError.noPlayableVersion }
        return TranscodeRequest(item: detail.item.id, versionIndex: versionIndex, partIndex: partIndex, partID: part.id, quality: quality,
                                audioStreamID: audio?.id, subtitleStreamID: subtitle?.id, offset: position)
    }

    /// The current tracks, as a planner choice.
    private var currentSelection: TrackSelection {
        TrackSelection(audio: selectedAudio?.id, subtitle: selectedSubtitle.map { .stream($0.id) } ?? .off)
    }

    /// Opens the server's conversion of the current part at `quality` and makes it the player.
    /// The current stream keeps playing until it's open; on any failure (or cancellation) it plays
    /// on, reading ahead again, and the conversion is stopped on the server.
    private func openTranscoded(_ quality: StreamQuality, at position: TimeInterval, audio: MediaStream?,
                                subtitle: MediaStream?) async throws {
        guard let part else { throw SessionError.noPlayableVersion }
        let request = try transcodeRequest(quality, at: position, audio: audio, subtitle: subtitle)
        let previousPlayer = player
        // The playing stream's buffer covers the wait; its read-ahead would slow the conversion's start.
        previousPlayer?.holdReadAhead(true)
        var source: PlaybackSource?
        var candidate: (any PlayerAdapter)?
        let engine: EngineChoice
        do {
            let opened: PlaybackSource
            do {
                opened = try await convertedSource(request)
            } catch let error as MediaError {
                Self.logger.error("The server refused a conversion: \(String(describing: error), privacy: .public)")
                throw SessionError.server(error)
            }
            source = opened
            try Task.checkCancellation()
            // AVPlayer, then MPV, whatever the error (a conversion is HLS, which each reads its own way).
            var engines = [EngineChoice.avPlayer, .mpv].filter(environment.device.engines.contains)
            guard !engines.isEmpty else { throw SessionError.playback(.unsupported("no engine for a converted stream")) }
            let (player, attempt) = try await attempts.open(
                EngineAttempts.Attempt(engine: engines.removeFirst()), startAt: position,
                source: { _ in PlayerSource(source: opened, videoAspectRatio: videoAspectRatio, isServerConversion: true) },
                willLoad: { player, _ in
                    candidate = player
                    loadingPlayer = player
                    if previousPlayer != nil { holdEvents(of: player) }
                },
                didFail: { _ in
                    candidate = nil
                    loadingPlayer = nil
                    dropHeldEvents()
                },
                next: { _, error in
                    guard !error.isOpenTimeout else {
                        Self.logger.error("The server took too long to start the conversion: not trying another engine")
                        return nil
                    }
                    guard !engines.isEmpty else {
                        Self.logger.error("No engine could play the conversion: \(String(describing: error), privacy: .public)")
                        return nil
                    }
                    return EngineAttempts.Attempt(engine: engines.removeFirst())
                })
            candidate = player
            let openedIn = attempt.engine
            try Task.checkCancellation()
            if let candidate { try await catchUp(candidate, with: previousPlayer, openedAt: position) }
            engine = openedIn
        } catch {
            if let candidate, loadingPlayer === candidate { loadingPlayer = nil }
            dropHeldEvents()
            candidate?.stop()
            if self.player === previousPlayer { previousPlayer?.holdReadAhead(false) }
            if let source { await backend.stopTranscode(source) }
            throw error
        }
        guard let candidate, let source else { return }
        loadingPlayer = nil
        stopObserving()
        let previousTranscode = swapTranscode(source)   // first: the stopped player forgets its TV mode
        if let previousPlayer { takeOver(from: previousPlayer, by: candidate) }
        playbackSessionID = source.playSessionID
        self.player = candidate
        self.engine = engine
        plan = nil
        state = candidate.state
        currentTime = seeks.starting ?? candidate.currentTime   // a seek during the opening shows its target
        duration = candidate.duration ?? duration
        self.subtitle = nil
        // The server burns in any subtitle, and converts any audio track.
        subtitleStreams = part.streams.filter { $0.kind == .subtitle }
        selectedAudio = audio ?? selectedAudio
        selectedSubtitle = subtitle
        candidate.setSubtitleStyle(subtitleStyle)
        if let subtitleCanvasSize { candidate.setSubtitleCanvasSize(subtitleCanvasSize) }
        observe(candidate)
        if let previousTranscode { await backend.stopTranscode(previousTranscode) }
    }

    private func sidecars(for part: MediaPart) -> [SidecarSubtitle] {
        part.streams.compactMap { stream -> SidecarSubtitle? in
            guard stream.isExternal, let url = backend.subtitleURL(for: stream) else { return nil }
            return SidecarSubtitle(id: stream.id, url: url, format: stream.format ?? stream.codec ?? "",
                                   language: stream.languageTag ?? stream.languageCode, title: stream.displayTitle)
        }
    }

    /// The engine track for a backend subtitle stream: sidecars by ID, embedded ones by position
    /// among the offered embedded streams.
    static func trackID(for stream: MediaStream, offered: [MediaStream], on player: any PlayerAdapter) -> TrackID? {
        if stream.isExternal { return TrackID(rawValue: "sidecar-\(stream.id)") }
        let embedded = offered.filter { !$0.isExternal }
        let tracks = player.availableSubtitleTracks.filter { !$0.isExternal }
        return embedded.firstIndex(of: stream).flatMap { tracks.indices.contains($0) ? tracks[$0].id : nil }
    }

    // MARK: Tracks

    /// Switching to audio the current engine can't play (DTS while on AVPlayer) re-plans with that
    /// track and reopens the file in the engine the new plan picks, at the same position.
    public func selectAudio(_ stream: MediaStream) async throws {
        await switcher.settle()
        guard let player, let engine, let facts else { return }
        switcher.cancelPending()
        if !quality.isOriginal {
            try await reopenInPlace(audio: stream, subtitle: selectedSubtitle)
            rememberChoice()
            return
        }
        let selection = TrackSelection(audio: stream.id, subtitle: selectedSubtitle.map { .stream($0.id) } ?? .off)
        if PlaybackPlanner.engine(engine, plays: stream.id, in: facts) {
            // The same engine, so the plan for it alone: its audio part now describes this track.
            var current = environment
            current.device.engines = [engine]
            let newPlan = PlaybackPlanner.plan(facts, environment: current, preferences: plannerPreferences, choice: selection)
            // Before the audio restarts, so the new track starts at its own rate.
            matchOutputRate(newPlan)
            await outputRate?.settled()
            plan = newPlan
            selectAudioTrack(stream, on: player)
            selectedAudio = stream
        } else {
            Self.logger.info("Audio \(stream.codec ?? "?", privacy: .public) can't play in \(engine.rawValue, privacy: .public); reopening")
            let plan = PlaybackPlanner.plan(facts, environment: plannerEnvironment, preferences: plannerPreferences, choice: selection)
            try await open(plan, at: player.currentTime, selection: selection, subtitleOffset: player.subtitleOffset)
            await outputRate?.settled()
            self.player?.play()
        }
        rememberChoice()
    }

    /// nil turns subtitles off.
    public func selectSubtitle(_ stream: MediaStream?) async throws {
        await switcher.settle()
        guard let player else { return }
        switcher.cancelPending()
        if !quality.isOriginal {
            try await reopenInPlace(audio: selectedAudio, subtitle: stream)
            rememberChoice()
            return
        }
        try await selectSubtitleTrack(stream, on: player)
        rememberChoice()
    }

    /// A conversion with other tracks (burned in), right away and from right here, like a seek: the
    /// current stream pauses where it is and the spinner shows while the new one opens there, then
    /// it plays on (or stays paused). A seek meanwhile is where the new one starts. If it can't
    /// open, the current stream carries on from where it paused.
    private func reopenInPlace(audio: MediaStream?, subtitle: MediaStream?) async throws {
        try await restartHere { [self] position in
            try await switcher.run { [self] in
                try await openTranscoded(quality, at: position, audio: audio, subtitle: subtitle)
            }
        }
    }

    /// Restarts playback right here on a new stream (`open` opens it at the position given), like a
    /// seek: the current stream pauses where it is and stops reading ahead, the spinner shows
    /// while the new one opens, then it plays on (or stays paused). A seek meanwhile is where the
    /// new one starts. If it can't open, the current stream carries on from where it paused.
    private func restartHere(_ open: (TimeInterval) async throws -> Void) async throws {
        guard let current = player else { return }
        let wasPlaying = current.state == .playing || current.state == .buffering
        // Paused first, then read: the new stream starts on the very frame left on screen.
        current.pause()
        current.holdReadAhead(true)   // the new stream gets the bandwidth
        let position = current.currentTime
        seeks.beginReopening(at: position)
        defer { seeks.endReopening() }
        stopObserving()
        state = .loading
        do {
            try await open(position)
        } catch {
            if player === current {
                current.holdReadAhead(false)
                observe(current)
                state = current.state
                if wasPlaying { current.play() }
            }
            throw error
        }
        guard let opened = player else { return }
        if let target = seeks.reopening, abs(target - position) > 0.5 { await opened.seek(to: target) }
        if wasPlaying {
            state = .buffering   // the spinner carries on until it plays (its events take over)
            await outputRate?.settled()
            opened.play()
        }
    }

    public func setSubtitleOffset(_ seconds: Double) {
        player?.setSubtitleOffset(seconds)
        rememberChoice()
    }

    /// Positive values play audio later. Ignored by engines without support (`supportsAudioDelay`).
    public func setAudioDelay(_ seconds: Double) {
        player?.setAudioDelay(seconds)
    }

    private func selectAudioTrack(_ stream: MediaStream, on player: any PlayerAdapter) {
        guard let index = audioStreams.firstIndex(of: stream) else { return }
        let tracks = player.availableAudioTracks
        if tracks.indices.contains(index) { player.selectAudioTrack(tracks[index].id) }
    }

    private func selectSubtitleTrack(_ stream: MediaStream?, on player: any PlayerAdapter) async throws {
        subtitleRequest += 1
        let request = subtitleRequest
        guard let stream else {
            try await player.selectSubtitleTrack(nil)
            if request == subtitleRequest { selectedSubtitle = nil }
            return
        }
        guard let trackID = Self.trackID(for: stream, offered: subtitleStreams, on: player), player.availableSubtitleTracks.contains(where: { $0.id == trackID }) else {
            throw SessionError.playback(.cannotOpen("subtitle not available"))
        }
        do {
            try await player.selectSubtitleTrack(trackID)
        } catch {
            // The engine cleared the old subtitle before trying the new one: the menu shows what
            // is on screen (none), not the track that was showing before.
            if request == subtitleRequest, self.player === player, player.selectedSubtitleTrack == nil { selectedSubtitle = nil }
            if let error = error as? PlaybackError { throw SessionError.playback(error) }
            throw error
        }
        // A newer selection (or another engine) came while this one loaded: that one stands.
        guard request == subtitleRequest, self.player === player else { return }
        selectedSubtitle = stream
    }

    private func rememberChoice() {
        onTrackChoice?(TrackChoice(audioLanguage: selectedAudio.flatMap { $0.languageTag ?? $0.languageCode },
                                   subtitleLanguage: selectedSubtitle.flatMap { $0.languageTag ?? $0.languageCode },
                                   subtitlesOn: selectedSubtitle != nil, subtitleForced: selectedSubtitle?.forced ?? false,
                                   subtitleOffset: player?.subtitleOffset ?? 0,
                                   audio: selectedAudio.map(TrackHint.init), subtitle: selectedSubtitle.map(TrackHint.init)))
    }

    // MARK: Events

    private func observe(_ player: any PlayerAdapter) {
        eventTask?.cancel()
        // A new player's events have nothing to do with a seek on the old one; a seek made while
        // the file opened is this player's, though.
        seeks.playerChanged()
        // Opened to take over from a playing stream: its events have been read (and dropped)
        // since it was created; they count from here.
        if let held = openingEvents, held.player === player {
            openingEvents = nil
            held.events.isLive = true
            eventTask = held.events.task
            return
        }
        dropHeldEvents()
        let events = player.events
        eventTask = Task { [weak self] in
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                await self.handle(event)
            }
        }
    }

    /// Starts reading the events of `player`, opening to take over from the playing stream (a
    /// quality switch), and drops them until `observe` makes it the session's player. Replayed
    /// then, its backlog (`.loading`, the pauses and seeks of getting in step, each `.state`
    /// waiting on a progress report) would hold the spinner up over a stream that is playing,
    /// as `StandbyEvents` explains for the seamless switch.
    private func holdEvents(of player: any PlayerAdapter) {
        dropHeldEvents()
        let events = StandbyEvents()
        let stream = player.events
        events.task = Task { [weak self, events] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                if events.isLive { await self.handle(event) } else { events.dropped += 1 }
            }
        }
        openingEvents = (player, events)
    }

    /// Stops reading a player that won't take over after all.
    private func dropHeldEvents() {
        openingEvents?.events.task?.cancel()
        openingEvents = nil
    }

    private func stopObserving() {
        eventTask?.cancel()
        eventTask = nil
    }

    /// Reacts to one engine event. Internal so tests can drive it step by step.
    func handle(_ event: PlayerEvent) async {
        guard let player else { return }
        switch event {
        case let .time(time) where seeks.isStale(time, now: now()): return
        case let .seeked(time) where seeks.isStale(time, now: now()): return   // an earlier seek's landing
        case .seeked:
            seeks.landed()
        default: break
        }
        if case let .state(newState) = event { switcher.playerStateChanged(newState) }
        switch event {
        case let .state(newState): state = newState
        case let .time(time): currentTime = time
        case let .seeked(time): currentTime = time
        case let .duration(value): duration = value
        case let .subtitle(text): subtitle = text
        case .tracksChanged: break
        }
        switch event {
        case .state(.playing):
            await report(.playing, position: player.currentTime)
        case .state(.paused):
            await report(.paused, position: player.currentTime)
        case .state(.buffering):
            await report(.buffering, position: player.currentTime)
        case .state(.ended):
            await report(.stopped, position: player.duration ?? player.currentTime)
            await perform(prompts.ended())
        case let .time(time):
            switcher.timeChanged(time)
            await updatePrompts(at: time)
            if player.state == .playing, progress.isDue {
                await report(.playing, position: time)
            }
        case let .seeked(time):
            await updatePrompts(at: time, seeked: true)
            let state: PlaybackProgress.State = player.state == .playing ? .playing : .paused
            await report(state, position: time)
        default:
            break
        }
    }

    private func updatePrompts(at time: TimeInterval, seeked: Bool = false) async {
        await perform(prompts.update(at: time, duration: player?.duration ?? detail?.item.duration, seeked: seeked))
    }

    /// Carries out what the prompts ask for, in order.
    private func perform(_ actions: [MarkerPrompts.Action]) async {
        for action in actions {
            switch action {
            case let .autoplay(next): onAutoplayNext?(next)
            case let .seek(target): await seek(to: target)
            }
        }
    }

    private func report(_ state: PlaybackProgress.State, position: TimeInterval, duration: TimeInterval? = nil) async {
        // Extras aren't library items (Plex's online trailers have no metadata to update).
        guard let item = detail?.item, item.extraKind == nil else { return }
        await progress.report(state, item: item, position: position, duration: duration ?? player?.duration ?? item.duration ?? 0,
                              playSessionID: playbackSessionID)
    }
}

// MARK: Opening streams for the quality switcher

extension PlaybackSession: QualitySwitchHost {
    func reopen(at quality: StreamQuality, from position: TimeInterval) async throws -> TimeInterval {
        let old = player
        let started = ContinuousClock.now
        newStreamOpenedAt = nil
        try await openStream(quality, at: position)
        // Normally playing already (it got in step underneath the old one); a viewer who paused
        // stays paused.
        if old?.state != .paused, self.player?.state != .playing { self.player?.play() }
        return ((newStreamOpenedAt ?? .now) - started) / .seconds(1)
    }

    func restart(at quality: StreamQuality) async throws {
        try await restartHere { [self] position in try await openStream(quality, at: position) }
    }

    /// Opens the current file at `quality` from `position` with the current tracks and makes it
    /// the player, once in step with the playing one (`catchUp`; at once if that is paused).
    private func openStream(_ quality: StreamQuality, at position: TimeInterval) async throws {
        if quality.isOriginal {
            guard let facts, let player else { return }
            let selection = currentSelection
            let plan = PlaybackPlanner.plan(facts, environment: plannerEnvironment, preferences: plannerPreferences, choice: selection)
            try await open(plan, at: position, selection: selection, subtitleOffset: player.subtitleOffset, keepCurrent: true)
            if let previous = swapTranscode(nil) { await backend.stopTranscode(previous) }
        } else {
            try await openTranscoded(quality, at: position, audio: selectedAudio, subtitle: selectedSubtitle)
        }
    }

    func openStandby(_ quality: StreamQuality, at position: TimeInterval,
                     created: (any PlayerAdapter) -> Void) async throws -> StandbyStream {
        guard let part, let facts else { throw SessionError.noPlayableVersion }
        let audio = selectedAudio
        let subtitle = selectedSubtitle
        let offset = player?.subtitleOffset ?? 0
        var standby: (any PlayerAdapter)?
        var transcode: PlaybackSource?
        do {
            let source: PlaybackSource
            do {
                if quality.isOriginal {
                    source = try await backend.playbackSource(for: part)
                } else {
                    let request = try transcodeRequest(quality, at: position, audio: audio, subtitle: subtitle)
                    source = try await convertedSource(request)
                    transcode = source
                }
            } catch let error as MediaError {
                throw SessionError.server(error)
            }
            try Task.checkCancellation()
            // The engines to try, as the reopen does: the original by plan (the next engine's plan
            // when one can't open it), a conversion in AVPlayer, then MPV.
            var environment = plannerEnvironment
            var conversionEngines = [EngineChoice.avPlayer, .mpv].filter { environment.device.engines.contains($0) }
            let selection = currentSelection
            let preferences = plannerPreferences
            func nextAttempt() -> EngineAttempts.Attempt? {
                if quality.isOriginal {
                    guard !environment.device.engines.isEmpty else { return nil }
                    let plan = PlaybackPlanner.plan(facts, environment: environment, preferences: preferences, choice: selection)
                    return EngineAttempts.Attempt(engine: plan.engine, plan: plan)
                }
                return conversionEngines.isEmpty ? nil : EngineAttempts.Attempt(engine: conversionEngines.removeFirst())
            }
            guard let first = nextAttempt() else { throw SessionError.playback(.unsupported("no engine for this stream")) }
            let sidecars = quality.isOriginal ? sidecars(for: part) : []
            let (next, opened) = try await attempts.open(
                first, startAt: position,
                source: { PlayerSource(source: source, sidecarSubtitles: sidecars, plan: $0.plan, videoAspectRatio: videoAspectRatio,
                                       isServerConversion: transcode != nil) },
                willLoad: { player, _ in
                    standby = player
                    created(player)
                },
                didFail: { _ in standby = nil },
                next: { attempt, error in
                    environment.device.engines.remove(attempt.engine)
                    guard error.allowsEngineFallback, !(transcode != nil && error.isOpenTimeout),
                          let following = nextAttempt(), following.engine != attempt.engine else { return nil }
                    Self.logger.error("\(attempt.engine.rawValue, privacy: .public) couldn't open the new stream (\(String(describing: error), privacy: .public)); trying \(following.engine.rawValue, privacy: .public)")
                    return following
                })
            let plan = opened.plan
            try Task.checkCancellation()
            if let plan {
                // A conversion has its tracks burned in; the original gets the chosen ones.
                if let audio { selectAudioTrack(audio, on: next) }
                next.setSubtitleOffset(offset)
                let offered = part.streams.filter { $0.kind == .subtitle && plan.subtitles.offered.contains($0.id) }
                do {
                    try await next.selectSubtitleTrack(subtitle.flatMap { Self.trackID(for: $0, offered: offered, on: next) })
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // The new stream plays on without it; the player tells the user.
                    Self.logger.error("The subtitle couldn't be carried over: \(String(describing: error), privacy: .public)")
                    if let subtitle { startSubtitleFailure = StartSubtitleFailure(stream: subtitle, error: error) }
                }
            }
            next.setSubtitleStyle(subtitleStyle)
            if let subtitleCanvasSize { next.setSubtitleCanvasSize(subtitleCanvasSize) }
            // Loads ahead while it waits paused, so it takes over with buffer behind it
            // (`QualitySwitcher.handoverBuffer`); set to its own amount once it does.
            next.setForwardBuffer(QualitySwitcher.reactiveBuffer)
            let events = StandbyEvents()
            let stream = next.events
            events.task = Task { [weak self, events] in
                for await event in stream {
                    guard let self, !Task.isCancelled else { return }
                    if events.isLive { await self.handle(event) } else { events.dropped += 1 }
                }
            }
            return StandbyStream(quality: quality, player: next, plan: plan, transcode: transcode,
                                 playSessionID: source.playSessionID, events: events)
        } catch {
            standby?.stop()
            if let transcode { await backend.stopTranscode(transcode) }
            throw error
        }
    }

    func install(_ standby: StandbyStream, play: Bool) {
        guard let old = player else { return }
        let next = standby.player
        if play {
            // Normally playing already (the handover started it in step). Otherwise no wait to judge
            // its buffer: it has been loading ahead at this point.
            if next.state != .playing { next.playImmediately() }
        } else if next.state == .playing {
            next.pause()
        }
        // Sound moves over in the same instant; the picture as soon as the view puts the new layer
        // on top. The old stream plays on, silent, until then (stopped now, its layer would go
        // black on top of the new one for a frame).
        next.setHandoverMuted(false)
        _ = next.setCatchUpRate(1)
        retire(old, transcode: swapTranscode(standby.transcode))
        playbackSessionID = standby.playSessionID
        player = next
        engine = next.engine
        plan = standby.plan
        state = next.state
        currentTime = next.preciseTime
        // Its `.duration` event came while it was a standby, and was dropped with the backlog.
        if let length = next.duration { duration = length }
        if !next.chapters.isEmpty { fileChapters = next.chapters }
        subtitle = nil
        if let part {
            let offered = standby.plan.map { Set($0.subtitles.offered) }
            subtitleStreams = part.streams.filter { $0.kind == .subtitle && offered?.contains($0.id) != false }
        }
        // Its events from here on; the backlog has been dropped (`StandbyEvents`).
        eventTask?.cancel()
        seeks.playerChanged()
        standby.events.isLive = true
        eventTask = standby.events.task
    }

    /// How long a replaced stream plays on, muted, before it stops: past the view's next update,
    /// which takes its layer out.
    static let retireDelay: TimeInterval = 0.5

    /// Mutes `old` and stops it (and its conversion) once its layer is off screen.
    private func retire(_ old: any PlayerAdapter, transcode: PlaybackSource?) {
        old.setHandoverMuted(true)
        let backend = backend
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.retireDelay))
            old.stop()
            if let transcode { await backend.stopTranscode(transcode) }
        }
    }

    func discard(_ standby: StandbyStream) {
        standby.events.task?.cancel()
        standby.player.stop()
        if let transcode = standby.transcode {
            let backend = backend
            Task { await backend.stopTranscode(transcode) }
        }
    }
}
