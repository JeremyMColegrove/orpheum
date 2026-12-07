import AVFoundation
import CoreMedia
import Foundation
import MediaCore
import os

/// Music playback: gapless, lossless, any format FFmpeg reads. One audio renderer on one
/// clock (`AVSampleBufferRenderSynchronizer`); `MusicPipeline` lays the tracks end to end on it.
/// This side drives the clock (play, pause, buffering when the network falls behind), and watches
/// it cross from one track's segment into the next (`trackStarted`).
@MainActor
public final class MusicEngine: MusicOutput {
    public private(set) var state: PlayerState = .idle
    public private(set) var currentTrackID: String?
    public let events: AsyncStream<MusicEvent>

    private let renderer = AVSampleBufferAudioRenderer()
    private let playbackClock: PlaybackClock
    private(set) var pipeline: MusicPipeline!
    private let continuation: AsyncStream<MusicEvent>.Continuation
    private let sampleRate: (any OutputSampleRateControl)?
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "PlaybackKit.Music")

    private var wantsToPlay = false
    private var generation = 0
    /// The track loaded last and the one set after it, to start again on a seek.
    private var current: MusicTrack?
    private var next: MusicTrack?
    /// The segment of the current track, as last read.
    private var segment: MusicPipeline.Segment?
    /// Where the clock was put at the last load (the current track's position until it moves).
    private var loadedAt: TimeInterval = 0
    private var buffering = false
    private var tick: Task<Void, Never>?
    /// A next track that couldn't replace the old one in the renderer: cut over to it at this time.
    private var pendingCut: (at: TimeInterval, track: MusicTrack?)?
    /// The output is changing rate for the playing track: the clock waits (`switchOutputRate`).
    private var settlingRate = false
    /// The track rate the output was last set for.
    private var matchedRate: Int?
    /// Stops the clock where the next track's rate differs, so the output switches in silence.
    private var rateBoundary: (at: TimeInterval, observer: Any)?
    private var outputObservers: [NSObjectProtocol] = []
    /// When the audio was last re-sent because the output changed (one change can be reported twice).
    private var lastOutputRestart: ContinuousClock.Instant?

    /// Below this much audio ahead of the clock while the feed waits on the network, the clock
    /// waits too (buffering)… The renderer itself lets its queue run low between requests (it
    /// takes about 1.2 s and asks for more in bursts), so a low queue alone is no stall.
    static let underrun: TimeInterval = 0.12
    /// …until this much is fed again.
    static let resumeAhead: TimeInterval = 1.0

    /// - Parameters:
    ///   - muted: tests play without sound.
    ///   - sampleRate: sets the output to each track's rate (nil: leave it).
    public init(muted: Bool = false, sampleRate: (any OutputSampleRateControl)? = SystemOutputSampleRate.shared) {
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        self.sampleRate = sampleRate
        renderer.isMuted = muted
        let playbackClock = PlaybackClock(renderers: [renderer])
        self.playbackClock = playbackClock
        pipeline = MusicPipeline(renderer: renderer, clockTime: { playbackClock.time }) { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        // The output changed (headphones plugged in, another device): the renderer may have dropped
        // what it held, or gone quiet on the old device. Either way the audio is sent again.
        AudioOutputMonitor.start()
        outputObservers = [
            NotificationCenter.default.addObserver(forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
                                                   object: renderer, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.outputChanged("the renderer was flushed by the system") }
            },
            NotificationCenter.default.addObserver(forName: AudioOutputMonitor.didChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.outputChanged("the audio output changed") }
            },
        ]
    }

    isolated deinit {
        for observer in outputObservers { NotificationCenter.default.removeObserver(observer) }
        if let rateBoundary { playbackClock.removeObserver(rateBoundary.observer) }
        tick?.cancel()
    }

    // MARK: MusicOutput

    public var currentTime: TimeInterval {
        guard state != .idle else { return 0 }
        guard let segment, state != .loading else { return loadedAt }
        let now = clock
        guard now.isFinite else { return loadedAt }
        let local = now - segment.origin
        return max(0, segment.end.map { min(local, $0 - segment.origin) } ?? local)
    }

    public var volume: Float {
        get { renderer.volume }
        set { renderer.volume = newValue }
    }

    public var duration: TimeInterval? {
        segment?.duration ?? current?.duration
    }

    public var format: MusicFormat? { segment?.format }

    public func load(_ track: MusicTrack, startAt: TimeInterval, play: Bool) {
        // A new start: what followed the old track no longer does (the caller sets the next again).
        next = nil
        restart(track, at: startAt, play: play)
    }

    /// Starts `track` at `startAt`, keeping the next track (a seek).
    private func restart(_ track: MusicTrack, at startAt: TimeInterval, play: Bool) {
        wantsToPlay = play
        current = track
        currentTrackID = track.id
        segment = nil
        buffering = false
        pendingCut = nil
        settlingRate = false
        clearRateBoundary()
        loadedAt = max(0, startAt)
        playbackClock.hold(at: loadedAt)
        generation = pipeline.start(track, at: loadedAt, next: next)
        setState(.loading)
        startTicking()
        Task { await PlaybackAudioSession.activateForMusic() }
    }

    public func setNext(_ track: MusicTrack?) {
        next = track
        guard state != .idle, state != .ended else { return }
        switch pipeline.setNext(track, after: currentTrackID) {
        case .accepted:
            break
        case let .alreadyStarted(boundary):
            let generation = generation
            pipeline.replaceNext(track, from: boundary) { [weak self] flushed in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation, !flushed else { return }
                    // Too close to drop: switch at the boundary instead (rare: a queue change in
                    // the last moment of a track).
                    self.pendingCut = (boundary, track)
                }
            }
        }
    }

    public func play() {
        wantsToPlay = true
        switch state {
        case .paused:
            startClockOrWait(pipeline.snapshot())
            // A video may have set the audio session up for itself meanwhile.
            Task { await PlaybackAudioSession.activateForMusic() }
        case .ended:
            if let current { restart(current, at: 0, play: true) }
        default:
            break
        }
    }

    public func pause() {
        wantsToPlay = false
        switch state {
        case .playing, .buffering:
            playbackClock.hold(at: clock)
            buffering = false
            setState(.paused)
        default:
            break
        }
    }

    public func seek(to time: TimeInterval) {
        guard let current, state != .idle else { return }
        // The segment's track, which may be the next one since `current` was loaded.
        let playing = segmentTrack ?? current
        let target = duration.map { min(max(0, time), max(0, $0 - 0.05)) } ?? max(0, time)
        restart(playing, at: target, play: wantsToPlay)
    }

    public func stop() {
        tick?.cancel()
        tick = nil
        pipeline.stop()
        playbackClock.hold(at: 0)
        current = nil
        next = nil
        segment = nil
        currentTrackID = nil
        wantsToPlay = false
        pendingCut = nil
        settlingRate = false
        matchedRate = nil
        clearRateBoundary()
        sampleRate?.restore()
        setState(.idle)
    }

    // MARK: Clock

    private var clock: TimeInterval { playbackClock.time }

    private func startClock() {
        let now = clock.isFinite ? clock : loadedAt
        // Mid-switch the clock stays put: the switch starts it when the output is ready.
        if !settlingRate { playbackClock.run(at: now, rate: 1) }
        setState(.playing)
    }

    /// Sets the output to `rate` (the track's). If the device has to change rate, the clock waits
    /// until it has: audio sent during the switch comes out as a pop or a stutter.
    private func switchOutputRate(to rate: Int) {
        matchedRate = rate
        guard let sampleRate else { return }
        sampleRate.match(Double(rate))
        guard sampleRate.isSwitching else { return }
        if state == .playing { playbackClock.hold(at: clock) }
        settlingRate = true
        let generation = generation
        Task { [weak self] in
            await sampleRate.settled()
            guard let self, self.generation == generation, self.settlingRate else { return }
            self.settlingRate = false
            if self.state == .playing, self.wantsToPlay {
                self.playbackClock.run(at: self.clock.isFinite ? self.clock : self.loadedAt, rate: 1)
            }
        }
    }

    /// Where the fed audio moves on to a track at another rate, the clock stops right there
    /// (rather than up to a tick later), so the old track ends cleanly and the switch is silent.
    private func armRateBoundary(_ snapshot: MusicPipeline.Snapshot, now: TimeInterval) {
        guard sampleRate != nil, let matchedRate,
              let coming = snapshot.segments.first(where: { $0.start > now + 0.001 && $0.format.sampleRate != matchedRate }) else {
            return
        }
        guard rateBoundary?.at != coming.start else { return }
        clearRateBoundary()
        let generation = generation
        let at = coming.start
        let observer = playbackClock.observe(reaching: at) { [weak self] in
            guard let self, self.generation == generation, self.state == .playing else { return }
            self.switchOutputRate(to: coming.format.sampleRate)
        }
        rateBoundary = (at, observer)
    }

    private func clearRateBoundary() {
        guard let rateBoundary else { return }
        playbackClock.removeObserver(rateBoundary.observer)
        self.rateBoundary = nil
    }

    /// The output went elsewhere or dropped its audio: play on from here, fed again from scratch
    /// (and at the new device's rate). Twice within a moment is one change.
    private func outputChanged(_ reason: String) {
        guard current != nil, state != .idle, state != .ended else { return }
        let now = ContinuousClock.now
        if let last = lastOutputRestart, now - last < .seconds(1) { return }
        lastOutputRestart = now
        Self.logger.info("Re-sending the audio: \(reason, privacy: .public)")
        seek(to: currentTime)
    }

    /// Starts the clock if the download will stay ahead of it from here, else buffers until it
    /// will (`update`): a slow connection waits once, up front, instead of stopping every so often.
    private func startClockOrWait(_ snapshot: MusicPipeline.Snapshot) {
        if snapshot.waitingForNext || snapshot.downloadKeepsUp {
            startClock()
        } else {
            playbackClock.hold(at: clock.isFinite ? clock : loadedAt)
            buffering = true
            setState(.buffering)
        }
    }

    private func handle(_ event: MusicPipeline.Event) {
        switch event {
        case let .prerolled(generation):
            guard generation == self.generation, state == .loading else { return }
            let snapshot = pipeline.snapshot()
            if let first = snapshot.segments.first {
                adopt(first)
                // Before the clock starts (below), which then waits for the switch.
                switchOutputRate(to: first.format.sampleRate)
            }
            if snapshot.segments.isEmpty, snapshot.waitingForNext {
                // Nothing in the queue could be opened.
                return setState(.ended)
            }
            if wantsToPlay { startClockOrWait(snapshot) } else { setState(.paused) }
        case let .trackFailed(id, error, generation):
            guard generation == self.generation else { return }
            continuation.yield(.trackFailed(id: id, error))
        }
    }

    /// The current track is now `segment`'s.
    private func adopt(_ segment: MusicPipeline.Segment) {
        self.segment = segment
        guard currentTrackID != segment.trackID || current?.id != segment.trackID else { return }
        if next?.id == segment.trackID {
            current = next
            next = nil
        }
        currentTrackID = segment.trackID
        continuation.yield(.trackStarted(id: segment.trackID))
    }

    private var segmentTrack: MusicTrack? {
        guard let id = segment?.trackID else { return nil }
        return current?.id == id ? current : next?.id == id ? next : nil
    }

    private func startTicking() {
        guard tick == nil else { return }
        tick = Task { [weak self] in
            while !Task.isCancelled {
                self?.update()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// Ten times a second: which track the clock is in, running dry, the end.
    private func update() {
        guard state != .idle, state != .loading else { return }
        let snapshot = pipeline.snapshot()
        guard snapshot.generation == generation else { return }
        let now = clock
        guard now.isFinite else { return }

        if let cut = pendingCut, now >= cut.at - 0.02 {
            pendingCut = nil
            if let track = cut.track {
                load(track, startAt: 0, play: wantsToPlay)
                continuation.yield(.trackStarted(id: track.id))
                return
            }
            return finish()
        }
        if let playing = snapshot.segments.last(where: { $0.start <= now + 0.001 }) {
            if playing.trackID != segment?.trackID || playing.origin != segment?.origin {
                if playing.trackID != segment?.trackID { segment = nil }
                adopt(playing)
                // Normally done already, at the boundary (`armRateBoundary`).
                if playing.format.sampleRate != matchedRate { switchOutputRate(to: playing.format.sampleRate) }
            } else {
                segment = playing   // its end may have become known
            }
        }

        if state == .playing { armRateBoundary(snapshot, now: now) }

        let ahead = snapshot.fedEnd - now
        switch state {
        case .playing:
            if snapshot.waitingForNext, ahead <= 0.005 {
                finish()
            } else if !snapshot.waitingForNext, snapshot.reading, ahead < Self.underrun {
                playbackClock.hold(at: clock)
                buffering = true
                setState(.buffering)
            }
        case .buffering:
            // Back to playing once enough is fed and the download will stay ahead of it.
            if snapshot.waitingForNext || (snapshot.downloadKeepsUp && (!snapshot.reading || ahead >= Self.resumeAhead)) {
                buffering = false
                if wantsToPlay { startClock() } else { setState(.paused) }
            }
        default:
            break
        }
    }

    private func finish() {
        playbackClock.hold(at: clock)
        wantsToPlay = false
        sampleRate?.restore()
        setState(.ended)
    }

    private func setState(_ new: PlayerState) {
        guard new != state else { return }
        state = new
        continuation.yield(.state(new))
    }
}
