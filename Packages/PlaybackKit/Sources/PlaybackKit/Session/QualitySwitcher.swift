import CoreMedia
import Foundation
import MediaCore
import Observation
import os

/// Which stream the session plays: the original or one of the server's conversions.
///
/// - By hand: `select` restarts playback right where it is on the chosen stream, like a seek:
///   playback stops, the spinner shows, and the new stream plays once it is ready. Nothing of the
///   old stream's buffer is played out, and anything Auto prepared is dropped. Only Auto switches
///   in the background.
/// - Repeated stalls (`StallDetector`) offer a lower quality (`suggestedQuality`), or in Auto step down.
/// - Auto (`AutoQuality`) samples the player every second and switches by itself: seamlessly when
///   the buffer is long enough (a second player opens paused ahead and takes over at that point),
///   otherwise at once, the new stream opening where playback will be once it is open
///   (`OpenTimes`) and taking over in step when playback gets there.
///
/// Reopens run one at a time (`run`); a new one cancels the one under way and waits for it to
/// clean up.
///
/// Buffering follows the priority, high quality without stalls: the original (or a quality chosen
/// by hand) buffers as deep as the engine likes, to fill up while the network is good. A stream
/// Auto lowered buffers only `reactiveBuffer` ahead, so the player keeps downloading and the speed
/// it measures stays current, and Auto climbs back as soon as the connection recovers.
@MainActor
@Observable
final class QualitySwitcher {
    /// Original (direct play) or the server's conversion the user or a step-down chose.
    var quality: StreamQuality = .original
    /// Offered after repeated stalls: switch to this lower quality (not in Auto, which switches itself).
    private(set) var suggestedQuality: StreamQuality?
    /// Auto quality is on: the switcher picks the stream (`quality` is what it picked).
    private(set) var isAuto = false
    /// The stream being prepared for a seamless switch: loaded paused at the switch point, its
    /// layer shown under the current one. Becomes the player when playback reaches that point.
    var standbyPlayer: (any PlayerAdapter)?
    /// A quality chosen by hand that is still opening.
    var switchingTo: StreamQuality?

    @ObservationIgnored weak var host: (any QualitySwitchHost)?
    @ObservationIgnored let now: @MainActor () -> TimeInterval

    // Stalls
    @ObservationIgnored var stalls = StallDetector()
    @ObservationIgnored private var stallWatch: Task<Void, Never>?
    /// Last state seen, to tell a stall (playing → buffering) from opening or seeking.
    @ObservationIgnored var previousState: PlayerState = .idle

    // Auto
    @ObservationIgnored var auto = AutoQuality()
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var lastSeekAt: TimeInterval = -.infinity
    /// How long opening has been taking, for where a switch at once opens.
    @ObservationIgnored private(set) var openTimes = OpenTimes()
    /// Qualities that failed to open (the server too slow to start converting them, say), and until
    /// when Auto leaves them alone: retried every few seconds, each try started another conversion
    /// on a server that couldn't keep up.
    @ObservationIgnored private var failedQualities: [StreamQuality: TimeInterval] = [:]
    static let failedQualityCooldown: TimeInterval = 300

    /// The choices Auto may pick from now: not one that failed to open lately (the current one stays).
    private var autoChoices: [StreamQuality] {
        let time = now()
        return (host?.qualityChoices ?? []).filter { $0 == quality || (failedQualities[$0].map { time >= $0 } ?? true) }
    }

    private func openFailed(_ quality: StreamQuality, _ error: any Error) {
        guard !(error is CancellationError) else { return }
        failedQualities[quality] = now() + Self.failedQualityCooldown
        Self.logger.error("Auto quality: \(quality.id, privacy: .public) couldn't be opened; not trying it for \(Int(Self.failedQualityCooldown)) s")
    }

    // Reopening
    /// The reopen under way (`run`, `begin`): only one at a time.
    @ObservationIgnored private var switchTask: Task<Void, any Error>?
    @ObservationIgnored private var switchID = 0

    // Seamless switching
    struct PendingSwitch {
        let standby: StandbyStream
        var switchAt: TimeInterval
    }
    @ObservationIgnored var pending: PendingSwitch?
    @ObservationIgnored var preparing: Task<Void, any Error>?
    /// The quality `preparing` opens.
    @ObservationIgnored var preparingQuality: StreamQuality?
    /// Bumped by every preparation, so a cancelled one can't touch the state of a newer one.
    @ObservationIgnored private var preparationID = 0
    @ObservationIgnored var handover: Task<Void, Never>?
    /// The new stream is playing underneath, getting in step (`handOver`).
    @ObservationIgnored var isHandingOver = false

    /// After a seek the buffer is empty by design: Auto doesn't judge it for this long.
    static let seekGrace: TimeInterval = 10
    /// A switch inside the buffer needs at least this long to open the new stream (a Plex
    /// conversion took 5.8 s to open on the test server).
    static let minimumSeamlessLead: TimeInterval = 10
    static let maximumSeamlessLead: TimeInterval = 20
    /// Buffer kept in hand beyond the seamless lead, for the handover itself.
    static let seamlessMargin: TimeInterval = 3
    /// How far ahead a stream Auto lowered buffers: enough to ride out a dip and to switch up
    /// seamlessly (`minimumSeamlessLead` + `seamlessMargin`, and `AutoQuality.upBuffer`), short
    /// enough that downloading never stops for long.
    static let reactiveBuffer: TimeInterval = 20
    /// How far ahead of the playing stream a stream that opened late meets it: room for the seek.
    static let catchUpLead: TimeInterval = 2
    /// Seeks before giving up and taking the stream where it landed (a short jump back).
    static let catchUpAttempts = 4
    /// Longest spent seeking to meet the playing stream: no further try starts after this. A
    /// conversion's seek ahead waits for the server, and each try aimed further ahead, so a chase
    /// left alone delayed a switch chosen by hand by 20-40 s on Apple TV.
    static let catchUpBudget: TimeInterval = 3
    /// Added to the expected opening time when a switch at once opens ahead (`openTimes`).
    static let openMargin: TimeInterval = 1
    /// Left in the playing stream's buffer beyond where a switch at once opens.
    static let openBufferMargin: TimeInterval = 1
    /// What a prepared stream must have loaded past the switch point before it may take over:
    /// taking over with less, it ran dry right after the cut (the spinner at a switch up).
    static let handoverBuffer: TimeInterval = 4
    /// How often a prepared stream's buffer is checked while it fills.
    static let bufferCheck: Duration = .milliseconds(250)
    /// The playing stream this close to the switch point with the new one still short of
    /// `handoverBuffer`: the switch is given up (the playing stream plays on, Auto tries later).
    static let bufferGiveUpLead: TimeInterval = 1

    /// The last handover, for the stats overlay ("frame 21134 → 21135, +1 ms").
    var lastHandover: String?
    /// When the last seamless handover happened, to report any buffering right after it.
    @ObservationIgnored var handedOverAt: TimeInterval?
    @ObservationIgnored var bufferedAfterHandover = false
    /// How long after a handover buffering counts as the handover's fault (in the log).
    static let afterHandoverWatch: TimeInterval = 2

    static let logger = Logger(subsystem: AppLog.subsystem, category: "PlaybackKit.Quality")

    init(now: @escaping @MainActor () -> TimeInterval) {
        self.now = now
    }

    // MARK: Lifecycle

    /// A new file: back to the original, nothing under way.
    func reset(auto isAuto: Bool) {
        cancelSwitch()
        cancelPending()
        stallWatch?.cancel()
        stalls.reset()
        previousState = .idle
        suggestedQuality = nil
        quality = .original
        self.isAuto = isAuto
        auto = AutoQuality()
        lastSeekAt = -.infinity
        failedQualities = [:]
    }

    /// The session started straight on `quality` (`Preferences.startQuality`).
    func started(on quality: StreamQuality) {
        self.quality = quality
        auto.switched(at: now())
        applyForwardBuffer()
    }

    /// Starts sampling the player for Auto, once a second.
    func startTicking() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.autoQualityTick()
            }
        }
    }

    func stop() {
        stallWatch?.cancel()
        ticker?.cancel()
        cancelSwitch()
        cancelPending()
    }

    // MARK: Choosing

    /// Plays `quality` from the current position; Auto turns off.
    func select(_ quality: StreamQuality) async throws {
        isAuto = false
        try await run { [weak self] in try await self?.switchByHand(to: quality) }
    }

    /// Auto on (from the current stream) or off (staying on the current stream).
    func setAuto(_ on: Bool) {
        isAuto = on
        suggestedQuality = nil
        auto.switched(at: now())
        // Off: whatever Auto prepared goes. On: so does a quality chosen by hand that's still to come.
        if switchingTo != nil {
            cancelSwitch()
            cancelPending()
        } else if !on {
            cancelPending()
        }
        applyForwardBuffer()
        // Already stalled when Auto comes on: don't wait for another stall.
        if on { stepDownIfStalledOnASlowConnection() }
    }

    func dismissSuggestion() {
        suggestedQuality = nil
    }

    // MARK: Events

    func playerStateChanged(_ newState: PlayerState) {
        defer { previousState = newState }
        if newState == .buffering, let at = handedOverAt, now() - at <= Self.afterHandoverWatch { bufferedAfterHandover = true }
        if newState == .buffering, pending != nil, let player = host?.player { scheduleHandover(at: player.currentTime) }
        if newState == .buffering, previousState == .playing { stalledBeforeSeamlessSwitch() }
        if newState == .buffering, previousState == .playing, quality != host?.qualityChoices.last {
            stalls.bufferingStarted(at: now())
            stallWatch?.cancel()
            // Just past the length that counts as a stall.
            let wait = stalls.minimumStall + 0.2
            stallWatch = Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
                self?.checkStalls()
            }
        } else if previousState == .buffering, newState != .buffering {
            stallWatch?.cancel()
            if stalls.bufferingEnded(at: now()) { stallsCallForLowerQuality() }
        }
    }

    func timeChanged(_ time: TimeInterval) {
        if pending != nil { scheduleHandover(at: time) }
    }

    /// The position is about to move: a prepared switch no longer matches, and the empty buffer
    /// that follows is neither a stall nor a reason for Auto to step down. (A quality chosen by
    /// hand that is still opening starts from the seek's target: the session's restart sees to it.)
    func seekRequested(to time: TimeInterval) {
        stalls.seeked(at: now())
        lastSeekAt = now()
        cancelPending()
    }

    /// A handover due in the last second waits: it would start the new stream playing. One under
    /// way finishes, taking over paused.
    func paused() {
        guard !isHandingOver else { return }
        handover?.cancel()
        handover = nil
    }

    // MARK: Reopening, one at a time

    /// Runs one reopen (`work`) after cancelling any other one, and waits for it.
    func run(_ work: @escaping @MainActor () async throws -> Void) async throws {
        await settle()
        try await begin(work).value
        applyForwardBuffer()   // a reopen may have brought a new player
    }

    /// Cancels a reopen under way and waits until it has cleaned up, so the caller starts from a
    /// settled player.
    func settle() async {
        guard let running = switchTask else { return }
        cancelSwitch()
        _ = try? await running.value
    }

    /// For tests: waits until a reopen under way is done (or failed).
    func finishedSwitch() async { _ = try? await switchTask?.value }

    /// Starts a reopen at once, tracked in `switchTask` so Auto doesn't start another meanwhile.
    @discardableResult
    private func begin(_ work: @escaping @MainActor () async throws -> Void) -> Task<Void, any Error> {
        switchID += 1
        let id = switchID
        let task = Task { [weak self] in
            defer { if let self, self.switchID == id { self.switchTask = nil } }
            try await work()
        }
        switchTask = task
        return task
    }

    /// Cancels a reopen under way; it cleans up after itself (its player and conversion stop).
    private func cancelSwitch() {
        switchTask?.cancel()
        switchTask = nil
        switchID += 1
    }

    /// A quality chosen by hand: restarts right where playback is, like a seek (`QualitySwitchHost.restart`).
    /// A switch Auto prepared is dropped. Throws if it can't be opened, the current stream then
    /// carrying on from where it paused.
    private func switchByHand(to quality: StreamQuality) async throws {
        guard let host, host.player != nil else { return }
        Self.logger.info("Quality \(quality.id, privacy: .public) chosen: restarting here")
        cancelPending()
        suggestedQuality = nil
        stalls.reset()
        switchingTo = quality
        defer { if switchingTo == quality { switchingTo = nil } }
        try await host.restart(at: quality)
        self.quality = quality
    }

    /// Auto, at once: reopens at `quality` where playback will be once the new stream is open
    /// (`openLead`), and takes over in step when playback gets there.
    private func switchNow(to quality: StreamQuality) async throws {
        guard let host, let player = host.player else { return }
        cancelPending()
        suggestedQuality = nil
        stalls.reset()
        let opening: TimeInterval
        do {
            opening = try await host.reopen(at: quality, from: player.currentTime + openLead(for: quality, on: player))
        } catch {
            openFailed(quality, error)
            throw error
        }
        openTimes.record(opening, for: timing(quality))
        self.quality = quality
        applyForwardBuffer()
    }

    /// How far ahead of `player` a switch at once opens: where it will have got to by the time the
    /// new stream is open, within what it has buffered (it plays on meanwhile). None when it isn't
    /// playing, or its buffer is unknown.
    func openLead(for quality: StreamQuality, on player: any PlayerAdapter) -> TimeInterval {
        guard player.state == .playing, let buffered = player.bufferedAhead, buffered.isFinite else { return 0 }
        return max(0, min(openTimes.expected(for: timing(quality)) + Self.openMargin, buffered - Self.openBufferMargin))
    }

    /// Opening times are kept for files and for conversions: a downloaded copy opens like the original.
    private func timing(_ quality: StreamQuality) -> StreamQuality {
        host?.isDirect(quality) == true ? .original : quality
    }

    /// The playing stream is the downloaded copy: on the device, it never runs dry.
    private var playsDownload: Bool { quality == host?.downloadedQuality }

    /// What the connection carries: as the playing stream measures it, or for a downloaded copy
    /// (no network used), as last measured on this server.
    private var connectionSpeed: Double? {
        playsDownload ? host?.networkEstimate : host?.player?.networkSpeed
    }

    /// Short while Auto has lowered the stream, the engine's own (deep) otherwise.
    func applyForwardBuffer() {
        host?.player?.setForwardBuffer(isAuto && host?.isDirect(quality) == false ? Self.reactiveBuffer : nil)
    }

    // MARK: Stalls

    /// Counts a stall still going on. Internal so tests can drive it.
    func checkStalls() {
        if stalls.check(at: now()) { return stallsCallForLowerQuality() }
        stepDownIfStalledOnASlowConnection()
    }

    /// Auto: one stall past `StallDetector.minimumStall` on a connection slower than the stream
    /// needs (or not measured) is enough to step down, rather than the two the detector wants.
    /// Auto's own samples only judge a stream that is playing, so a stream that had already run
    /// dry when Auto came on stayed stuck, buffering, until it stalled a second time. A stall
    /// with the speed to spare (a server hiccup) still waits for the second.
    private func stepDownIfStalledOnASlowConnection() {
        guard isAuto, let host, stalls.isStalled(at: now()) else { return }
        let speed = connectionSpeed
        if let speed, speed > 0, let needed = AutoQuality.needed(quality, fileBitrate: host.fileBitrate, downloaded: host.downloadedQuality),
           speed >= needed {
            return
        }
        let measured = speed.map { String(format: "%.1f Mbps", $0 / 1_000_000) } ?? "not measured"
        Self.logger.info("Auto quality: stalled on \(self.quality.id, privacy: .public) with the connection at \(measured, privacy: .public): stepping down now")
        stallsCallForLowerQuality()
    }

    private func stallsCallForLowerQuality() {
        guard let host else { return }
        guard isAuto else { return suggestStepDown() }
        auto.downloaded = host.downloadedQuality
        guard switchTask == nil,
              let lower = auto.stalled(at: now(), current: quality, choices: autoChoices,
                                       fileBitrate: host.fileBitrate, speed: connectionSpeed) else { return }
        begin { [weak self] in try await self?.switchNow(to: lower) }
    }

    /// The best lower quality, by the same rule Auto steps down by (`AutoQuality.lower`).
    private func suggestStepDown() {
        auto.downloaded = host?.downloadedQuality
        guard let host,
              let lower = auto.lower(than: quality, choices: host.qualityChoices, fileBitrate: host.fileBitrate,
                                     speed: connectionSpeed.flatMap { $0 > 0 ? $0 : nil }) else { return }
        suggestedQuality = lower
        Self.logger.info("Repeated stalls: offering \(lower.id, privacy: .public) kbps")
    }

    // MARK: Auto

    /// One second of Auto: sample the player, maybe start a switch. Internal for tests.
    func autoQualityTick() {
        guard isAuto, let host, let player = host.player, pending == nil, preparing == nil, switchTask == nil,
              now() - lastSeekAt >= Self.seekGrace else { return }
        let buffered = playsDownload ? .infinity : player.bufferedAhead
        let sample = AutoQuality.Sample(time: now(), isPlaying: player.state == .playing,
                                        bufferedAhead: buffered, networkSpeed: connectionSpeed)
        auto.downloaded = host.downloadedQuality
        guard case let .switchTo(target, urgent) = auto.decide(sample, current: quality, choices: autoChoices,
                                                                fileBitrate: host.fileBitrate) else { return }
        let buffer = buffered ?? 0
        Self.logger.info("Auto quality: \(self.quality.id, privacy: .public) → \(target.id, privacy: .public) (buffer \(Int(buffer.isFinite ? buffer : 999)) s)")
        if urgent || buffer < Self.minimumSeamlessLead + Self.seamlessMargin {
            begin { [weak self] in try await self?.switchNow(to: target) }
        } else {
            prepareSeamlessSwitch(to: target, lead: min(Self.maximumSeamlessLead, buffer - Self.seamlessMargin))
        }
    }

    // MARK: Seamless switching

    /// For tests: waits until a seamless switch being prepared is ready (or failed).
    func preparedSwitch() async { _ = await preparing?.result }
    var pendingSwitchPoint: TimeInterval? { pending?.switchAt }
    /// For tests: the prepared standby's events.
    var pendingStandbyEvents: StandbyEvents? { pending?.standby.events }

    /// The playing stream ran dry while a seamless switch was on its way: still opening, or
    /// waiting for a point more than a second off (`scheduleHandover` takes one closer). Its
    /// read-ahead is held for the new stream, so left alone it stays starved and frozen (the
    /// first stall doesn't count as repeated, and Auto waits for the switch). The switch happens
    /// now instead, from where playback stopped; by hand (Auto off), the read-ahead is released.
    private func stalledBeforeSeamlessSwitch() {
        guard handover == nil,
              let target = pending?.standby.quality ?? (preparing != nil ? preparingQuality : nil) else { return }
        guard isAuto, switchTask == nil else {
            host?.player?.holdReadAhead(false)
            return
        }
        Self.logger.info("Ran dry before the seamless switch to \(target.id, privacy: .public): switching now")
        begin { [weak self] in try await self?.switchNow(to: target) }
    }

    /// Opens `quality` on a second player, paused `lead` seconds ahead; `scheduleHandover` swaps
    /// to it when playback gets there. The current stream keeps playing meanwhile, without reading
    /// ahead so the new one gets the bandwidth.
    ///
    /// Cancelled by `cancelPending`: after every wait it checks, and it only ever clears state that
    /// is still its own, so a newer preparation is never disturbed.
    func prepareSeamlessSwitch(to quality: StreamQuality, lead: TimeInterval) {
        prepare(quality, lead: lead)
    }

    /// The preparation itself (`preparing`), which throws if the stream can't be opened (Auto then
    /// waits before trying again).
    @discardableResult
    private func prepare(_ quality: StreamQuality, lead: TimeInterval) -> Task<Void, any Error> {
        guard let host, let player = host.player else { return Task {} }
        let switchAt = player.currentTime + max(Self.minimumSeamlessLead, lead)
        player.holdReadAhead(true)
        preparationID += 1
        preparingQuality = quality
        let id = preparationID
        let task = Task { [weak self] in
            guard let self else { return }
            let isCurrent = { !Task.isCancelled && self.preparationID == id }
            defer { if self.preparationID == id { self.preparing = nil } }
            var created: (any PlayerAdapter)?
            var standby: StandbyStream?
            do {
                let started = ContinuousClock.now
                let opened = try await host.openStandby(quality, at: switchAt) { player in
                    created = player
                    if isCurrent() { self.standbyPlayer = player }
                }
                standby = opened
                self.openTimes.record((ContinuousClock.now - started) / .seconds(1), for: self.timing(quality))
                guard isCurrent(), self.standbyPlayer === opened.player, let current = host.player else {
                    throw CancellationError()
                }
                // Where it actually landed, which a keyframe seek may have moved.
                var at = opened.player.currentTime
                // Opening took longer than the lead: meet the playing stream ahead of where it is now.
                if current.currentTime > at - 0.5 {
                    at = try await Self.meetAhead(opened.player, of: current)
                    guard isCurrent() else { throw CancellationError() }
                }
                opened.player.setHandoverMuted(true)
                await opened.player.prepareToPlay()
                guard isCurrent() else { throw CancellationError() }
                try await Self.waitForBuffer(opened.player, past: at, current: current, isCurrent: isCurrent)
                self.pending = PendingSwitch(standby: opened, switchAt: at)
            } catch {
                if let standby { host.discard(standby) }
                if let created, self.standbyPlayer === created { self.standbyPlayer = nil }
                // Cancelled: `cancelPending` already released the read-ahead.
                guard self.preparationID == id, !Task.isCancelled else { throw error }
                Self.logger.error("Couldn't prepare \(quality.id, privacy: .public): \(String(describing: error), privacy: .public)")
                if !(error is HandoverError) { self.openFailed(quality, error) }
                host.player?.holdReadAhead(false)
                self.auto.switched(at: self.now())   // wait before trying again
                throw error
            }
        }
        preparing = task
        return task
    }
}
