import AVFoundation
import Combine
import Foundation
import MediaCore
import os

/// AVPlayer behind `PlayerAdapter`: MP4/MOV/M4V with H.264, HEVC (hvc1/dvh1, HDR10, Dolby Vision 5
/// and 8), AAC/AC3/EAC3/ALAC. Native Dolby Vision output and Atmos passthrough come with it.
///
/// **Subtitles are drawn by the app, never by AVPlayer** (`drawsSubtitles == false`): embedded
/// text tracks arrive through `AVPlayerItemLegibleOutput` with native rendering suppressed, and
/// sidecar SRT/WebVTT files are downloaded and parsed here. The current text is `currentSubtitle`.
@MainActor
public final class AVPlayerEngine: NSObject, PlayerAdapter {
    public let engine = EngineChoice.avPlayer
    public let events: AsyncStream<PlayerEvent>
    private let continuation: AsyncStream<PlayerEvent>.Continuation

    /// For the video layer (`AVPlayerLayer`) of the player view.
    public let player = AVPlayer()

    /// The network's speed over the last few seconds of downloading: bytes over time spent
    /// transferring, from the access log. (Its own `observedBitrate` averages the whole log event,
    /// so it would lag far behind a connection that recovered.) Between downloads, the last figure.
    public var networkSpeed: Double? {
        guard let events = player.currentItem?.accessLog()?.events, !events.isEmpty else { return nil }
        let total = TransferTotal(bytes: events.reduce(0) { $0 + $1.numberOfBytesTransferred },
                                  seconds: events.reduce(0) { $0 + max(0, $1.transferDuration) })
        let now = ProcessInfo.processInfo.systemUptime
        if let last = transfers.last, total.bytes < last.total.bytes { transfers = [] }   // another item
        if transfers.last?.total != total { transfers.append((now, total)) }
        // Keep the window, plus the newest sample before it as the baseline.
        if let firstInWindow = transfers.firstIndex(where: { now - $0.at <= Self.speedWindow }), firstInWindow > 1 {
            transfers.removeFirst(firstInWindow - 1)
        }
        if let first = transfers.first?.total, let last = transfers.last?.total,
           last.seconds - first.seconds > 0.05, last.bytes > first.bytes {
            recentSpeed = Double(last.bytes - first.bytes) * 8 / (last.seconds - first.seconds)
        } else if recentSpeed == nil, let rate = events.last?.observedBitrate, rate > 0 {
            recentSpeed = rate
        }
        return recentSpeed
    }
    private struct TransferTotal: Equatable {
        var bytes: Int64
        var seconds: Double
    }
    private var transfers: [(at: TimeInterval, total: TransferTotal)] = []
    private var recentSpeed: Double?
    /// The speed is judged over this many seconds of playback.
    private static let speedWindow: TimeInterval = 8

    /// `setForwardBuffer`; nil: AVPlayer's own choice.
    private var forwardBuffer: TimeInterval?

    public func setForwardBuffer(_ seconds: TimeInterval?) {
        forwardBuffer = seconds
        applyForwardBuffer()
    }

    /// `holdReadAhead`: another stream is opening and gets the bandwidth.
    private var readAheadHeld = false
    /// How far ahead a held stream still loads: what playback needs, not more. Lowering the
    /// preferred buffer keeps what is loaded and only stops loading further.
    static let heldForwardBuffer: TimeInterval = 5

    /// Without this, a stream being replaced went on downloading as deep as AVPlayer liked, sharing
    /// the connection with the paused stream about to take over, which then took over short of
    /// buffer and stalled (the spinner at a switch up).
    public func holdReadAhead(_ held: Bool) {
        readAheadHeld = held
        applyForwardBuffer()
    }

    private func applyForwardBuffer() {
        item?.preferredForwardBufferDuration = readAheadHeld ? Self.heldForwardBuffer : forwardBuffer ?? 0
    }

    /// For tests: the item's preferred forward buffer (0: AVPlayer's own).
    var preferredForwardBuffer: TimeInterval? { item?.preferredForwardBufferDuration }

    /// AVPlayer starts at a host time only without its stall avoidance; it comes back on once the
    /// stream is under way (`syncStartSettle`), so later stalls wait for buffer as usual.
    public func play(atHostTime hostTime: TimeInterval) -> Bool {
        guard let item, item.status == .readyToPlay, state == .paused else { return false }
        player.automaticallyWaitsToMinimizeStalling = false
        player.setRate(1, time: .invalid, atHostTime: CMTime(seconds: hostTime, preferredTimescale: 1_000_000_000))
        let settle = max(0, hostTime - CMClockGetTime(CMClockGetHostTimeClock()).seconds) + Self.syncStartSettle
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(settle))
            guard let self, self.item === item else { return }
            self.player.automaticallyWaitsToMinimizeStalling = true
        }
        return true
    }

    static let syncStartSettle: TimeInterval = 3

    public func mediaTime(atHostTime hostTime: TimeInterval) -> TimeInterval? {
        guard let timebase = item?.timebase else { return nil }
        let host = CMTime(seconds: hostTime, preferredTimescale: 1_000_000_000)
        let time = CMSyncConvertTime(host, from: CMClockGetHostTimeClock(), to: timebase)
        return time.isNumeric ? time.seconds : nil
    }

    /// `time` in seconds, or nil when AVFoundation has no valid time (it reports NaN then).
    nonisolated static func finiteSeconds(_ time: CMTime) -> TimeInterval? {
        guard time.isNumeric else { return nil }
        let seconds = time.seconds
        return seconds.isFinite ? seconds : nil
    }

    /// From the playing video track (a server conversion's HLS has no asset tracks to ask).
    public var frameDuration: TimeInterval? {
        guard let track = item?.tracks.first(where: { $0.assetTrack?.mediaType == .video }) else { return nil }
        let rate = track.currentVideoFrameRate
        return rate > 0 ? 1 / Double(rate) : nil
    }

    public var bufferedAhead: TimeInterval? {
        guard let item = player.currentItem else { return nil }
        let now = item.currentTime().seconds
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            let start = range.start.seconds, end = (range.start + range.duration).seconds
            if start <= now + 0.5, now <= end { return max(0, end - now) }
        }
        return 0
    }
    private let sidecarLoader: SidecarLoader
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "PlaybackKit.AVPlayer")

    public private(set) var state: PlayerState = .idle { didSet { if state != oldValue { continuation.yield(.state(state)) } } }
    #if os(tvOS)
    public private(set) var displayCriteria: AVDisplayCriteria?
    #endif
    public private(set) var currentTime: TimeInterval = 0
    public private(set) var duration: TimeInterval?
    public private(set) var availableAudioTracks: [Track] = []
    public private(set) var availableSubtitleTracks: [Track] = []
    public private(set) var chapters: [Chapter] = []
    public private(set) var selectedSubtitleTrack: TrackID?
    public private(set) var subtitleOffset: Double = 0
    public private(set) var currentSubtitle: SubtitleText? {
        didSet { if currentSubtitle != oldValue { continuation.yield(.subtitle(currentSubtitle)) } }
    }
    public let drawsSubtitles = false
    public let supportsAudioDelay = false
    /// An `AVPlayerLayer` on `player`, made on first use (letterboxed: `.resizeAspect`).
    public private(set) lazy var videoLayer: CALayer? = {
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        return layer
    }()

    private var item: AVPlayerItem?
    /// The load waiting for its item to be ready; `stop()` ends it.
    private var opening: ResumeOnce<Void>?
    private var audibleGroup: AVMediaSelectionGroup?
    private var legibleGroup: AVMediaSelectionGroup?
    private var audioOptions: [TrackID: AVMediaSelectionOption] = [:]
    private var legibleOptions: [TrackID: AVMediaSelectionOption] = [:]
    private var sidecars: [TrackID: SidecarSubtitle] = [:]
    /// Bumped by every subtitle selection: a sidecar that finishes downloading after a newer
    /// selection is dropped.
    private var subtitleSelection = 0
    private var activeTimeline: SubtitleTimeline?
    private var legibleOutput: AVPlayerItemLegibleOutput?
    /// Embedded subtitle changes waiting for their (offset) display time.
    private var scheduledSubtitles: [Task<Void, Never>] = []
    private var timeObserver: Any?
    private var cancellables: Set<AnyCancellable> = []
    private var notificationTokens: [NSObjectProtocol] = []

    /// - Parameter muted: tests play without sound.
    public init(muted: Bool = false, session: URLSession = .shared) {
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
        sidecarLoader = SidecarLoader(session: session)
        super.init()
        player.isMuted = muted
        // Track choices are ours (PlaybackSession applies the user's), not the system's.
        player.appliesMediaSelectionCriteriaAutomatically = false
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] time in
            guard let seconds = AVPlayerEngine.finiteSeconds(time) else { return }
            MainActor.assumeIsolated { self?.tick(seconds) }
        }
        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in MainActor.assumeIsolated { self?.timeControlChanged(status) } }
            .store(in: &cancellables)
    }

    isolated deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        continuation.finish()
    }

    // MARK: Loading

    public func load(_ source: PlayerSource, startAt: TimeInterval) async throws {
        stop()
        guard source.source.headers.isEmpty else {
            // AVURLAsset has no public way to add request headers; backends put credentials in the URL.
            throw fail(.unsupported("AVPlayer can't send request headers"))
        }
        state = .loading
        let asset = AVURLAsset(url: source.source.url)
        let item = AVPlayerItem(asset: asset)
        readAheadHeld = false
        item.preferredForwardBufferDuration = forwardBuffer ?? 0
        transfers = []
        recentSpeed = nil
        let output = AVPlayerItemLegibleOutput(mediaSubtypesForNativeRepresentation: [])
        output.suppressesPlayerRendering = true
        output.setDelegate(self, queue: .main)
        item.add(output)
        legibleOutput = output
        self.item = item
        observeEnd(of: item)
        player.replaceCurrentItem(with: item)

        var loadedChapters: [Chapter] = []
        do {
            try await waitUntilReady(item, timeout: Timeouts.load(for: source))
            let loadedDuration = try await asset.load(.duration).seconds
            duration = loadedDuration.isFinite ? loadedDuration : nil
            audibleGroup = try await asset.loadMediaSelectionGroup(for: .audible)
            legibleGroup = try await asset.loadMediaSelectionGroup(for: .legible)
            loadedChapters = await Self.chapters(of: asset, duration: duration)
        } catch let error as PlaybackError {
            throw fail(error)
        } catch is CancellationError {
            throw CancellationError()   // stopped or replaced while loading: not an engine failure
        } catch {
            throw fail(.cannotOpen(error.localizedDescription))
        }
        #if os(tvOS)
        // The asset's own criteria (frame rate, HDR10/Dolby Vision signalling), when the plan asks for
        // any. Loaded before the check below, so a stop() or newer load during the wait is noticed.
        let criteria = source.plan?.display != nil ? try? await asset.load(.preferredDisplayCriteria) : nil
        #endif
        guard self.item === item else { throw CancellationError() }   // replaced while loading: not an engine failure
        if let duration { continuation.yield(.duration(duration)) }
        #if os(tvOS)
        displayCriteria = criteria
        #endif
        chapters = loadedChapters
        buildTracks(sidecars: source.sidecarSubtitles)
        if let legibleGroup { item.select(nil, in: legibleGroup) }
        if startAt > 0 { await seek(to: startAt) }
        state = .paused
    }

    /// `timeout` nil: as long as the item takes to be ready or to fail (a server conversion).
    private func waitUntilReady(_ item: AVPlayerItem, timeout: Duration?) async throws {
        var observation: NSKeyValueObservation?
        defer {
            observation?.invalidate()
            opening = nil
        }
        try await ResumeOnce<Void>.wait(timeout: timeout, timeoutError: .openTimedOut) { once in
            opening = once
            observation = item.observe(\.status, options: [.initial, .new]) { item, _ in
                let status = item.status
                let message = item.error?.localizedDescription ?? "unknown error"
                Task { @MainActor in
                    switch status {
                    case .readyToPlay: once.resume()
                    case .failed: once.resume(throwing: PlaybackError.cannotOpen(message))
                    default: break
                    }
                }
            }
        }
    }

    private func buildTracks(sidecars sources: [SidecarSubtitle]) {
        audioOptions = [:]
        legibleOptions = [:]
        sidecars = [:]
        availableAudioTracks = (audibleGroup?.options ?? []).enumerated().map { index, option in
            let id = TrackID(rawValue: "audio-\(index)")
            audioOptions[id] = option
            return Track(id: id, kind: .audio, language: option.extendedLanguageTag ?? option.locale?.identifier,
                         title: option.displayName, isDefault: option == audibleGroup?.defaultOption)
        }
        var subtitles: [Track] = (legibleGroup?.options ?? []).filter(Self.isRealSubtitleTrack).enumerated().map { index, option in
            let id = TrackID(rawValue: "embedded-\(index)")
            legibleOptions[id] = option
            return Track(id: id, kind: .subtitle, language: option.extendedLanguageTag ?? option.locale?.identifier,
                         title: option.displayName, isDefault: option == legibleGroup?.defaultOption)
        }
        // Only formats the app can draw are offered (owner decision: no engine switch for subtitles).
        for sidecar in sources where SubtitlePolicy.isOffered(sidecar, on: .avPlayer) {
            sidecars[sidecar.trackID] = sidecar
            subtitles.append(Track(id: sidecar.trackID, kind: .subtitle, language: sidecar.language, title: sidecar.title,
                                   codec: sidecar.format, isExternal: true))
        }
        availableSubtitleTracks = subtitles
        continuation.yield(.tracksChanged)
    }

    /// AVFoundation adds options that aren't tracks in the file (verified on macOS 27): a "Forced"
    /// copy of every text track (only its forced lines), and on-device speech transcription
    /// ("English (US) Transcribed", no media subtype). Neither is offered. Forced-subtitle handling
    /// (M5) will use the backend's `forced` flag on real tracks instead.
    static func isRealSubtitleTrack(_ option: AVMediaSelectionOption) -> Bool {
        !option.mediaSubTypes.isEmpty && !option.hasMediaCharacteristic(.containsOnlyForcedSubtitles)
    }

    private func observeEnd(of item: AVPlayerItem) {
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        notificationTokens = [
            NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.state = .ended }
            },
            NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] notification in
                let message = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)?.localizedDescription ?? "playback stopped"
                MainActor.assumeIsolated { self?.state = .failed(.network(message)) }
            },
        ]
    }

    private func fail(_ error: PlaybackError) -> PlaybackError {
        Self.logger.error("Playback failed: \(String(describing: error), privacy: .public)")
        state = .failed(error)
        return error
    }

    // MARK: Transport

    public func play() {
        guard item != nil else { return }
        if state == .ended {
            Task { await seek(to: 0); player.play() }
        } else {
            player.play()
        }
    }

    public func playImmediately() {
        guard item != nil, state != .ended else { return play() }
        player.playImmediately(atRate: 1)
    }

    public var preciseTime: TimeInterval {
        let time = player.currentTime().seconds
        return item != nil && time.isFinite ? time : currentTime
    }

    /// Prerolls: the pipeline is primed, so playing starts without its usual start-up wait.
    public func prepareToPlay() async {
        guard let item, item.status == .readyToPlay, player.rate == 0 else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            // Called with false when interrupted (played, stopped, replaced): fine either way.
            player.preroll(atRate: 1) { _ in done.resume() }
        }
    }

    public func setHandoverMuted(_ muted: Bool) {
        player.volume = muted ? 0 : 1
    }

    /// Going back to 1 while not playing needs nothing: `play()` starts at the default rate, and
    /// setting `rate` here would start playback.
    public func setCatchUpRate(_ rate: Double) -> Bool {
        guard item != nil else { return false }
        if rate == 1, state != .playing { return true }
        guard state == .playing else { return false }
        player.rate = Float(rate)
        return true
    }

    public func pause() {
        player.pause()
        // Exactly where it stopped: the periodic time can be a few frames behind the picture.
        if item != nil, let now = Self.finiteSeconds(player.currentTime()) { currentTime = now }
    }

    public func seek(to time: TimeInterval) async {
        guard item != nil else { return }
        cancelScheduledSubtitles()
        // 90 kHz, the MPEG clock: 600 can't hold 23.976 fps frame times (1001/24000 s) exactly, so a
        // target on a frame boundary could round onto the frame before.
        let target = CMTime(seconds: max(0, time), preferredTimescale: 90_000)
        let finished = await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        // An interrupted seek (a newer one replaced it) or an item with no valid time yet leaves
        // currentTime where it was, rather than NaN, which would reach progress reports.
        let fallback = max(0, time)
        currentTime = finished ? Self.finiteSeconds(player.currentTime()) ?? fallback : fallback
        if state == .ended { state = .paused }
        updateSidecarSubtitle()
        continuation.yield(.seeked(currentTime))
    }

    public func stop() {
        // A load still waiting for its item ends now (it has no deadline for a server conversion).
        opening?.resume(throwing: CancellationError())
        opening = nil
        player.pause()
        player.volume = 1
        player.automaticallyWaitsToMinimizeStalling = true
        #if os(tvOS)
        displayCriteria = nil
        #endif
        cancelScheduledSubtitles()
        if let item, let legibleOutput { item.remove(legibleOutput) }
        player.replaceCurrentItem(with: nil)
        item = nil
        legibleOutput = nil
        audibleGroup = nil
        legibleGroup = nil
        activeTimeline = nil
        sidecarLoader.removeAll()
        selectedSubtitleTrack = nil
        availableAudioTracks = []
        availableSubtitleTracks = []
        chapters = []
        currentSubtitle = nil
        currentTime = 0
        duration = nil
        state = .idle
    }

    /// The file's chapter track (MP4/MOV), titles in the user's language where the file has several.
    /// A chapter track without a language ("und", as most muxers write it) matches no preferred
    /// language (verified on macOS 27): then the file's first chapter locale.
    private static func chapters(of asset: AVURLAsset, duration: TimeInterval?) async -> [Chapter] {
        var groups = (try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages)) ?? []
        if groups.isEmpty, let locale = try? await asset.load(.availableChapterLocales).first {
            groups = (try? await asset.loadChapterMetadataGroups(withTitleLocale: locale, containingItemsWithCommonKeys: [])) ?? []
        }
        var chapters: [Chapter] = []
        for (index, group) in groups.enumerated() {
            let start = group.timeRange.start.seconds
            guard start.isFinite else { continue }
            let end = group.timeRange.end.seconds.isFinite ? group.timeRange.end.seconds : (duration ?? start)
            var title: String?
            if let item = AVMetadataItem.metadataItems(from: group.items, filteredByIdentifier: .commonIdentifierTitle).first,
               let value = try? await item.load(.stringValue), !value.isEmpty {
                title = value
            }
            chapters.append(Chapter(index: index + 1, title: title, start: start, end: max(start, end), image: nil))
        }
        return chapters
    }

    private func tick(_ seconds: TimeInterval) {
        guard item != nil, seconds.isFinite else { return }
        currentTime = seconds
        continuation.yield(.time(seconds))
        updateSidecarSubtitle()
    }

    private func timeControlChanged(_ status: AVPlayer.TimeControlStatus) {
        guard item != nil, ![.loading, .idle, .ended].contains(state) else { return }
        if case .failed = state { return }
        switch status {
        case .playing: state = .playing
        case .paused: state = .paused
        case .waitingToPlayAtSpecifiedRate: state = .buffering
        @unknown default: break
        }
    }

    // MARK: Tracks

    public var selectedAudioTrack: TrackID? {
        guard let item, let audibleGroup,
              let option = item.currentMediaSelection.selectedMediaOption(in: audibleGroup) else { return nil }
        return audioOptions.first { $0.value == option }?.key
    }

    public func selectAudioTrack(_ id: TrackID?) {
        guard let item, let audibleGroup else { return }
        item.select(id.flatMap { audioOptions[$0] }, in: audibleGroup)
    }

    public func selectSubtitleTrack(_ id: TrackID?) async throws {
        guard let item else { return }
        subtitleSelection += 1
        let selection = subtitleSelection
        cancelScheduledSubtitles()
        currentSubtitle = nil
        activeTimeline = nil
        if let legibleGroup { item.select(nil, in: legibleGroup) }
        selectedSubtitleTrack = nil
        guard let id else { return }

        if let option = legibleOptions[id], let legibleGroup {
            item.select(option, in: legibleGroup)
        } else if let sidecar = sidecars[id] {
            let timeline = try await sidecarLoader.timeline(for: sidecar)
            // A newer selection (or another file) came while it downloaded: that one stands.
            guard selection == subtitleSelection, self.item === item else { return }
            activeTimeline = timeline
            updateSidecarSubtitle()
        } else {
            return
        }
        selectedSubtitleTrack = id
    }

    public func setSubtitleOffset(_ seconds: Double) {
        subtitleOffset = seconds
        // Embedded cues must arrive early enough to be shown up to `-seconds` before their time.
        legibleOutput?.advanceIntervalForDelegateInvocation = max(0, -seconds)
        updateSidecarSubtitle()
    }

    public func setAudioDelay(_ seconds: Double) {
        Self.logger.info("Audio delay isn't supported by AVPlayer; ignoring")
    }

    private func updateSidecarSubtitle() {
        guard let activeTimeline else { return }
        currentSubtitle = activeTimeline.text(at: currentTime, offset: subtitleOffset)
    }

    // MARK: Embedded subtitles

    fileprivate func received(_ strings: [String], at itemTime: TimeInterval) {
        guard selectedSubtitleTrack.map({ legibleOptions[$0] != nil }) == true else { return }
        let text = strings.isEmpty ? nil : SubtitleText(plain: strings.joined(separator: "\n"))
        let delay = itemTime + subtitleOffset - currentTime
        guard delay > 0.02 else { currentSubtitle = text; return }
        scheduledSubtitles.append(Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.currentSubtitle = text
        })
    }

    private func cancelScheduledSubtitles() {
        scheduledSubtitles.forEach { $0.cancel() }
        scheduledSubtitles = []
    }
}

extension AVPlayerEngine: AVPlayerItemLegibleOutputPushDelegate {
    public nonisolated func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
                                          nativeSampleBuffers nativeSamples: [Any], forItemTime itemTime: CMTime) {
        let lines = strings.map(\.string)
        let seconds = itemTime.seconds
        MainActor.assumeIsolated { received(lines, at: seconds) }
    }
}
