import Foundation
import MediaCore

/// Auto quality: picks the stream the connection can keep up with, early enough that the switch
/// happens while the buffer still covers it (so playback never stops), and climbs back up when
/// the connection allows. Pure: one `decide` per second of samples.
///
/// The buffer drains at `1 - speed / needed` seconds per second of playback. When that would empty
/// it within `drainHorizon` (or it is already low), step down to what fits `fitShare` of the speed.
/// Step up, straight to the best stream the speed carries with room to spare, once it has stayed
/// that fast for `upHold`. (Lowered streams keep a short buffer, `QualitySwitcher.reactiveBuffer`,
/// so the player keeps downloading and the speed stays current: the climb starts within seconds
/// of the connection recovering.)
public struct AutoQuality: Sendable, Equatable {
    public enum Decision: Sendable, Equatable {
        case stay
        /// `urgent`: the buffer is nearly gone, switch now even if it can't be seamless.
        case switchTo(StreamQuality, urgent: Bool)
    }

    public struct Sample: Sendable, Equatable {
        public var time: TimeInterval
        public var isPlaying: Bool
        /// Seconds downloaded ahead (`.infinity`: the rest of the file); nil unknown.
        public var bufferedAhead: TimeInterval?
        /// Bits per second; nil unknown.
        public var networkSpeed: Double?

        public init(time: TimeInterval, isPlaying: Bool, bufferedAhead: TimeInterval?, networkSpeed: Double?) {
            self.time = time
            self.isPlaying = isPlaying
            self.bufferedAhead = bufferedAhead
            self.networkSpeed = networkSpeed
        }
    }

    /// Step down when the buffer would run out within this many seconds.
    public var drainHorizon: TimeInterval = 90
    /// …for this many samples in a row (one bad second is noise).
    public var downSamples = 5
    /// Below this the switch is urgent.
    public var lowBuffer: TimeInterval = 8
    /// A lower stream must fit this share of the measured speed.
    public var fitShare = 0.7
    /// Step up when the speed has been this many times what the higher stream needs…
    public var upMargin = 1.6
    /// …for this long, with at least this much buffered (below the lowered streams' short buffer,
    /// and the least a seamless switch needs: `QualitySwitcher.minimumSeamlessLead` +
    /// `seamlessMargin`; with less, a climb would switch at once instead).
    public var upHold: TimeInterval = 5
    public var upBuffer: TimeInterval = 13
    /// No step up this soon after any switch.
    public var settle: TimeInterval = 10

    /// The step downloaded to this device: it needs no connection, so it is the floor Auto falls
    /// back to and never steps down from.
    public var downloaded: StreamQuality?

    private var draining = 0
    private var fastSince: TimeInterval?
    private var lastSwitch: TimeInterval = -.infinity

    public init() {}

    /// The best stream to start on, for a connection measured at `estimate` bits per second: the
    /// highest choice needing at most `startShare` of it, else the lowest (0: too slow to measure).
    /// Without an estimate, the first choice.
    public static func startQuality(estimate: Double?, choices: [StreamQuality], fileBitrate: Int?,
                                    downloaded: StreamQuality? = nil, startShare: Double = 0.75) -> StreamQuality {
        guard let first = choices.first else { return .original }
        guard let estimate else { return first }
        // Too slow to measure at all: the lowest.
        guard estimate > 0 else { return choices.last ?? first }
        let fits = { (quality: StreamQuality) in
            (needed(quality, fileBitrate: fileBitrate, downloaded: downloaded) ?? .infinity) <= estimate * startShare
        }
        return choices.first { quality in
            // An original of unknown bitrate: start on it when the connection carries the best
            // conversion (Auto corrects if it can't keep up), not on one too slow even for that.
            if quality.isOriginal, fileBitrate == nil {
                return choices.first { !$0.isOriginal }.map(fits) ?? true
            }
            return fits(quality)
        } ?? choices.last ?? first
    }

    /// What the current stream needs, in bits per second: nothing for the downloaded step.
    static func needed(_ quality: StreamQuality, fileBitrate: Int?, downloaded: StreamQuality? = nil) -> Double? {
        if quality == downloaded { return 0 }
        return (quality.maxBitrate ?? fileBitrate).map { Double($0) * 1000 }
    }

    public mutating func decide(_ sample: Sample, current: StreamQuality, choices: [StreamQuality], fileBitrate: Int?) -> Decision {
        guard sample.isPlaying, let speed = sample.networkSpeed, speed > 0,
              let needed = Self.needed(current, fileBitrate: fileBitrate, downloaded: downloaded) else {
            draining = 0
            fastSince = nil
            return .stay
        }
        let buffer = sample.bufferedAhead ?? 0

        // Down: the buffer is going to run out.
        let drain = 1 - speed / needed
        let emptyIn = drain > 0 ? buffer / drain : .infinity
        if buffer.isFinite, emptyIn < drainHorizon || buffer < lowBuffer, drain > 0 {
            draining += 1
            fastSince = nil
            let urgent = buffer < lowBuffer
            guard urgent || draining >= downSamples, let lower = lower(than: current, choices: choices, fileBitrate: fileBitrate, speed: speed) else {
                return .stay
            }
            draining = 0
            lastSwitch = sample.time
            return .switchTo(lower, urgent: urgent)
        }
        draining = 0

        // Up: to the best that fits with room to spare, once things have settled.
        guard buffer >= upBuffer, sample.time - lastSwitch >= settle,
              let higher = higher(than: current, choices: choices, fileBitrate: fileBitrate, speed: speed) else {
            fastSince = nil
            return .stay
        }
        let since = fastSince ?? sample.time
        fastSince = since
        guard sample.time - since >= upHold else { return .stay }
        fastSince = nil
        lastSwitch = sample.time
        return .switchTo(higher, urgent: false)
    }

    /// A stall (the buffer ran dry): step down now.
    public mutating func stalled(at time: TimeInterval, current: StreamQuality, choices: [StreamQuality], fileBitrate: Int?,
                                 speed: Double?) -> StreamQuality? {
        guard let lower = lower(than: current, choices: choices, fileBitrate: fileBitrate, speed: speed) else { return nil }
        draining = 0
        fastSince = nil
        lastSwitch = time
        return lower
    }

    /// Records a switch made by someone else (the user), so climbing waits to settle.
    public mutating func switched(at time: TimeInterval) {
        lastSwitch = time
        draining = 0
        fastSince = nil
    }

    /// The best stream below `current` that fits the speed, else the next one down.
    func lower(than current: StreamQuality, choices: [StreamQuality], fileBitrate: Int?, speed: Double?) -> StreamQuality? {
        // Choices run from the original down through falling bitrates.
        let below = choices.drop { $0 != current }.dropFirst()
        guard let next = below.first else { return nil }
        guard let speed else { return next }
        return below.first { (Self.needed($0, fileBitrate: fileBitrate, downloaded: downloaded) ?? .infinity) <= speed * fitShare } ?? below.last
    }

    /// The best stream above `current` whose need, with `upMargin` to spare, the speed covers.
    func higher(than current: StreamQuality, choices: [StreamQuality], fileBitrate: Int?, speed: Double) -> StreamQuality? {
        guard let index = choices.firstIndex(of: current) else { return nil }
        // Choices run from the best down: the first that fits is the best that fits.
        return choices[..<index].first { quality in
            Self.needed(quality, fileBitrate: fileBitrate, downloaded: downloaded).map { $0 * upMargin <= speed } ?? false
        }
    }
}
