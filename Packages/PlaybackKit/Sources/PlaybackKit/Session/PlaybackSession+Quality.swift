#if os(tvOS)
import AVFoundation
#endif
import Foundation
import MediaCore
import Observation
import os

// Choosing and opening the stream's quality: original or a server conversion.
extension PlaybackSession {
    /// Original, then the conversions below the file's bitrate (only the original when the server
    /// doesn't convert).
    public var qualityChoices: [StreamQuality] {
        serverConverts ? StreamQuality.choices(forFileBitrate: version?.bitrate) : [.original]
    }

    /// Asks the backend, in the background, whether it converts at all.
    func askServerConverts() {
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
    func convertedSource(_ request: TranscodeRequest) async throws -> PlaybackSource {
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
    func swapTranscode(_ source: PlaybackSource?) -> PlaybackSource? {
        let previous = transcode
        #if os(tvOS)
        displayHold.streamWillChange(playing: player?.displayCriteria, fromConversion: previous != nil,
                                     toConversion: source != nil)
        #endif
        transcode = source
        return previous == source ? nil : previous
    }

    /// The server's conversion of the current part at `quality`, from `position`.
    func transcodeRequest(_ quality: StreamQuality, at position: TimeInterval, audio: MediaStream?,
                                  subtitle: MediaStream?) throws -> TranscodeRequest {
        guard let detail, let version, let part,
              let versionIndex = detail.item.media.firstIndex(of: version),
              let partIndex = version.parts.firstIndex(of: part) else { throw SessionError.noPlayableVersion }
        return TranscodeRequest(item: detail.item.id, versionIndex: versionIndex, partIndex: partIndex, partID: part.id, quality: quality,
                                audioStreamID: audio?.id, subtitleStreamID: subtitle?.id, offset: position)
    }

    /// The current tracks, as a planner choice.
    var currentSelection: TrackSelection {
        TrackSelection(audio: selectedAudio?.id, subtitle: selectedSubtitle.map { .stream($0.id) } ?? .off)
    }

    /// Opens the server's conversion of the current part at `quality` and makes it the player.
    /// The current stream keeps playing until it's open; on any failure (or cancellation) it plays
    /// on, reading ahead again, and the conversion is stopped on the server.
    func openTranscoded(_ quality: StreamQuality, at position: TimeInterval, audio: MediaStream?,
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
        applySubtitleAppearance(to: candidate)
        observe(candidate)
        if let previousTranscode { await backend.stopTranscode(previousTranscode) }
    }

    func sidecars(for part: MediaPart) -> [SidecarSubtitle] {
        part.streams.compactMap { stream -> SidecarSubtitle? in
            guard stream.isExternal, let url = backend.subtitleURL(for: stream) else { return nil }
            return SidecarSubtitle(id: stream.id, url: url, format: stream.format ?? stream.codec ?? "",
                                   language: stream.languageID, title: stream.displayTitle)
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
}
