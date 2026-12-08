#if os(tvOS)
import AVFoundation
#endif
import Foundation
import MediaCore
import Observation
import os

// Audio and subtitle choices, and the offsets.
extension PlaybackSession {
    /// Switching to audio the current engine can't play (DTS while on AVPlayer) re-plans with that
    /// track and reopens the file in the engine the new plan picks, at the same position.
    public func selectAudio(_ stream: MediaStream) async throws {
        await switcher.settle()
        guard let player, let engine else { return }
        switcher.cancelPending()
        guard let file = directFile(for: quality) else {
            guard !isDirect(quality) else { return }
            try await reopenInPlace(audio: stream, subtitle: selectedSubtitle)
            rememberChoice()
            return
        }
        // The file playing: the original, or a downloaded copy with tracks of its own.
        let facts = file.facts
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
            try await open(plan, at: player.currentTime, selection: selection, subtitleOffset: player.subtitleOffset, file: file)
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
        if !isDirect(quality) {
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
    func restartHere(_ open: (TimeInterval) async throws -> Void) async throws {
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

    func selectAudioTrack(_ stream: MediaStream, on player: any PlayerAdapter) {
        guard let index = audioStreams.firstIndex(of: stream) else { return }
        let tracks = player.availableAudioTracks
        if tracks.indices.contains(index) { player.selectAudioTrack(tracks[index].id) }
    }

    func selectSubtitleTrack(_ stream: MediaStream?, on player: any PlayerAdapter) async throws {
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
        onTrackChoice?(TrackChoice(audioLanguage: selectedAudio?.languageID,
                                   subtitleLanguage: selectedSubtitle?.languageID,
                                   subtitlesOn: selectedSubtitle != nil, subtitleForced: selectedSubtitle?.forced ?? false,
                                   subtitleOffset: player?.subtitleOffset ?? 0,
                                   audio: selectedAudio.map(TrackHint.init), subtitle: selectedSubtitle.map(TrackHint.init)))
    }
}
