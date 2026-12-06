#if os(tvOS)
import AVFoundation
#endif
import Foundation
import Libmpv
import MediaCore
import os
import QuartzCore

/// libmpv behind `PlayerAdapter`: MKV, AVI, WebM, DTS, TrueHD, FLAC, PGS, ASS, VobSub, `hev1`
/// HEVC and anything else AVPlayer can't take. mpv renders every subtitle format itself
/// (`drawsSubtitles == true`).
///
/// One mpv instance per engine, reused across `load` calls. mpv wakes us from its own thread; we
/// drain its events on the main actor.
@MainActor
public final class MPVEngine: PlayerAdapter {
    public let engine = EngineChoice.mpv
    public let events: AsyncStream<PlayerEvent>
    private let continuation: AsyncStream<PlayerEvent>.Continuation
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "PlaybackKit.MPV")

    public private(set) var state: PlayerState = .idle { didSet { if state != oldValue { continuation.yield(.state(state)) } } }
    #if os(tvOS)
    public private(set) var displayCriteria: AVDisplayCriteria?
    #endif
    public private(set) var currentTime: TimeInterval = 0
    /// The last position sent as a `.time` event.
    private var lastReportedTime: TimeInterval = -1
    /// How far playback moves between `.time` events (as the native engine).
    static let timeReportStep: TimeInterval = 0.09
    public private(set) var duration: TimeInterval?
    public private(set) var availableAudioTracks: [Track] = []
    public private(set) var availableSubtitleTracks: [Track] = []
    public private(set) var chapters: [Chapter] = []
    public private(set) var subtitleOffset: Double = 0
    public private(set) var currentSubtitle: SubtitleText? {
        didSet { if currentSubtitle != oldValue { continuation.yield(.subtitle(currentSubtitle)) } }
    }
    public let drawsSubtitles = true
    public let supportsAudioDelay = true

    private let mpv: MPVClient
    private let wakeup: MPVWakeup
    /// Where mpv draws; kept alive while it does.
    private let metalLayer: CAMetalLayer?
    public var videoLayer: CALayer? { metalLayer }

    /// A layer for `init(videoLayer:)`, set up the way mpv's Vulkan output (MoltenVK) expects.
    ///
    /// Its size is fixed at the display's pixels (`outputPixelSize`, at contents scale 1): mpv's
    /// MoltenVK output reads the size only when a video starts and never follows later changes (a
    /// layer that got its size after loading rendered into 1×1; full screen kept the old shape),
    /// while MoltenVK sizes its images from the layer's bounds. So the bounds never change: the
    /// view fits the layer with a transform (`VideoLayout`), and mpv always renders at full
    /// display resolution.
    public static func makeVideoLayer(pixelSize: CGSize = outputPixelSize) -> CAMetalLayer {
        let layer = MPVMetalLayer()
        layer.setFixedSize(pixelSize)
        layer.framebufferOnly = true
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        return layer
    }
    /// The main display's native pixel size (macOS); 4K elsewhere (Apple TV's output).
    public static var outputPixelSize: CGSize {
        #if os(macOS)
        if let mode = CGDisplayCopyDisplayMode(CGMainDisplayID()), mode.pixelWidth > 1, mode.pixelHeight > 1 {
            return CGSize(width: mode.pixelWidth, height: mode.pixelHeight)
        }
        #endif
        return CGSize(width: 3840, height: 2160)
    }

    /// mpv track IDs ("aid"/"sid" values) for our TrackIDs.
    private var mpvIDs: [TrackID: String] = [:]
    private var loading: ResumeOnce<Void>?
    private var seeks: [ResumeOnce<Void>] = []
    private var replies: [UInt64: ResumeOnce<Int32>] = [:]
    /// Starts at 1: id 0 is for requests whose reply nobody waits for.
    private var nextReplyID: UInt64 = 1
    /// Bumped by every stop (and so every load): a load that finds it changed was replaced.
    private var loadID = 0
    /// Sidecar files downloaded for loads so far (`localSidecars`), deleted on the next stop.
    private var sidecarFiles: [URL] = []
    /// Where this engine downloads sidecars; removed with the engine.
    private let sidecarFolder = FileManager.default.temporaryDirectory
        .appendingPathComponent("orpheum-mpv-subtitles", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var paused = true
    private var pausedForCache = false
    private var reachedEnd = false
    /// mpv's own warnings and errors, newest last (also sent to the unified log).
    public private(set) var recentLog: [String] = []
    public var engineLog: [String] { recentLog }

    /// - Parameters:
    ///   - videoLayer: where mpv draws (gpu-next through MoltenVK). Nil decodes without showing
    ///     video (tests). On-screen output is verified in M4, with the player view.
    ///   - muted: no audio output (tests).
    ///   - volume: 0–100; 0 opens the real audio output silently (live tests).
    ///   - logLevel: mpv messages to log and keep in `recentLog` ("warn"; "v" or "debug" to diagnose).
    public init(videoLayer: CAMetalLayer? = nil, muted: Bool = false, volume: Int = 100, logLevel: String = "warn") throws {
        // libmpv refuses to run unless numbers are formatted the C way.
        setlocale(LC_NUMERIC, "C")
        guard let handle = mpv_create() else { throw PlaybackError.engine("mpv_create failed") }
        mpv = MPVClient(handle: handle)
        self.metalLayer = videoLayer
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
        wakeup = MPVWakeup()

        for (name, value) in [
            ("config", "no"), ("terminal", "no"), ("input-default-bindings", "no"), ("input-vo-keyboard", "no"), ("osc", "no"),
            // Stay on the last frame at the end, so seeking back works without reloading.
            ("keep-open", "yes"),
            // Exact seeks, and only the tracks we choose: no sidecars found by file name, no auto subtitles.
            ("hr-seek", "yes"), ("sub-auto", "no"), ("audio-file-auto", "no"), ("sid", "no"),
            // VideoToolbox directly: "auto-safe" tries Vulkan video decoding first, which MoltenVK lacks.
            ("hwdec", "videotoolbox"),
            ("volume", String(volume)),
        ] {
            mpv.setOption(name, value)
        }
        // Left unset, mpv picks the platform's output (Core Audio, AudioUnit). There is no output
        // named "auto": setting it opened no audio device at all (found in the M4 manual test).
        if muted { mpv.setOption("ao", "null") }
        // Network streams: read well ahead (up to 300 MiB / 10 min), and when the cache runs dry wait
        // until several seconds are buffered before resuming, rather than stuttering second by second.
        for (name, value) in [
            ("cache", "yes"), ("demuxer-max-bytes", "300MiB"), ("demuxer-max-back-bytes", "100MiB"),
            // With the cache on, `cache-secs` overrides the readahead when larger (its default is an hour).
            ("demuxer-readahead-secs", String(Int(Self.deepReadAhead))), ("cache-secs", String(Int(Self.deepReadAhead))),
            ("cache-pause-wait", "5"), ("cache-pause-initial", "no"),
        ] {
            mpv.setOption(name, value)
        }
        if let videoLayer {
            mpv.setOption("vo", "gpu-next")
            mpv.setOption("gpu-api", "vulkan")
            mpv.setOption("gpu-context", "moltenvk")
            mpv.setOption("wid", int: Int64(Int(bitPattern: Unmanaged.passUnretained(videoLayer).toOpaque())))
        } else {
            mpv.setOption("vo", "null")
        }
        mpv_request_log_messages(handle, logLevel)
        let status = mpv_initialize(handle)
        guard status >= 0 else {
            mpv_terminate_destroy(handle)
            throw PlaybackError.engine("mpv_initialize: \(MPVClient.errorString(status))")
        }

        mpv.observe("time-pos", MPV_FORMAT_DOUBLE)
        mpv.observe("duration", MPV_FORMAT_DOUBLE)
        mpv.observe("pause", MPV_FORMAT_FLAG)
        mpv.observe("paused-for-cache", MPV_FORMAT_FLAG)
        mpv.observe("eof-reached", MPV_FORMAT_FLAG)
        mpv.observe("sub-text", MPV_FORMAT_STRING)
        mpv.observe("track-list", MPV_FORMAT_NONE)

        wakeup.engine = self
        mpv_set_wakeup_callback(handle, mpvWakeup, Unmanaged.passUnretained(wakeup).toOpaque())
    }

    isolated deinit {
        mpv_set_wakeup_callback(mpv.handle, nil, nil)
        loading?.resume(throwing: PlaybackError.engine("player closed"))
        seeks.forEach { $0.resume() }
        replies.values.forEach { $0.resume(returning: -1) }
        continuation.finish()
        MPVTeardown.destroy(mpv.handle, layer: metalLayer, sidecars: sidecarFolder)
    }


    // MARK: Loading

    public func load(_ source: PlayerSource, startAt: TimeInterval) async throws {
        stop()
        let load = loadID
        state = .loading
        // `stop` only queues its requests; mpv runs a synchronous call (the `loadfile` below) at
        // once, ahead of anything queued, so the queued stop would end the new file. Waiting for
        // a queued command's reply waits for everything queued before it too.
        _ = await commandAsync(["stop"])
        guard loadID == load else { throw CancellationError() }   // stopped or replaced meanwhile
        #if os(tvOS)
        // mpv outputs the plan's signal (never Dolby Vision): a stand-in format carries it.
        displayCriteria = DisplayCriteriaRequest.make(source.plan?.display, format: nil, frameRate: nil)
        #endif
        if let aspect = source.videoAspectRatio { shapeLayer(to: aspect) }
        reachedEnd = false
        let headers = source.source.headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ",")
        mpv.setProperty("http-header-fields", headers)
        mpv.setProperty("start", startAt > 0 ? String(format: "%.3f", startAt) : "none")
        mpv.setProperty("pause", flag: true)
        do {
            try await ResumeOnce<Void>.wait(timeout: Timeouts.load(for: source), timeoutError: .openTimedOut) { once in
                loading = once
                let status = mpv.command(["loadfile", source.source.url.isFileURL ? source.source.url.path : source.source.url.absoluteString, "replace"])
                if status < 0 {
                    loading = nil
                    once.resume(throwing: PlaybackError.cannotOpen(MPVClient.errorString(status)))
                }
            }
            loading = nil
        } catch let error as PlaybackError {
            loading = nil
            mpv.commandAsync(["stop"], id: 0)
            state = .failed(error)
            Self.logger.error("Load failed: \(String(describing: error), privacy: .public)")
            throw error
        }
        duration = mpv.double("duration")
        if let duration { continuation.yield(.duration(duration)) }

        // Sidecars, added without selecting them ("auto" would pick one). Downloaded here first:
        // mpv fetching a URL itself does it on its core thread, and every call the app makes to
        // mpv waits for that thread, so a slow subtitle download froze the whole app.
        var sidecarIDs: [String: TrackID] = [:]
        let local = await localSidecars(source.sidecarSubtitles)
        guard loadID == load else { throw CancellationError() }   // stopped or replaced meanwhile
        for (sidecar, location) in local {
            let status = await commandAsync(["sub-add", location, "auto", sidecar.title ?? sidecar.format, sidecar.language ?? ""])
            guard loadID == load else { throw CancellationError() }
            if status < 0 {
                Self.logger.error("Couldn't add a sidecar subtitle: \(MPVClient.errorString(status), privacy: .public)")
            } else {
                sidecarIDs[location] = sidecar.trackID
            }
        }
        mpv.setProperty("sid", "no")
        readTracks(sidecars: sidecarIDs)
        readChapters()
        currentTime = mpv.double("time-pos") ?? startAt
        state = .paused
    }

    /// Before mpv starts its output (it reads the size only then): the largest rect of the
    /// picture's shape within the display's pixels, so mpv draws no bars of its own.
    private func shapeLayer(to aspect: Double) {
        guard let layer = metalLayer as? MPVMetalLayer, aspect > 0 else { return }
        let display = Self.outputPixelSize
        let size = aspect >= display.width / display.height
            ? CGSize(width: display.width, height: (display.width / aspect).rounded())
            : CGSize(width: (display.height * aspect).rounded(), height: display.height)
        layer.setFixedSize(size)
    }

    /// Downloads the sidecars (all at once, each within `SidecarLoader.downloadDeadline`) into
    /// `sidecarFolder` and returns each with the path mpv should read; local files are used where
    /// they are. One that can't be downloaded is left out (logged), as mpv's own failure was.
    private func localSidecars(_ sidecars: [SidecarSubtitle]) async -> [(SidecarSubtitle, String)] {
        guard !sidecars.isEmpty else { return [] }
        let folder = sidecarFolder
        let results = await withTaskGroup(of: (Int, Result<String, any Error>).self) { group in
            for (index, sidecar) in sidecars.enumerated() {
                let url = sidecar.url, format = sidecar.format
                group.addTask {
                    if url.isFileURL { return (index, .success(url.path)) }
                    do {
                        let data = try await SidecarLoader.download(url, session: .shared)
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        let file = folder.appendingPathComponent("\(index)-\(UUID().uuidString).\(Self.fileExtension(for: format))")
                        try data.write(to: file, options: .atomic)
                        return (index, .success(file.path))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            var results: [(Int, Result<String, any Error>)] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }
        }
        return results.compactMap { index, result in
            switch result {
            case let .success(path):
                if !sidecars[index].url.isFileURL { sidecarFiles.append(URL(fileURLWithPath: path)) }
                return (sidecars[index], path)
            case let .failure(error):
                Self.logger.error("Couldn't download a sidecar subtitle: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
    }

    /// A file extension mpv recognises for a sidecar format ("srt", "ass", "vtt"…).
    nonisolated static func fileExtension(for format: String) -> String {
        let letters = format.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        switch letters {
        case "": return "srt"
        case "subrip": return "srt"
        case "webvtt": return "vtt"
        default: return String(letters.prefix(8))
        }
    }

    /// Deletes the files downloaded so far (not the folder: a load starting now downloads into it).
    private func removeSidecarFiles() {
        let files = sidecarFiles
        sidecarFiles = []
        guard !files.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { files.forEach { try? FileManager.default.removeItem(at: $0) } }
    }

    private func readTracks(sidecars: [String: TrackID]) {
        var audio: [Track] = [], subtitles: [Track] = []
        mpvIDs = [:]
        let count = Int(mpv.string("track-list/count") ?? "") ?? 0
        for index in 0..<count {
            let prefix = "track-list/\(index)"
            guard let type = mpv.string("\(prefix)/type"), let mpvID = mpv.string("\(prefix)/id") else { continue }
            let external = mpv.flag("\(prefix)/external") ?? false
            let file = mpv.string("\(prefix)/external-filename")
            let kind: Track.Kind
            let id: TrackID
            switch type {
            case "audio":
                kind = .audio
                id = TrackID(rawValue: "aid-\(mpvID)")
            case "sub":
                kind = .subtitle
                id = file.flatMap { sidecars[$0] } ?? TrackID(rawValue: "sid-\(mpvID)")
            default:
                continue
            }
            mpvIDs[id] = mpvID
            let track = Track(id: id, kind: kind, language: mpv.string("\(prefix)/lang"), title: mpv.string("\(prefix)/title"),
                              codec: mpv.string("\(prefix)/codec"), isDefault: mpv.flag("\(prefix)/default") ?? false,
                              isExternal: external)
            if kind == .audio { audio.append(track) } else { subtitles.append(track) }
        }
        availableAudioTracks = audio
        availableSubtitleTracks = subtitles
        continuation.yield(.tracksChanged)
    }

    /// The file's chapters from mpv's `chapter-list` (start times only: each ends where the next
    /// starts, the last at the end of the file).
    private func readChapters() {
        let count = Int(mpv.string("chapter-list/count") ?? "") ?? 0
        let starts = (0..<count).map { mpv.double("chapter-list/\($0)/time") ?? 0 }
        chapters = (0..<count).map { index in
            let end = index + 1 < count ? starts[index + 1] : (duration ?? starts[index])
            let title = mpv.string("chapter-list/\(index)/title").flatMap { $0.isEmpty ? nil : $0 }
            return Chapter(index: index + 1, title: title, start: starts[index], end: max(starts[index], end), image: nil)
        }
    }

    private func commandAsync(_ args: [String]) async -> Int32 {
        let id = nextReplyID
        nextReplyID += 1
        defer { replies[id] = nil }
        return (try? await ResumeOnce<Int32>.wait(timeout: Timeouts.command, timeoutError: .engine("mpv command timed out")) { once in
            replies[id] = once
            let status = mpv.commandAsync(args, id: id)
            if status < 0 { once.resume(returning: status) }
        }) ?? -1
    }

    // MARK: Transport

    public func play() {
        guard state != .idle, state != .loading else { return }
        if reachedEnd {
            Task {
                await seek(to: 0)
                mpv.setProperty("pause", flag: false)
            }
        } else {
            mpv.setProperty("pause", flag: false)
        }
    }

    public var preciseTime: TimeInterval {
        guard state != .idle, state != .loading else { return currentTime }
        return mpv.double("time-pos") ?? currentTime
    }

    public func setHandoverMuted(_ muted: Bool) {
        mpv.setProperty("mute", flag: muted)
    }

    /// Going back to 1 works in any state (`speed` sticks across pause).
    public func setCatchUpRate(_ rate: Double) -> Bool {
        guard state == .playing || rate == 1 else { return false }
        mpv.setProperty("speed", double: rate)
        return true
    }

    public func pause() {
        mpv.setProperty("pause", flag: true)
        // Exactly where it stopped, not the last time event.
        if let time = mpv.double("time-pos") { currentTime = time }
    }

    public func seek(to time: TimeInterval) async {
        guard state != .idle, state != .loading else { return }
        // A seek that never reports back (mpv was stopped meanwhile) gives up after the deadline.
        try? await ResumeOnce<Void>.wait(timeout: Timeouts.seek, timeoutError: .engine("seek timed out")) { once in
            seeks.append(once)
            if mpv.command(["seek", String(format: "%.3f", max(0, time)), "absolute+exact"]) < 0 { once.resume() }
        }
        seeks.removeAll { !$0.isPending }
        currentTime = mpv.double("time-pos") ?? time
        continuation.yield(.seeked(currentTime))
    }

    public func stop() {
        loadID += 1
        // Without waiting for mpv's core: stopping can take it a while (closing the network
        // stream, retiring the video output), and the main thread waiting meanwhile froze the
        // app on Back. mpv runs these in order, before anything asked of it later.
        mpv.commandAsync(["stop"], id: 0)
        mpv.setPropertyAsync("mute", flag: false)
        mpv.setPropertyAsync("speed", double: 1)
        removeSidecarFiles()
        #if os(tvOS)
        displayCriteria = nil
        #endif
        loading?.resume(throwing: PlaybackError.engine("stopped"))
        loading = nil
        mpvIDs = [:]
        availableAudioTracks = []
        availableSubtitleTracks = []
        chapters = []
        currentSubtitle = nil
        currentTime = 0
        duration = nil
        reachedEnd = false
        state = .idle
    }

    // MARK: Tracks

    public var selectedAudioTrack: TrackID? { track(forProperty: "aid") }
    public var selectedSubtitleTrack: TrackID? { track(forProperty: "sid") }

    private func track(forProperty name: String) -> TrackID? {
        guard let value = mpv.string(name), value != "no" else { return nil }
        // Audio and subtitle tracks are numbered separately, so "1" can be either.
        let audio = name == "aid"
        return mpvIDs.first { $0.value == value && $0.key.rawValue.hasPrefix("aid-") == audio }?.key
    }

    public func selectAudioTrack(_ id: TrackID?) {
        mpv.setProperty("aid", id.flatMap { mpvIDs[$0] } ?? "no")
    }

    public func selectSubtitleTrack(_ id: TrackID?) async throws {
        guard let id else { mpv.setProperty("sid", "no"); return }
        guard let mpvID = mpvIDs[id] else { throw PlaybackError.cannotOpen("unknown subtitle track \(id)") }
        mpv.setProperty("sid", mpvID)
    }

    public func setSubtitleOffset(_ seconds: Double) {
        subtitleOffset = seconds
        mpv.setProperty("sub-delay", double: seconds)
    }

    public func setAudioDelay(_ seconds: Double) {
        mpv.setProperty("audio-delay", double: seconds)
    }

    public func setSubtitleStyle(_ style: SubtitleStyle) {
        for name in applySubtitleStyle(style) {
            Self.logger.error("mpv refused subtitle property \(name, privacy: .public)")
        }
    }

    /// Sets the style's properties; returns the names mpv refused.
    @discardableResult
    func applySubtitleStyle(_ style: SubtitleStyle) -> [String] {
        style.mpvProperties.compactMap { name, value in mpv.setProperty(name, value) < 0 ? name : nil }
    }

    /// mpv's messages quote URLs, and backends put credentials in query strings: drop every query
    /// before a line is logged (the unified log keeps these lines as public).
    nonisolated static func redactingQueries(_ text: String) -> String {
        text.replacing(/(\w+:\/\/[^\s?]+)\?\S*/) { "\($0.output.1)?…" }
    }

    // MARK: Diagnostics

    /// What mpv is doing right now, for the stats overlay and tests: decoder, video and audio
    /// output, network speed and how much is buffered.
    public var diagnostics: [(label: String, value: String)] {
        var lines: [(String, String)] = []
        func add(_ label: String, _ value: String?) {
            if let value, !value.isEmpty { lines.append((label, value)) }
        }
        let hwdec = mpv.string("hwdec-current")
        add("Decoder", [mpv.string("video-codec"), hwdec.map { $0 == "no" ? "software" : "hardware (\($0))" }]
            .compactMap(\.self).joined(separator: " · "))
        add("Video Output", [mpv.string("current-vo"), mpv.string("video-params/pixelformat"),
                             mpv.string("video-params/gamma"), mpv.flag("vo-configured") == true ? nil : "not configured"]
            .compactMap(\.self).joined(separator: " · "))
        add("Dropped Frames", [mpv.string("frame-drop-count").map { "\($0) decoder" },
                               mpv.string("vo-drop-frame-count").map { "\($0) output" }].compactMap(\.self).joined(separator: ", "))
        add("Audio Output", [mpv.string("current-ao"), mpv.string("audio-codec-name"),
                             mpv.string("audio-out-params/channel-count").map { "\($0) ch out" },
                             mpv.string("audio-out-params/format"), mpv.flag("mute") == true ? "muted" : nil]
            .compactMap(\.self).joined(separator: " · "))
        if let networkSpeed {
            add("Network", String(format: "%.1f Mbps", networkSpeed / 1_000_000))
        }
        if let buffered = mpv.double("demuxer-cache-duration") {
            add("Buffered", String(format: "%.0f s ahead", buffered))
        }
        return lines
    }

    public var bufferedAhead: TimeInterval? { mpv.double("demuxer-cache-duration") }

    /// How far ahead to read by default (within `demuxer-max-bytes`).
    private static let deepReadAhead: TimeInterval = 600

    public func setForwardBuffer(_ seconds: TimeInterval?) {
        let value = String(Int((seconds ?? Self.deepReadAhead).rounded()))
        // Both: with the cache on, `cache-secs` wins when it's the larger.
        _ = mpv.setProperty("cache-secs", value)
        _ = mpv.setProperty("demuxer-readahead-secs", value)
    }

    public var networkSpeed: Double? {
        mpv.double("cache-speed").map { $0 * 8 }
    }

    // MARK: Events

    fileprivate func drainEvents() {
        while let event = mpv_wait_event(mpv.handle, 0)?.pointee, event.event_id != MPV_EVENT_NONE {
            handle(event)
        }
    }

    private func handle(_ event: mpv_event) {
        switch event.event_id {
        case MPV_EVENT_PROPERTY_CHANGE:
            guard let property = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee else { return }
            propertyChanged(String(cString: property.name), property)
        case MPV_EVENT_FILE_LOADED:
            loading?.resume()
            loading = nil
        case MPV_EVENT_END_FILE:
            guard let end = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee else { return }
            if end.reason == MPV_END_FILE_REASON_ERROR {
                let error = PlaybackError.cannotOpen(MPVClient.errorString(end.error))
                if let loading {
                    self.loading = nil
                    loading.resume(throwing: error)
                } else {
                    state = .failed(error)
                }
            } else if end.reason == MPV_END_FILE_REASON_EOF {
                reachedEnd = true
                updateState()
            }
        case MPV_EVENT_PLAYBACK_RESTART:
            let waiting = seeks
            seeks = []
            waiting.forEach { $0.resume() }
        case MPV_EVENT_LOG_MESSAGE:
            guard let message = event.data?.assumingMemoryBound(to: mpv_event_log_message.self).pointee else { return }
            let text = Self.redactingQueries(String(cString: message.text).trimmingCharacters(in: .whitespacesAndNewlines))
            let line = "[\(String(cString: message.prefix))] \(text)"
            switch message.log_level.rawValue {
            case ...MPV_LOG_LEVEL_ERROR.rawValue: Self.logger.error("\(line, privacy: .public)")
            case MPV_LOG_LEVEL_WARN.rawValue: Self.logger.warning("\(line, privacy: .public)")
            default: Self.logger.debug("\(line, privacy: .public)")
            }
            recentLog.append(line)
            if recentLog.count > 6000 { recentLog.removeFirst(recentLog.count - 6000) }
        case MPV_EVENT_COMMAND_REPLY:
            replies.removeValue(forKey: event.reply_userdata)?.resume(returning: event.error)
        default:
            break
        }
    }

    private func propertyChanged(_ name: String, _ property: mpv_event_property) {
        switch (name, property.format) {
        case ("time-pos", MPV_FORMAT_DOUBLE):
            guard let value = property.data?.assumingMemoryBound(to: Double.self).pointee else { return }
            currentTime = value
            // mpv reports every frame (up to 60 a second); the session and the app's timeline need
            // about ten, as the other engines send. Anything not playing (a pause, a seek's
            // landing) is always sent, so a stopped position is exact.
            guard state != .loading, state != .playing || abs(value - lastReportedTime) >= Self.timeReportStep else { return }
            lastReportedTime = value
            continuation.yield(.time(value))
        case ("duration", MPV_FORMAT_DOUBLE):
            guard let value = property.data?.assumingMemoryBound(to: Double.self).pointee else { return }
            duration = value
        case ("pause", MPV_FORMAT_FLAG):
            paused = property.data?.assumingMemoryBound(to: Int32.self).pointee != 0
            updateState()
        case ("paused-for-cache", MPV_FORMAT_FLAG):
            pausedForCache = property.data?.assumingMemoryBound(to: Int32.self).pointee != 0
            updateState()
        case ("eof-reached", MPV_FORMAT_FLAG):
            reachedEnd = property.data?.assumingMemoryBound(to: Int32.self).pointee != 0
            updateState()
        case ("sub-text", MPV_FORMAT_STRING):
            let text = property.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee.map { String(cString: $0) }
            currentSubtitle = text.flatMap { $0.isEmpty ? nil : SubtitleText(plain: $0) }
        case ("sub-text", _):
            currentSubtitle = nil
        default:
            break
        }
    }

    private func updateState() {
        switch state {
        case .idle, .loading, .failed: return
        default: break
        }
        state = if reachedEnd { .ended }
            else if paused { .paused }
            else if pausedForCache { .buffering }
            else { .playing }
    }
}

/// Bridges mpv's C wakeup callback to the engine without retaining it.
@MainActor private final class MPVWakeup {
    weak var engine: MPVEngine?
}

/// Called by mpv on its own thread whenever events are waiting. Must not be main-actor isolated
/// (a closure written inside the engine would be, and traps): it only hops to the main queue.
///
/// The queued block owns a reference to the bridge, taken here: before, an engine freed while a
/// wakeup was still queued (closing the player, the next title) left the block with a dangling
/// pointer. (Suspected, not confirmed, cause of an EXC_BAD_ACCESS in `drainEvents`, 2026-11-28.)
/// Retaining here is safe: mpv holds its wakeup lock while calling us, and the engine's deinit
/// clears the callback (taking that lock) before it releases the bridge.
private func mpvWakeup(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let bridge = Unmanaged<MPVWakeup>.fromOpaque(context).retain()
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            bridge.takeRetainedValue().engine?.drainEvents()
        }
    }
}

/// Keeps the size `makeVideoLayer` gave it (bounds, contents scale, drawable): mpv only reads the
/// size when a video starts, and MoltenVK shrinks the drawable to 1×1 when it retires a swapchain.
/// Placement in the view is by `position` and `transform` only.
private final class MPVMetalLayer: CAMetalLayer {
    private var locksGeometry = false

    /// Sets the size (pixels, at contents scale 1) and locks it.
    func setFixedSize(_ size: CGSize) {
        locksGeometry = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentsScale = 1
        bounds = CGRect(origin: .zero, size: size)
        drawableSize = size
        CATransaction.commit()
        locksGeometry = true
    }

    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            guard !locksGeometry, newValue.width > 1, newValue.height > 1 else { return }
            super.drawableSize = newValue
        }
    }

    override var bounds: CGRect {
        get { super.bounds }
        set { if !locksGeometry { super.bounds = newValue } }
    }

    override var contentsScale: CGFloat {
        get { super.contentsScale }
        set { if !locksGeometry { super.contentsScale = newValue } }
    }
}

/// Destroys an mpv instance off the main thread. `mpv_terminate_destroy` waits for mpv's threads
/// to end: the core closing its network stream, and the video output retiring its MoltenVK
/// swapchain, which waits on Core Animation (the main thread) for frames to finish presenting.
/// Called on the main thread, that wait could block the app for the length of a network timeout,
/// or for good: the frozen, grey player screen on Back (2026-12). The layer mpv draws into is
/// kept alive until it is done, and released on the main thread.
private enum MPVTeardown {
    private static let queue = DispatchQueue(label: "app.orpheum.mpv.teardown", qos: .utility)

    /// The pieces handed to the teardown queue: used there only after the engine is gone.
    private struct Leftovers: @unchecked Sendable {
        let handle: OpaquePointer
        let layer: CAMetalLayer?
    }

    static func destroy(_ handle: OpaquePointer, layer: CAMetalLayer?, sidecars: URL) {
        let leftovers = Leftovers(handle: handle, layer: layer)
        queue.async {
            mpv_terminate_destroy(leftovers.handle)
            try? FileManager.default.removeItem(at: sidecars)
            DispatchQueue.main.async { _ = leftovers.layer }
        }
    }
}
