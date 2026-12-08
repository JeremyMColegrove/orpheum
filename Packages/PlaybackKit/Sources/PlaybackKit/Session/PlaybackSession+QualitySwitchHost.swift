#if os(tvOS)
import AVFoundation
#endif
import Foundation
import MediaCore
import Observation
import os

// Opening, installing and discarding streams for the quality switcher.
extension PlaybackSession: QualitySwitchHost {
    var networkEstimate: Double? { lastMeasuredSpeed?() }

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
        if let file = directFile(for: quality) {
            guard let player else { return }
            let selection = self.selection(for: file)
            let plan = PlaybackPlanner.plan(file.facts, environment: plannerEnvironment, preferences: plannerPreferences, choice: selection)
            try await open(plan, at: position, selection: selection, subtitleOffset: player.subtitleOffset, keepCurrent: true, file: file)
            if let previous = swapTranscode(nil) { await backend.stopTranscode(previous) }
        } else {
            try await openTranscoded(quality, at: position, audio: selectedAudio, subtitle: selectedSubtitle)
        }
    }

    func openStandby(_ quality: StreamQuality, at position: TimeInterval,
                     created: (any PlayerAdapter) -> Void) async throws -> StandbyStream {
        let direct = directFile(for: quality)
        guard let part = direct?.part ?? self.part, let facts = direct?.facts ?? self.facts else { throw SessionError.noPlayableVersion }
        let audio = selectedAudio
        let subtitle = selectedSubtitle
        let offset = player?.subtitleOffset ?? 0
        var standby: (any PlayerAdapter)?
        var transcode: PlaybackSource?
        do {
            let source: PlaybackSource
            do {
                if let direct {
                    source = try await self.source(for: direct)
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
            let selection = direct.map { self.selection(for: $0) } ?? currentSelection
            let preferences = plannerPreferences
            func nextAttempt() -> EngineAttempts.Attempt? {
                if direct != nil {
                    guard !environment.device.engines.isEmpty else { return nil }
                    let plan = PlaybackPlanner.plan(facts, environment: environment, preferences: preferences, choice: selection)
                    return EngineAttempts.Attempt(engine: plan.engine, plan: plan)
                }
                return conversionEngines.isEmpty ? nil : EngineAttempts.Attempt(engine: conversionEngines.removeFirst())
            }
            guard let first = nextAttempt() else { throw SessionError.playback(.unsupported("no engine for this stream")) }
            let sidecars = direct != nil ? sidecars(for: part) : []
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
                // Only a track this file has (a downloaded copy has its own).
                if let audio, part.streams.contains(where: { $0.id == audio.id }) { selectAudioTrack(audio, on: next) }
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
            applySubtitleAppearance(to: next)
            // Loads ahead while it waits paused, so it takes over with buffer behind it
            // (`QualitySwitcher.handoverBuffer`); set to its own amount once it does.
            next.setForwardBuffer(QualitySwitcher.reactiveBuffer)
            return StandbyStream(quality: quality, part: part, player: next, plan: plan, transcode: transcode,
                                 playSessionID: source.playSessionID, events: heldEvents(of: next))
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
        takeOver(from: old, by: next, retiring: swapTranscode(standby.transcode))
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
        // The new stream's tracks: a downloaded copy's own, else the original's (a conversion's).
        let part = standby.part
        let offered = standby.plan.map { Set($0.subtitles.offered) }
        audioStreams = part.streams.filter { $0.kind == .audio }
        subtitleStreams = part.streams.filter { $0.kind == .subtitle && offered?.contains($0.id) != false }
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
    func retire(_ old: any PlayerAdapter, transcode: PlaybackSource?) {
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
