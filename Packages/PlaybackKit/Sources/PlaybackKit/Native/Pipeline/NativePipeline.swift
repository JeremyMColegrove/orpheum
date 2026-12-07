import AVFoundation
import CoreMedia
import Foundation
import Libavcodec
import Libavformat
import Libavutil
import MediaCore
import os

/// The native engine below the main actor. It puts these parts together:
///
/// - `DemuxLoop`: a thread that owns FFmpeg (open, read, seek, decode audio, close) and fills
///   the queues; subtitle packets go to `SubtitleSinks`.
/// - `SampleQueues`: the one lock, around `PipelineState` (bounded queues of ready sample buffers,
///   seek generations, buffering facts).
/// - `VideoFeed` / `AudioFeed`: serial queues that feed Apple's renderers from the queues. The
///   video feed decodes with VideoToolbox (`VideoDecoder`) and hands over finished frames, a little
///   ahead of the clock.
///
/// A blocking network read never starves the renderers while data is queued. Seeks are numbered
/// (`generation`): a seek clears the queues and flushes the renderers, and anything produced for an
/// older generation is dropped. The engine (main actor) drives the clock
/// (`AVSampleBufferRenderSynchronizer`) and reads `status()`.
final class NativePipeline: @unchecked Sendable {
    struct OpenInfo: Sendable {
        let duration: TimeInterval?
        let streams: [Demuxer.Stream]
        let videoIndex: Int32?
        let videoCodec: String?
        let isDolbyVision: Bool
        let convertsProfile7: Bool
        /// Why the plan's Dolby Vision is played as its base layer instead (`VideoFormat.dolbyVisionLoss`).
        let dolbyVisionLoss: String?
        /// What the video renderer is given (for tvOS display criteria).
        let videoFormat: FormatDescriptionBox?
        /// Frames per second, from the stream.
        let frameRate: Double?
        /// What the picture steps give out (`FrameChain`): the size and frame rate the display gets.
        /// nil without video.
        let output: FrameFormat?
        /// The container's chapters, with their names.
        var chapters: [Chapter] = []
    }

    struct FormatDescriptionBox: @unchecked Sendable {   // Format descriptions are immutable.
        let description: CMVideoFormatDescription
    }

    struct Status {
        /// How far the active streams are demuxed (playback time).
        let bufferedUntil: TimeInterval
        let endOfFile: Bool
        /// The end of the last sample of the active streams, once the end of the file is reached.
        let endTime: TimeInterval
        let failure: PlaybackError?
        /// Profile 7 RPUs that couldn't be converted (and were dropped) so far.
        let failedRPUs: Int
        /// Counters since opening, for the playback trace (`NativeEngine.engineLog`).
        let trace: TraceCounters
    }

    struct TraceCounters: Equatable {
        /// Shown frames handed to the video renderer.
        var videoEnqueued = 0
        /// Of those, frames handed over after their presentation time had passed on the clock.
        var videoLate = 0
        /// Frames the video decoder refused (corrupt data).
        var videoDecodeFailures = 0
        /// Frames that came out of the decoder after a later one was shown (dropped; wrong decode timestamps).
        var videoMisordered = 0
        /// The worst lateness so far (seconds).
        var worstLateness: TimeInterval = 0
        /// Bytes of packets read from the file.
        var bytesRead = 0
        /// Seconds of video and audio waiting in the queues now.
        var videoQueued: TimeInterval = 0
        var audioQueued: TimeInterval = 0
    }

    /// The clock the renderers follow, for spotting late frames (thread-safe).
    struct Clock: Sendable {
        let clock: PlaybackClock
        var now: (time: TimeInterval, rate: Float) { (clock.time, clock.rate) }
    }

    enum Event: Sendable {
        case opened(OpenInfo)
        case openFailed(PlaybackError)
        /// The first frame at or after the seek target of `generation` was handed to its renderer.
        case prerolled(generation: Int)
        case failed(PlaybackError)
        /// The video decoder's session was lost or rebuilt mid-stream: the engine re-seeks where it is.
        case videoLost
    }

    /// How much each queue holds before the demux thread waits, and a memory cap over both.
    static let queueTarget: TimeInterval = 6
    static let maxQueuedBytes = 96 * 1024 * 1024
    /// How far ahead of the clock decoded frames go to the renderer (decoded 4K is ~25 MB a frame).
    static let decodedLead: TimeInterval = 0.5
    /// And at most this many frames (`FrameLead`): ~0.5 s at 24 fps, ~300 MB of 4K.
    static let maxFramesAhead = 12


    let videoRenderer: AVSampleBufferVideoRenderer
    let audioRenderer: AVSampleBufferAudioRenderer
    let cues = SubtitleCueStore()
    /// Styled ASS/SSA: the file's ASS streams and fonts, and sidecar .ass files (`ASSSubtitles`).
    let ass = ASSSubtitles()
    /// Network files go through a read-ahead cache (minutes of buffer, measured speed); nil for
    /// local files, or when it couldn't be created (libavformat's own HTTP then).
    let cache: ReadAheadCache?
    /// ASS/SSA streams are rendered by libass (pictures); off, they decode as plain text.
    let styledASS: Bool

    private let queues = SampleQueues()
    private let interrupt = InterruptFlag()
    private let videoFeed: VideoFeed
    private let audioFeed: AudioFeed
    private let demux: DemuxLoop
    /// The plan asks for picture steps.
    private let processes: Bool

    init(videoRenderer: AVSampleBufferVideoRenderer, audioRenderer: AVSampleBufferAudioRenderer, plan: PlaybackPlan?,
         clock: Clock? = nil, cacheURL: URL? = nil, headers: [String: String] = [:], styledASS: Bool = true,
         onEvent: @escaping @Sendable (Event) -> Void) {
        self.styledASS = styledASS
        if let cacheURL, !cacheURL.isFileURL {
            cache = try? ReadAheadCache(url: cacheURL, headers: headers, configuration: Self.cacheConfiguration())
        } else {
            cache = nil
        }
        self.videoRenderer = videoRenderer
        self.audioRenderer = audioRenderer
        processes = !(plan?.video?.processing ?? []).isEmpty
        let formats = plan?.compressedAudio ?? [.ac3, .eac3]
        let events = PipelineEvents(queues: queues, send: onEvent)
        videoFeed = VideoFeed(renderer: videoRenderer, queues: queues, events: events, clock: clock,
                              chain: FrameStageFactory.chain(for: plan?.video?.processing ?? []))
        audioFeed = AudioFeed(renderer: audioRenderer, queues: queues, events: events)
        demux = DemuxLoop(queues: queues, events: events, interrupt: interrupt, cache: cache, plan: plan,
                          compressedCodecs: Set(formats.map { $0 == .ac3 ? AV_CODEC_ID_AC3 : AV_CODEC_ID_EAC3 }),
                          styledASS: styledASS, cues: cues, ass: ass, videoFeed: videoFeed, audioFeed: audioFeed)
    }

    /// The cache's URLSession setup (tests serve files through a URLProtocol).
    nonisolated(unsafe) static var cacheConfiguration: @Sendable () -> URLSessionConfiguration = { .default }

    /// Seconds of the file downloaded ahead of the playback position, beyond what is demuxed.
    /// nil without a cache or a known bitrate.
    func cachedAhead() -> TimeInterval? {
        guard let cache else { return nil }
        let bitRate = queues.locked { $0.fileBitRate }
        guard let bitRate, bitRate > 0 else { return nil }
        return Double(cache.bytesAhead) * 8 / Double(bitRate)
    }

    // MARK: Control (any thread)

    /// Starts the demux thread, which opens `url` and reports `.opened` or `.openFailed`.
    func start(url: URL, headers: [String: String], audio: @escaping @Sendable (OpenInfo) -> Int32?) {
        let thread = Thread { [demux] in demux.run(url: url, headers: headers, chooseAudio: audio) }
        thread.name = "Orpheum native demux"
        thread.qualityOfService = .userInitiated
        thread.start()
        videoFeed.start()
        audioFeed.start()
    }

    /// Clears everything queued, flushes the renderers and has the demux thread seek. Returns the
    /// seek's generation; `.prerolled(generation:)` follows when the target frame is with its renderer.
    func requestSeek(to time: TimeInterval) -> Int {
        let generation = queues.control { $0.beginSeek(to: time) }
        videoFeed.flush()
        audioFeed.flush()
        return generation
    }

    /// Restarts the audio alone at `time` with `index` (nil: no audio) and `delay`. Queued video keeps
    /// playing; the file is re-read from the keyframe before `time`, skipping video already queued.
    func restartAudio(_ index: Int32?, delay: TimeInterval, at time: TimeInterval) {
        queues.control { $0.restartAudio(index, delay: delay, at: time) }
        audioFeed.flush()
    }

    func status() -> Status {
        queues.locked { $0.status() }
    }

    /// The picture steps running and left out (waits for the video feed's current picture); nil
    /// when the plan asks for none.
    var processingReport: FrameChain.Report? { processes ? videoFeed.processingReport : nil }

    /// Ends the demux thread (interrupting a blocking read) and stops feeding the renderers.
    func stop() {
        interrupt.stop()
        queues.control { $0.requestStop() }
        videoFeed.stop()
        audioFeed.stop()
    }
}

extension NativePipeline: SeekablePipeline {
    var buffer: BufferStatus { status().buffer }
}

extension NativePipeline.Status {
    var buffer: BufferStatus { BufferStatus(bufferedUntil: bufferedUntil, endOfFile: endOfFile, endTime: endTime) }
}
