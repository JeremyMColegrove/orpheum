import AVFoundation
import CoreMedia
import Foundation
import MediaCore
import os

/// The native engine behind `PlayerAdapter`: FFmpeg reads any container (MKV, MP4…), Apple's
/// renderers decode and present the picture (VideoToolbox, the system's HDR and Dolby Vision path)
/// and play the sound, on one clock (`PlaybackClock`). docs/native-engine-plan.md.
///
/// This class only translates `PlayerAdapter` calls and reports events. The parts:
/// - `PlaybackCore`: the transport state, the clock and the buffering rules (the brain).
/// - `NativePipeline`: demuxing and feeding the renderers, below the main actor.
/// - `NativeTracks`, `SubtitleController`: what can be selected, and the subtitle to draw now.
/// - `PlaybackTracer`: the Debug playback trace (`engineLog`).
///
/// Built so far: H.264/HEVC/AV1 video with Dolby Vision profiles 5 and 8 as-is; AC3/EAC3 handed to
/// the system compressed (bitstreamed to a receiver, Atmos intact) and other audio decoded to PCM
/// with its channel layout; audio track switches and delay changes without interrupting the video;
/// embedded text subtitles and SRT/WebVTT sidecars drawn by the app (`currentSubtitle`); profile 7
/// converted to 8.1; bitmap (PGS/VobSub) and libass-styled subtitles. What a build has is listed in
/// `NativeFeature.built`: plans don't ask for anything else, and a plan that does gets `.unsupported`.
///
/// The video side recovers by itself where it can (`recoverVideo`): a lost or rebuilt decoder
/// session, a failed renderer, or a renderer that needs a flush (backgrounding, an HDMI mode switch)
/// re-seeks where it is, a few times at most before playback fails.
@MainActor
public final class NativeEngine: PlayerAdapter {
    public let engine = EngineChoice.native
    public let events: AsyncStream<PlayerEvent>
    private let continuation: AsyncStream<PlayerEvent>.Continuation

    /// For the player view. Add it to the view hierarchy before `load`, or call `redisplay()` once
    /// it is in a window: frames enqueued outside a window are never displayed.
    public let displayLayer = AVSampleBufferDisplayLayer()
    let audioRenderer = AVSampleBufferAudioRenderer()
    private let clock: PlaybackClock
    private var core: PlaybackCore!
    private var subtitles: SubtitleController!
    private var tracer: PlaybackTracer!
    private var tracks = NativeTracks()
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "PlaybackKit.Native")

    public var state: PlayerState { core.state }
    public var currentTime: TimeInterval { core.currentTime }
    public var duration: TimeInterval? { core.duration }
    public var availableAudioTracks: [Track] { tracks.audio }
    public var availableSubtitleTracks: [Track] { tracks.subtitles }
    public private(set) var selectedAudioTrack: TrackID?
    public var selectedSubtitleTrack: TrackID? { subtitles.selected }
    public var subtitleOffset: Double { subtitles.offset }
    public private(set) var audioDelay: Double = 0
    public var currentSubtitle: SubtitleText? { subtitles.current }
    public let drawsSubtitles = false
    public let supportsAudioDelay = true
    /// What the file turned out to be (for the stats overlay and the confirmed plan).
    public private(set) var openInfo: OpenInfo?
    public private(set) var chapters: [Chapter] = []
    #if os(tvOS)
    public private(set) var displayCriteria: AVDisplayCriteria?
    #endif
    /// Codecs handed to the system compressed for this file (the plan's `compressedAudio`).
    private var compressedCodecs: Set<String> = []
    /// The selected audio goes to the system compressed (passthrough where the output takes it).
    public var audioIsCompressed: Bool {
        tracks.codec(ofAudio: selectedAudioTrack).map(compressedCodecs.contains) ?? false
    }

    public struct OpenInfo: Sendable, Equatable {
        public let videoCodec: String?
        public let isDolbyVision: Bool
        /// Profile 7 shown as 8.1 (enhancement layer dropped, RPUs converted).
        public let convertsProfile7: Bool
        /// Why the plan's Dolby Vision plays as its HDR10 base layer instead; nil: it doesn't.
        public var dolbyVisionLoss: String? = nil
    }

    private var pipeline: NativePipeline?
    private var tickTask: Task<Void, Never>?
    private var openWaiter: ResumeOnce<NativePipeline.OpenInfo>?
    private var lastReportedTime: TimeInterval = -1
    /// Bumped by every `stop` (so every `load`): events from an earlier pipeline are dropped.
    private var loadID = 0
    /// `videoLayerDidMoveToWindow` was called: frames sent from now on are shown.
    private var layerInWindow = false
    /// Frames went to the renderer before the layer was in a window: showing the picture needs a re-seek.
    private var framesSentOutsideWindow = false
    /// The system's "audio renderer flushed" notification: the sound is re-sent from there.
    private var audioFlushObserver: NSObjectProtocol?
    /// Bumped by every system flush, so only the latest one's check falls back to a re-seek.
    private var audioFlushID = 0
    /// One frame of the picture the renderer shows (the output rate, after any frame stage).
    public private(set) var frameDuration: TimeInterval?
    private var videoFlushObserver: NSObjectProtocol?
    /// The sound went to another output (`AudioOutputMonitor`).
    private var outputObserver: NSObjectProtocol?
    /// When the video side recovered recently (`recoverVideo`): too many and playback fails.
    private var recoveries: [ContinuousClock.Instant] = []
    static let maxRecoveries = 3
    static let recoveryWindow: Duration = .seconds(30)
    public var engineLog: [String] { tracer.lines }

    /// ASS/SSA is styled by libass (pictures in `SubtitleText.images`); off where the app draws
    /// only text, and ASS then shows as plain text.
    private let styledASS: Bool

    /// - Parameters:
    ///   - muted: tests play without sound.
    ///   - styledASS: render ASS/SSA with libass (the app must draw subtitle pictures).
    public init(muted: Bool = false, session: URLSession = .shared, styledASS: Bool = true) {
        self.styledASS = styledASS
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
        audioRenderer.isMuted = muted
        clock = PlaybackClock(renderers: [displayLayer.sampleBufferRenderer, audioRenderer])
        displayLayer.videoGravity = .resizeAspect
        let continuation = continuation
        tracer = PlaybackTracer { [weak self] in self?.currentTime ?? 0 }
        core = PlaybackCore(clock: clock,
                            onState: { continuation.yield(.state($0)) },
                            log: { [weak self] time, message in self?.tracer.log(at: time, message) })
        subtitles = SubtitleController(session: session, styledASS: styledASS, time: { [weak self] in self?.currentTime ?? 0 },
                                       onChange: { continuation.yield(.subtitle($0)) })
        tracer.observe(audio: audioRenderer, video: displayLayer.sampleBufferRenderer, clock: clock)
        audioFlushObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: audioRenderer, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.audioWasFlushed() }
        }
        AudioOutputMonitor.start()
        outputObserver = NotificationCenter.default.addObserver(forName: AudioOutputMonitor.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.audioWasFlushed(reason: "audio output changed") }
        }
        videoFlushObserver = NotificationCenter.default.addObserver(
            forName: AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification,
            object: displayLayer.sampleBufferRenderer, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.displayLayer.sampleBufferRenderer.requiresFlushToResumeDecoding else { return }
                self.recoverVideo("the video renderer needs a flush to resume decoding")
            }
        }
    }

    isolated deinit {
        if let audioFlushObserver { NotificationCenter.default.removeObserver(audioFlushObserver) }
        if let videoFlushObserver { NotificationCenter.default.removeObserver(videoFlushObserver) }
        if let outputObserver { NotificationCenter.default.removeObserver(outputObserver) }
        tickTask?.cancel()
        pipeline?.stop()
        continuation.finish()
    }

    // MARK: Loading

    public func load(_ source: PlayerSource, startAt: TimeInterval) async throws {
        stop()
        core.beginLoading()
        let load = loadID
        await PlaybackAudioSession.activate()
        guard loadID == load else { throw CancellationError() }   // replaced while loading: not an engine failure
        compressedCodecs = Set((source.plan?.compressedAudio ?? [.ac3, .eac3]).map(\.rawValue))
        tracer.reset()
        let pipeline = NativePipeline(videoRenderer: displayLayer.sampleBufferRenderer, audioRenderer: audioRenderer,
                                      plan: source.plan, clock: clock.reader,
                                      cacheURL: source.source.url, headers: source.source.headers,
                                      styledASS: styledASS) { [weak self] event in
            Task { @MainActor in
                guard let self, self.loadID == load else { return }
                self.handle(event)
            }
        }
        core.attach(pipeline)
        self.pipeline = pipeline
        subtitles.pipeline = pipeline
        let info: NativePipeline.OpenInfo
        do {
            info = try await ResumeOnce<NativePipeline.OpenInfo>.wait(timeout: Timeouts.load(for: source) + .seconds(5),
                                                                       timeoutError: .openTimedOut) { once in
                openWaiter = once
                pipeline.start(url: source.source.url, headers: source.source.headers) { info in NativeTracks.defaultAudio(info) }
            }
        } catch {
            openWaiter = nil
            guard self.pipeline === pipeline else { throw CancellationError() }   // replaced while loading: not an engine failure
            // Timed out (or failed): the demux thread may still be opening; don't let it go on
            // reading and feeding the renderers of an engine that reported failure.
            pipeline.stop()
            self.pipeline = nil
            subtitles.pipeline = nil
            core.detach()
            loadID += 1
            // Closed or replaced while opening: not the file's fault, and no failure to report.
            if error is CancellationError { throw error }
            throw fail(error as? PlaybackError ?? .cannotOpen(error.localizedDescription))
        }
        openWaiter = nil
        guard self.pipeline === pipeline else { throw CancellationError() }   // replaced while loading: not an engine failure

        core.duration = info.duration
        chapters = info.chapters
        if let duration = info.duration { continuation.yield(.duration(duration)) }
        openInfo = OpenInfo(videoCodec: info.videoCodec, isDolbyVision: info.isDolbyVision, convertsProfile7: info.convertsProfile7,
                            dolbyVisionLoss: info.dolbyVisionLoss)
        #if os(tvOS)
        // The frame rate the picture steps give out (an interpolator raises it): what the TV shows.
        displayCriteria = DisplayCriteriaRequest.make(source.plan?.display, format: info.videoFormat?.description,
                                                      frameRate: info.output?.frameRate ?? info.frameRate)
        #endif
        subtitles.videoSize = info.videoFormat.map { format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.description)
            return CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
        }
        frameDuration = (info.output?.frameRate ?? info.frameRate).flatMap { $0 > 0 ? 1 / $0 : nil }
        tracks = NativeTracks(info, sidecars: source.sidecarSubtitles)
        selectedAudioTrack = tracks.audioTrack(forStream: NativeTracks.defaultAudio(info))
        continuation.yield(.tracksChanged)
        tracer.opened(info, audioCodec: tracks.codec(ofAudio: selectedAudioTrack), compressed: audioIsCompressed)
        startTicking()
        await reposition(SeekRequest(target: startAt, reason: .opening))
        // The layer reached its window while the first frame was on its way: send it again.
        if layerInWindow, framesSentOutsideWindow, self.pipeline === pipeline {
            framesSentOutsideWindow = false
            tracer.log("video layer reached its window during loading: re-sending the picture")
            await reposition(SeekRequest(target: startAt, reason: .redisplay))
        }
        guard self.pipeline === pipeline else { throw CancellationError() }   // replaced while loading: not an engine failure
        if case .failed(let error) = state { throw error }
        core.loaded()
    }

    private func handle(_ event: NativePipeline.Event) {
        switch event {
        case let .opened(info):
            openWaiter?.resume(returning: info)
        case let .openFailed(error):
            openWaiter?.resume(throwing: error)
        case let .prerolled(generation):
            core.prerolled(generation)
        case let .failed(error):
            guard pipeline != nil else { return }
            fail(error)
        case .videoLost:
            recoverVideo("the video decoder session was lost")
        }
    }

    @discardableResult
    private func fail(_ error: PlaybackError) -> PlaybackError {
        Self.logger.error("Playback failed: \(String(describing: error), privacy: .public)")
        return core.fail(error)
    }

    // MARK: Transport

    public func play() {
        guard pipeline != nil else { return }
        if state == .ended {
            Task {
                await seek(SeekRequest(target: 0, reason: .restart))
                play()
            }
            return
        }
        core.play()
    }

    public var preciseTime: TimeInterval { core.preciseTime }

    public func play(atHostTime hostTime: TimeInterval) -> Bool {
        guard pipeline != nil, state != .ended else { return false }
        return core.play(atHostTime: hostTime)
    }

    public func mediaTime(atHostTime hostTime: TimeInterval) -> TimeInterval? {
        guard pipeline != nil, state != .loading else { return nil }
        return clock.time(atHostTime: hostTime)
    }

    public func setHandoverMuted(_ muted: Bool) {
        audioRenderer.volume = muted ? 0 : 1
    }

    /// Not with compressed audio: passthrough can't play at another rate.
    public func setCatchUpRate(_ rate: Double) -> Bool {
        core.setCatchUpRate(rate, allowed: !audioIsCompressed)
    }

    public func pause() {
        core.pause()
    }

    public func seek(to time: TimeInterval) async {
        await seek(SeekRequest(target: time, reason: .user))
    }

    private func seek(_ request: SeekRequest) async {
        guard pipeline != nil else { return }
        await reposition(request)
        continuation.yield(.seeked(currentTime))
    }

    /// Every move of the position: the core seeks, then the subtitle there is shown.
    private func reposition(_ request: SeekRequest) async {
        guard pipeline != nil else { return }
        if !layerInWindow { framesSentOutsideWindow = true }
        await core.seek(request)
        subtitles.update()
    }

    /// Re-sends the picture from the current position. Call it when `displayLayer` moves into a
    /// window (or another one): frames handed over while it was outside a window are never shown.
    public var videoLayer: CALayer? { displayLayer }

    /// Re-sends the picture only when frames went out before the layer was in a window. A re-seek
    /// throws away the buffer (re-read over the network), so it's skipped when nothing was missed.
    public func videoLayerDidMoveToWindow() async {
        layerInWindow = true
        guard framesSentOutsideWindow else { return }
        guard state != .loading else { return }   // `load` re-shows the picture when it finishes.
        framesSentOutsideWindow = false
        tracer.log("video layer moved to a window: re-sending the picture")
        await redisplay()
    }

    public func redisplay() async {
        guard pipeline != nil else { return }
        await reposition(SeekRequest(target: currentTime, reason: .redisplay))
    }

    /// The system threw away the audio queued in the renderer, because the output changed (the
    /// HDMI audio format, e.g. when a conversion playing Dolby bitstream hands over to this stream,
    /// or the TV changing mode). The renderer stays silent until it gets audio again, and what was
    /// sent has left the pipeline, so the audio alone is read again from a little ahead
    /// (`restartAudio`, as a track change does): the picture and the clock carry on untouched. A
    /// full re-seek (`reposition`) froze the picture and showed the spinner at every switch up to
    /// the original; it is kept only for when the restarted audio doesn't arrive.
    ///
    /// Also when the output device changes (headphones plugged in): the renderer may stay silent
    /// on the new device until it is flushed and fed again, which this does.
    private func audioWasFlushed(reason: String = "audio renderer flushed by the system") {
        guard let pipeline, state != .idle, state != .loading else { return }
        audioFlushID += 1
        let flush = audioFlushID
        guard selectedAudioTrack != nil else { return }
        tracer.log("\(reason): restarting the audio alone")
        pipeline.restartAudio(tracks.audioStream(selectedAudioTrack), delay: audioDelay, at: audioRestartTime)
        Task { [weak self] in
            try? await Task.sleep(for: Self.audioRestartCheck)
            guard let self, self.audioFlushID == flush, self.pipeline === pipeline, self.state == .playing,
                  !self.audioRenderer.hasSufficientMediaDataForReliablePlaybackStart else { return }
            self.tracer.log("audio didn't come back after the flush: re-sending from here")
            await self.reposition(SeekRequest(target: self.currentTime, reason: .outputChanged))
        }
    }

    /// How long restarted audio has to reach the renderer before the engine re-seeks instead.
    static let audioRestartCheck: Duration = .seconds(1)

    /// The video side was lost (decoder session, failed renderer, renderer needing a flush): re-seek
    /// where it is, which flushes the renderer and restarts decoding from the keyframe before here.
    /// More than `maxRecoveries` within `recoveryWindow` fails playback instead (it isn't recovering).
    private func recoverVideo(_ reason: String) {
        guard pipeline != nil, state != .idle, !core.hasFailed else { return }
        let now = ContinuousClock.now
        recoveries.removeAll { now - $0 > Self.recoveryWindow }
        guard recoveries.count < Self.maxRecoveries else {
            fail(.engine("\(reason), and recovering didn't help"))
            return
        }
        recoveries.append(now)
        tracer.log("VIDEO RECOVERY: \(reason); re-sending from here")
        Task { await reposition(SeekRequest(target: currentTime, reason: .recover)) }
    }

    public func stop() {
        loadID += 1
        recoveries = []
        chapters = []
        #if os(tvOS)
        displayCriteria = nil
        #endif
        tickTask?.cancel()
        tickTask = nil
        pipeline?.stop()
        pipeline = nil
        openWaiter?.resume(throwing: PlaybackError.engine("stopped"))
        openWaiter = nil
        framesSentOutsideWindow = false
        frameDuration = nil
        audioFlushID += 1
        audioRenderer.volume = 1
        subtitles.reset()
        tracks = NativeTracks()
        selectedAudioTrack = nil
        openInfo = nil
        lastReportedTime = -1
        core.reset()
    }

    /// For tests: the pipeline's buffering state.
    var pipelineStatus: NativePipeline.Status? { pipeline?.status() }

    public func holdReadAhead(_ held: Bool) {
        pipeline?.cache?.setHeld(held)
    }

    /// The read-ahead cache's measured download speed.
    public var networkSpeed: Double? { pipeline?.cache?.downloadSpeed }

    /// Demuxed plus downloaded-but-not-demuxed, ahead of the clock.
    public var bufferedAhead: TimeInterval? {
        guard let pipeline else { return nil }
        let status = pipeline.status()
        if status.endOfFile || pipeline.cache?.reachedEnd == true { return .infinity }
        let demuxed = max(0, status.bufferedUntil - currentTime)
        guard pipeline.cache != nil else { return demuxed }
        return pipeline.cachedAhead().map { demuxed + $0 }
    }

    public var diagnostics: [(label: String, value: String)] {
        guard let openInfo else { return [] }
        var rows: [(label: String, value: String)] = []
        if let speed = networkSpeed { rows.append(("Network", String(format: "%.1f Mbps", speed / 1_000_000))) }
        if let ahead = bufferedAhead {
            rows.append(("Buffered", ahead.isInfinite ? "to the end" : String(format: "%.0f s ahead", ahead)
                         + (pipeline?.cache?.isFull == true ? " (full)" : "")))
        }
        if openInfo.convertsProfile7 {
            rows.append(("Dolby Vision", "profile 7 → 8.1 (enhancement layer dropped)"))
        } else if openInfo.isDolbyVision {
            rows.append(("Dolby Vision", "system decoder"))
        } else if let loss = openInfo.dolbyVisionLoss {
            // The display criteria follow the real format description, so the TV gets the base layer's HDR10 too.
            rows.append(("Actual Output", "HDR10 base layer, not Dolby Vision: \(loss)"))
        }
        if let report = pipeline?.processingReport {
            if !report.stages.isEmpty {
                rows.append(("Processing", report.stages.map { String(format: "%@ (%.1f ms)", $0.name, $0.averageMilliseconds) }
                    .joined(separator: ", ")))
            }
            for (name, reason) in report.leftOut { rows.append(("Processing Off", "\(name): \(reason)")) }
        }
        if let status = pipeline?.status() {
            if status.failedRPUs > 0 { rows.append(("RPUs dropped", "\(status.failedRPUs)")) }
            let trace = status.trace
            rows.append(("Late Frames", "\(trace.videoLate) of \(trace.videoEnqueued)"
                         + (trace.videoLate > 0 ? String(format: " (worst %.0f ms)", trace.worstLateness * 1000) : "")))
            rows.append(("Queued", String(format: "video %.1f s, audio %.1f s", trace.videoQueued, trace.audioQueued)))
        }
        return rows
    }

    // MARK: Ticks

    private func startTicking() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    /// Every 50 ms: the position from the clock, failures, the buffering rules, events.
    private func tick() {
        guard let pipeline else { return }
        let now = ContinuousClock.now
        tracer.ticked(at: now)
        tracer.sampleClock(clock.time, at: now, running: state == .playing && clock.rate == 1)
        core.updateTime()
        if core.hasFailed { return }
        let status = pipeline.status()
        if let failure = status.failure {
            fail(failure)
            return
        }
        if displayLayer.sampleBufferRenderer.status == .failed {
            // Often the system interrupting the renderer (background, display change): a flush and
            // re-seek brings it back. `recoverVideo` fails playback when it keeps happening.
            let reason = displayLayer.sampleBufferRenderer.error?.localizedDescription ?? "the video renderer failed"
            if state == .loading {
                fail(.engine(reason))
            } else {
                recoverVideo(reason)
            }
            return
        }
        if audioRenderer.status == .failed {
            // Never noticed before: the picture played on in silence. A failed renderer must be
            // flushed to be used again, which re-sending from here does; it fails playback (so the
            // user is told) when it keeps happening.
            let reason = "audio output failed: \(audioRenderer.error?.localizedDescription ?? "unknown error")"
            if state == .loading {
                fail(.engine(reason))
            } else {
                recoverVideo(reason)
            }
            return
        }
        core.advance(status.buffer)
        tracer.second(status.trace, at: now, state: state, renderer: displayLayer.sampleBufferRenderer)
        if abs(currentTime - lastReportedTime) >= 0.09 {
            lastReportedTime = currentTime
            continuation.yield(.time(currentTime))
        }
        subtitles.update()
    }

    // MARK: Tracks

    public func selectAudioTrack(_ id: TrackID?) {
        guard let pipeline, id != selectedAudioTrack else { return }
        let index = tracks.audioStream(id)
        selectedAudioTrack = index == nil ? nil : id
        pipeline.restartAudio(index, delay: audioDelay, at: audioRestartTime)
    }

    /// Where restarted audio begins: a little ahead while playing, so it arrives before it's due
    /// (the video keeps playing meanwhile); right here while paused.
    private var audioRestartTime: TimeInterval {
        state == .playing || state == .buffering ? currentTime + Self.audioRestartLead : currentTime
    }

    static let audioRestartLead: TimeInterval = 0.4

    public func selectSubtitleTrack(_ id: TrackID?) async throws {
        try await subtitles.select(id, in: tracks)
    }

    public func setSubtitleOffset(_ seconds: Double) {
        subtitles.setOffset(seconds)
    }

    public func setSubtitleCanvasSize(_ pixels: CGSize) {
        subtitles.setCanvas(pixels)
    }

    public func setAudioDelay(_ seconds: Double) {
        guard seconds != audioDelay else { return }
        audioDelay = seconds
        guard let pipeline else { return }
        pipeline.restartAudio(tracks.audioStream(selectedAudioTrack), delay: seconds, at: audioRestartTime)
    }
}
