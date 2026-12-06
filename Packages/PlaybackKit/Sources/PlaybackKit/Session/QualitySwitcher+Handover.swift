import CoreMedia
import Foundation
import MediaCore
import Observation
import os

// Handing playback from one stream to the next: buffering, meeting ahead, getting in step.
extension QualitySwitcher {
    enum HandoverError: Error, Equatable {
        /// The new stream hadn't loaded `handoverBuffer` past the point by the time playback got there.
        case notBuffered(TimeInterval)
    }

    /// Waits until `next` (paused at `point`) has loaded `handoverBuffer` past it, so it doesn't run
    /// dry right after taking over. An engine that can't tell its buffer is taken as it is. Throws
    /// `HandoverError.notBuffered` if `current` gets within `bufferGiveUpLead` of the point first.
    static func waitForBuffer(_ next: any PlayerAdapter, past point: TimeInterval, current: any PlayerAdapter,
                              isCurrent: () -> Bool) async throws {
        while let buffered = next.bufferedAhead, buffered < handoverBuffer {
            guard current.preciseTime < point - bufferGiveUpLead else {
                logger.error("Quality switch: the new stream has only \(buffered, format: .fixed(precision: 1)) s loaded at the switch point; not switching")
                throw HandoverError.notBuffered(buffered)
            }
            try await Task.sleep(for: bufferCheck)
            guard isCurrent() else { throw CancellationError() }
        }
    }

    /// Seeks `next` (paused, opened late) ahead of `current`, which plays on meanwhile, and returns
    /// where it landed. A conversion's seek can take seconds (the server converts ahead to get
    /// there): each try aims further ahead by what the last one took, until it lands ahead.
    static func meetAhead(_ next: any PlayerAdapter, of current: any PlayerAdapter) async throws -> TimeInterval {
        var lead = catchUpLead
        let began = ContinuousClock.now
        for attempt in 1...catchUpAttempts {
            let target = current.preciseTime + lead
            let started = ContinuousClock.now
            await next.seek(to: target)
            try Task.checkCancellation()
            let took = (ContinuousClock.now - started) / .seconds(1)
            logger.info("Quality switch: new stream sought to \(target, format: .fixed(precision: 2)) s in \(took, format: .fixed(precision: 2)) s, landed at \(next.currentTime, format: .fixed(precision: 2)) s; playing stream at \(current.currentTime, format: .fixed(precision: 2)) s")
            guard current.state == .playing, current.preciseTime > next.currentTime - 0.05,
                  attempt < catchUpAttempts, ContinuousClock.now - began < .seconds(catchUpBudget) else { break }
            lead = took * 1.5 + catchUpLead
        }
        return next.currentTime
    }

    /// How close the new stream must be to the old one to take over: a quarter of a frame at
    /// 60 fps (12 ms, the old figure, is most of a frame there).
    static let inStep: TimeInterval = 0.004
    /// Catch-up rate per second of drift, and the most it moves from 1 (muted, so no pitch to hear).
    static let catchUpGain = 4.0
    static let maximumCatchUp = 0.2
    /// When the new stream can't change rate (passthrough audio), the old one, which is heard,
    /// is nudged instead: by little enough that the pitch-preserving stretch isn't noticed.
    static let maximumAudibleCatchUp = 0.05
    /// A drift this large isn't caught up by rate: the new stream takes over where it is.
    static let maximumCatchUpDrift: TimeInterval = 1
    /// Longest the new stream plays underneath before taking over, in step or not.
    static let handoverTimeout: TimeInterval = 2.5

    /// From a time event: in the last second before the switch point, starts the handover at the
    /// point itself (timed from the old stream's clock, not the next time event).
    ///
    /// The old stream, its read-ahead held, may run dry just before the point: buffering, it sends
    /// no time events, so a stall reports here too, and the new stream (which has the data) takes
    /// over at once.
    func scheduleHandover(at time: TimeInterval) {
        guard let pending, handover == nil, let old = host?.player,
              old.state == .playing || old.state == .buffering else { return }
        let remaining = pending.switchAt - max(time, old.preciseTime)
        guard remaining <= 1 else { return }
        // Playing: wakes a little early, to start the new stream at the point on the old one's clock.
        let wait = old.state == .playing ? max(0, remaining - Self.syncStartLead) : 0
        handover = Task { [weak self] in
            if wait > 0.002 {
                try? await Task.sleep(until: .now + .seconds(wait), tolerance: .zero)
            }
            guard let self, !Task.isCancelled else { return }
            await self.handOver()
        }
    }

    /// The handover, as Netflix-style players do it: the new stream starts playing underneath the
    /// old one, muted, and is nudged into step with it (playing a little faster or slower). Only
    /// then does it take over, sound and picture in the same instant, so all that changes on
    /// screen is the quality. The old stream stays visible and audible throughout, so the start-up
    /// of the new one (AVPlayer's few frames to get going) is never seen.
    private func handOver() async {
        guard let pending, let host, let old = host.player else { return }
        let next = pending.standby.player
        let isCurrent = { [weak self] in !Task.isCancelled && self?.pending?.standby.player === next }
        guard old.state == .playing else {
            // The old stream stalled (or paused) short of the switch point: the new one goes back
            // to where it stopped, rather than taking over ahead of it and skipping what's between.
            isHandingOver = true
            let stoppedAt = old.preciseTime
            if next.currentTime - stoppedAt > Self.inStep {
                Self.logger.info("Quality handover: old stream stopped \(Int(((next.currentTime - stoppedAt) * 1000).rounded())) ms short of the point; meeting it there")
                await next.seek(to: stoppedAt)
                guard isCurrent() else { return }
            }
            return completeSwitch()
        }
        isHandingOver = true
        let started = await Self.startInStep(next, with: old, isCurrent: isCurrent)
        guard isCurrent() else { return }
        let step = await Self.getInStep(next, with: old, alreadyStarted: started, isCurrent: isCurrent)
        guard isCurrent() else { return }
        Self.logHandover(step.drift)
        guard old.state == .playing else { return completeSwitch() }   // stalled or paused meanwhile
        guard next.state == .playing, step.inStep else {
            // Taking over now would show the new stream starting (buffering) or a jump in time.
            // The old stream plays on, its read-ahead released; Auto tries again later.
            Self.logger.error("Quality handover given up: the new stream (\(next.engine.rawValue, privacy: .public)) \(next.state == .playing ? "didn't get in step" : "never started playing", privacy: .public) with the old (\(old.engine.rawValue, privacy: .public)), \(step.drift.map { String(format: "%+.1f ms", $0 * 1000) } ?? "no drift measured", privacy: .public), started \(started ? "on the old clock" : "at once", privacy: .public); staying on \(self.quality.id, privacy: .public)")
            lastHandover = "given up (\(next.state == .playing ? "not in step" : "didn't start"))"
            cancelPending()
            auto.switched(at: now())
            return
        }
        await cut(from: old, to: next, drift: step.drift, isCurrent: isCurrent)
    }

    /// Takes over at a frame boundary: through the view's display link, at the refresh where the
    /// old stream moves to its next frame and the new stream (in step, a hair ahead) shows that
    /// same frame. Without a view, or engines that can't tell their media time, at once.
    private func cut(from old: any PlayerAdapter, to next: any PlayerAdapter, drift: TimeInterval?,
                     isCurrent: @escaping () -> Bool) async {
        let frameDuration = old.frameDuration ?? next.frameDuration
        let now = Self.hostNow()
        guard let cutter = host?.displayCutter, let frameDuration,
              old.mediaTime(atHostTime: now) != nil, next.mediaTime(atHostTime: now) != nil else {
            return finishCut(frames: nil, drift: drift)
        }
        var frameCut = FrameCut(frameDuration: frameDuration)
        let done = await cutter.cut(timeout: Self.cutTimeout, when: { target in
            frameCut.isCut(old: old.mediaTime(atHostTime: target), new: next.mediaTime(atHostTime: target))
        }, perform: { [weak self] in
            guard let self, isCurrent() else { return false }
            self.finishCut(frames: frameCut.cutFrames, drift: drift)
            return true
        })
        // No refresh qualified (the view gone, say): at once, as without a view.
        if !done, isCurrent() { finishCut(frames: nil, drift: drift) }
    }

    /// Longest the cut waits for a frame boundary (a few frames at 24 fps).
    static let cutTimeout: TimeInterval = 0.5

    private func finishCut(frames: (old: Int, new: Int)?, drift: TimeInterval?) {
        let ms = drift.map { String(format: "%+.1f ms", $0 * 1000) } ?? "drift unknown"
        if let frames {
            Self.logger.info("Quality handover: cut at a frame boundary, old frame \(frames.old) → new frame \(frames.new), \(ms, privacy: .public)")
            lastHandover = "frame \(frames.old) → \(frames.new), \(ms)"
        } else {
            lastHandover = "at once, \(ms)"
        }
        completeSwitch()
        watchAfterHandover()
    }

    /// Logs whether the session buffered within `afterHandoverWatch` of the handover: it never should.
    private func watchAfterHandover() {
        handedOverAt = now()
        bufferedAfterHandover = false
        let watched = handedOverAt
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.afterHandoverWatch))
            guard let self, self.handedOverAt == watched else { return }
            if self.bufferedAfterHandover {
                Self.logger.error("Quality handover: the new stream buffered within \(Int(Self.afterHandoverWatch)) s of taking over")
                self.lastHandover = (self.lastHandover ?? "") + ", then buffered"
            } else {
                Self.logger.info("Quality handover: no buffering after taking over")
            }
            self.handedOverAt = nil
        }
    }

    static func hostNow() -> TimeInterval { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    static func logHandover(_ drift: TimeInterval?) {
        if let drift {
            logger.info("Quality handover: \(Int((drift * 1000).rounded())) ms apart at the swap")
        } else {
            logger.info("Quality handover: the new stream never started")
        }
    }

    /// How long before the switch point the handover wakes, to start the new stream on time.
    static let syncStartLead: TimeInterval = 0.25
    /// A synchronized start this close (or already past) is too late to arrange: started at once.
    static let syncStartMinimumLead: TimeInterval = 0.03

    /// Starts `next` (paused at the switch point) at the very instant the old stream's clock gets
    /// there, from both engines' clocks (`play(atHostTime:)`), so it starts in step instead of a
    /// start-up's worth apart (89 ms seen on Apple TV, more than the rate nudge could make up).
    /// Returns true once it has started; false when the engines can't, the moment has passed, or
    /// it's cancelled. Without a synchronized start it waits for the point itself, so the caller's
    /// immediate start isn't early.
    static func startInStep(_ next: any PlayerAdapter, with old: any PlayerAdapter,
                            isCurrent: () -> Bool) async -> Bool {
        next.setHandoverMuted(true)
        let now = hostNow()
        let point = next.preciseTime
        if let oldNow = old.mediaTime(atHostTime: now), old.state == .playing {
            let startAt = now + (point - oldNow)
            if startAt - now >= syncStartMinimumLead, next.play(atHostTime: startAt) {
                logger.info("Quality handover: new stream starts at \(point, format: .fixed(precision: 3)) s in \(Int(((startAt - now) * 1000).rounded())) ms, on the old stream's clock")
                // Underneath until a few frames after it has started.
                try? await Task.sleep(for: .seconds(startAt - now + 0.1))
                return isCurrent()
            }
        }
        // Without it: play at the point itself.
        let remaining = point - old.preciseTime
        if remaining > 0.002, old.state == .playing {
            try? await Task.sleep(until: .now + .seconds(min(remaining, syncStartLead + 0.05)), tolerance: .zero)
        }
        return false
    }

    /// How `getInStep` ended.
    struct StepResult: Equatable {
        /// How far `next` was ahead of `old` last (nil: `next` never started playing).
        var drift: TimeInterval?
        /// Within `inStep` of where it should be.
        var inStep = false
    }

    /// `next` minus `old`, read for the same instant: from their clocks' media time when both can
    /// tell (`measured`), else their `preciseTime`s, read one after the other.
    static func offset(of next: any PlayerAdapter, from old: any PlayerAdapter) -> (offset: TimeInterval, measured: Bool) {
        let now = hostNow()
        if let newTime = next.mediaTime(atHostTime: now), let oldTime = old.mediaTime(atHostTime: now) {
            return (newTime - oldTime, true)
        }
        return (next.preciseTime - old.preciseTime, false)
    }

    /// Starts `next` (paused, loaded at about where `old` is) playing underneath `old`, muted, and
    /// nudges it into step: playing it a little faster or slower, or, when it can't change rate
    /// (passthrough audio), the old one instead. Measured from the engines' clocks, it aims a
    /// quarter-frame window just ahead (0 to `inStep`): at the cut the new stream must not still be
    /// on the frame the old one just left. Ends once in step, too far apart to catch up, `old`
    /// stopped playing, or after `handoverTimeout`. Both play at rate 1 again afterwards, except
    /// `next` while it is still muted (the caller sets 1 when it takes over).
    static func getInStep(_ next: any PlayerAdapter, with old: any PlayerAdapter, alreadyStarted: Bool = false,
                          isCurrent: () -> Bool) async -> StepResult {
        next.setHandoverMuted(true)
        if !alreadyStarted || next.state != .playing { next.playImmediately() }
        let deadline = ContinuousClock.now + .seconds(handoverTimeout)
        var result = StepResult()
        var nudgingOld = false
        defer { if nudgingOld { _ = old.setCatchUpRate(1) } }
        while ContinuousClock.now < deadline {
            // Paused or stalled meanwhile: the new stream takes over now (it has the data).
            guard old.state == .playing else { break }
            if next.state == .playing {
                let (offset, measured) = Self.offset(of: next, from: old)
                result.drift = offset
                let error = offset - (measured ? inStep / 2 : 0)
                if abs(error) <= (measured ? inStep / 2 : inStep) {
                    result.inStep = true
                    break
                }
                if abs(offset) > maximumCatchUpDrift { break }
                if !nudgingOld, next.setCatchUpRate(1 - max(-maximumCatchUp, min(maximumCatchUp, error * catchUpGain))) {
                    // The new stream catches up.
                } else if old.setCatchUpRate(1 + max(-maximumAudibleCatchUp, min(maximumAudibleCatchUp, error * catchUpGain))) {
                    nudgingOld = true
                } else {
                    break
                }
            }
            try? await Task.sleep(for: .milliseconds(5))
            guard isCurrent() else { break }
        }
        return result
    }

    /// The standby takes over from the switch point (playing, unless the user paused).
    func completeSwitch() {
        guard let pending, let host, let old = host.player else { return }
        self.pending = nil
        handover?.cancel()
        handover = nil
        isHandingOver = false
        let standby = pending.standby
        host.install(standby, play: old.state != .paused)
        standbyPlayer = nil
        quality = standby.quality
        if switchingTo == standby.quality { switchingTo = nil }
        previousState = standby.player.state
        stalls.reset()
        applyForwardBuffer()
        Self.logger.info("Auto quality: now on \(self.quality.id, privacy: .public)")
    }

    /// Drops a seamless switch being prepared or waiting for its point.
    func cancelPending() {
        let hadSwitch = pending != nil || preparing != nil || standbyPlayer != nil
        preparing?.cancel()
        preparing = nil
        preparingQuality = nil
        handover?.cancel()
        handover = nil
        isHandingOver = false
        if let pending {
            host?.discard(pending.standby)
        } else {
            standbyPlayer?.stop()
        }
        if hadSwitch { host?.player?.holdReadAhead(false) }
        pending = nil
        standbyPlayer = nil
        switchingTo = nil
    }
}
