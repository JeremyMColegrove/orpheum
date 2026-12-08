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
    // MARK: State

    public internal(set) var player: (any PlayerAdapter)?
    /// The engine opening the file, before it becomes `player`: the view shows its video layer
    /// already, so the layer is in a window before the first frame arrives (a frame sent to a layer
    /// outside a window is never shown, and showing it later costs a seek).
    public internal(set) var loadingPlayer: (any PlayerAdapter)?
    /// When the stream a reopen opened was ready (`catchUp` starts), to time the opening.
    var newStreamOpenedAt: ContinuousClock.Instant?
    public private(set) var detail: MediaItemDetail?
    public private(set) var version: MediaVersion?
    public private(set) var part: MediaPart?
    /// The version's copy on this device, when it was downloaded: one step of `qualityChoices`,
    /// played from its file (`directFile(for:)`).
    public private(set) var localCopy: LocalCopy?
    public internal(set) var engine: EngineChoice?
    /// How the current file plays: engine, Dolby Vision/HDR handling, audio mode, notes (stats overlay).
    public internal(set) var plan: PlaybackPlan?
    /// Engines that failed to open the current part before `engine` did, and why, in order
    /// (stats overlay: a fallback must never be silent).
    public private(set) var engineFailures: [(engine: EngineChoice, error: PlaybackError)] = []
    public internal(set) var audioStreams: [MediaStream] = []
    /// Only the subtitles the current engine can show (`SubtitlePolicy`).
    public internal(set) var subtitleStreams: [MediaStream] = []
    public internal(set) var selectedAudio: MediaStream?
    public internal(set) var selectedSubtitle: MediaStream?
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
    public internal(set) var startSubtitleFailure: StartSubtitleFailure?
    public func clearStartSubtitleFailure() { startSubtitleFailure = nil }

    /// Why watch progress isn't being saved on the server (it refused us, or reports keep failing);
    /// nil while it is. Not observed: the player checks it on its regular tick.
    public var progressProblem: Error? { progress.problem }
    /// The player's state, position and length, kept current from its events (for the UI).
    public internal(set) var state: PlayerState = .idle
    public internal(set) var currentTime: TimeInterval = 0
    public internal(set) var duration: TimeInterval?
    /// The chapters in the file itself, with the names its container gives them (the server often
    /// leaves them out). Kept while a conversion plays (it has none); empty until the file opens.
    public internal(set) var fileChapters: [Chapter] = []
    /// Keep the picture black: a seek during the first opening is under way, and the frame the
    /// file opened on (the old start) isn't worth a glimpse. Until it lands.
    public private(set) var hidesPicture = false
    /// The subtitle text the app should draw now (engines with `drawsSubtitles == false`).
    public internal(set) var subtitle: SubtitleText?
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
    public internal(set) var serverConverts = true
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
    /// The connection to the server as last measured (bits per second), for Auto while a
    /// downloaded copy plays and measures nothing.
    public var lastMeasuredSpeed: (@MainActor () -> Double?)?

    let backend: any MediaServerBackend
    let attempts: EngineAttempts
    let environment: PlaybackEnvironment
    var facts: MediaFacts?
    /// Engines that couldn't open the current part: later re-plans (track switches) leave them out.
    private var failedEngines: Set<EngineChoice> = []
    /// Bumped by every subtitle selection, so a slow one (a sidecar download) can't win over a newer one.
    var subtitleRequest = 0
    var plannerPreferences = PlaybackPreferences()
    let now: @MainActor () -> TimeInterval
    var playbackSessionID: String?
    var eventTask: Task<Void, Never>?
    /// A player opening to take over from the playing one, and its events, held until it does (`holdEvents`).
    var openingEvents: (player: any PlayerAdapter, events: StandbyEvents)?
    // Working state, updated on every time report (several a second). Not observed: views see
    // only what it decides, published on change (`skipMarker`, `nextUp`, `hidesPicture`...).
    // Observed, every tick redrew whatever read anything from them: the player screen, its
    // controls, an open Subtitles or Audio menu, 10 times a second.

    /// The skip and next-up prompts for the current file.
    @ObservationIgnored var prompts = MarkerPrompts() {
        didSet {
            publish(\.skipMarker, prompts.skipMarker)
            publish(\.nextUp, prompts.nextUp)
            publish(\.nextUpAutoplayAt, prompts.nextUpAutoplayAt)
            publish(\.autoSkipped, prompts.autoSkipped)
        }
    }
    /// Seeks in flight, and where playing starts while the file opens.
    @ObservationIgnored var seeks = SeekTracker() {
        didSet { publish(\.hidesPicture, seeks.hidesPicture) }
    }

    /// Sets an observed property only when the value changes: an observed write notifies every
    /// view that read it, even when it writes the same value.
    private func publish<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<PlaybackSession, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
    let progress: ProgressReporter
    /// The server conversion playing now, to stop when it's replaced.
    var transcode: PlaybackSource?
    /// The backend has been asked whether it converts (once per session).
    var askedServerConverts = false
    #if os(tvOS)
    /// The original stream's TV mode, kept while a conversion plays (`DisplayModeHold`).
    var displayHold = DisplayModeHold<AVDisplayCriteria>()
    /// The plan's display criteria the held mode was made from, when complete (a frame rate known
    /// if one is matched): while the opened original's plan agrees, the held request is kept.
    private var expectedDisplay: DisplayCriteria?
    #endif
    static let logger = Logger(subsystem: AppLog.subsystem, category: "PlaybackKit.Session")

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
        localCopy = backend.localCopy(of: detail.item.id).flatMap { $0.originalPartID == part.id ? $0 : nil }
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
        if let file = downloadedFile(preferences.startQuality) {
            // The downloaded step: its own file, planned as it is, with the remembered tracks it has.
            let localSelection = Self.remembered(preferences, audio: file.part.streams.filter { $0.kind == .audio },
                                                 subtitles: file.part.streams.filter { $0.kind == .subtitle })
            let localPlan = PlaybackPlanner.plan(file.facts, environment: environment, preferences: plannerPreferences, choice: localSelection)
            do {
                try await open(localPlan, at: position, selection: localSelection, subtitleOffset: preferences.subtitleOffset, file: file)
                switcher.started(on: preferences.startQuality)
                await playFromStart(opened: position)
                switcher.startTicking()
                return
            } catch {
                Self.logger.error("Couldn't start on the downloaded copy; playing the original: \(String(describing: error), privacy: .public)")
            }
        } else if !preferences.startQuality.isOriginal {
            // Straight onto the stream the connection carries, with the tracks the plan picked.
            let audio = audioStream(for: plan)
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

    /// The server can be reached again, after a play that started without it on the downloaded copy:
    /// its own `detail` of the title replaces the saved one, so its steps are offered (and planned
    /// for, the original's bitrate included) while the copy plays on.
    public func serverReturned(_ detail: MediaItemDetail) {
        guard let copy = localCopy,
              let version = detail.item.media.first(where: { $0.parts.contains { $0.id == copy.originalPartID } }),
              let part = version.parts.first(where: { $0.id == copy.originalPartID }) else { return }
        self.detail = detail
        self.version = version
        self.part = part
        facts = MediaFacts(version: version, part: part)
        // Asked again: without the server, the answer was unknown.
        serverConverts = true
        askedServerConverts = false
        askServerConverts()
        Self.logger.info("The server is back: offering its qualities beside the downloaded copy")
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
    /// - Parameter file: the file to open (default: the server's original, `directFile(for: .original)`).
    func open(_ plan: PlaybackPlan, at position: TimeInterval, selection: TrackSelection,
                      subtitleOffset: Double, keepCurrent: Bool = false, file: DirectFile? = nil) async throws {
        do {
            guard let file = file ?? directFile(for: .original) else { throw SessionError.noPlayableVersion }
            try await openEngine(plan, at: position, selection: selection, subtitleOffset: subtitleOffset, keepCurrent: keepCurrent, file: file)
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
                            subtitleOffset: Double, keepCurrent: Bool, file: DirectFile) async throws {
        let part = file.part, facts = file.facts
        if !keepCurrent { player?.stop() }
        let source: PlaybackSource
        do {
            source = try await self.source(for: file)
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
            if let audio = audioStream(for: plan) {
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
    var plannerEnvironment: PlaybackEnvironment {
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
    func catchUp(_ next: any PlayerAdapter, with current: (any PlayerAdapter)?,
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
    func takeOver(from old: any PlayerAdapter, by next: any PlayerAdapter, retiring transcode: PlaybackSource? = nil) {
        next.setHandoverMuted(false)
        _ = next.setCatchUpRate(1)
        retire(old, transcode: transcode)
    }

    /// The audio stream the plan chose, among this version's.
    private func audioStream(for plan: PlaybackPlan) -> MediaStream? {
        plan.audio.flatMap { audio in audioStreams.first { $0.id == audio.streamID } }
    }

    /// The user's subtitle style, at the size the picture is drawn.
    func applySubtitleAppearance(to player: any PlayerAdapter) {
        player.setSubtitleStyle(subtitleStyle)
        if let subtitleCanvasSize { player.setSubtitleCanvasSize(subtitleCanvasSize) }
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
        // The tracks of the file playing: the original's, or a downloaded copy's own.
        audioStreams = part.streams.filter { $0.kind == .audio }
        subtitleStreams = part.streams.filter { $0.kind == .subtitle && offered.contains($0.id) }
        let audio = audioStream(for: plan)
        if let audio { selectAudioTrack(audio, on: player) }
        selectedAudio = audio
        player.setSubtitleOffset(subtitleOffset)
        applySubtitleAppearance(to: player)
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
    func matchOutputRate(_ plan: PlaybackPlan) {
        guard let outputRate, let audio = plan.audio else { return }
        guard case .decode = audio.mode else {
            outputRate.restoreNow()
            return
        }
        // An unknown rate: the engine resamples to whatever the output is at.
        guard let rate = audioStreams.first(where: { $0.id == audio.streamID })?.samplingRate, rate > 0 else { return }
        outputRate.match(Double(rate))
    }
}
