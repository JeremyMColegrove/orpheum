import CoreMedia
import Foundation
import MediaCore
import Observation
import os

/// A stream opened paused, ready to take over from the session's player (a seamless switch).
struct StandbyStream {
    let quality: StreamQuality
    /// The part it plays: a downloaded copy's own, else the original's.
    let part: MediaPart
    let player: any PlayerAdapter
    /// The original: the plan it was opened with; nil for a conversion.
    let plan: PlaybackPlan?
    /// A conversion: the server's, to stop once it's replaced.
    let transcode: PlaybackSource?
    /// The stream's playback session, for progress reports.
    let playSessionID: String?
    /// Its events since it opened, held back until it takes over.
    let events: StandbyEvents
}

/// A standby player's events, read from the moment it opens so that the backlog (its loading, its
/// seeks to the switch point) is gone by the time it takes over: replayed then, `.loading` would
/// flash the spinner and the seeks would move the timeline. Dropped until `isLive`.
@MainActor
final class StandbyEvents {
    var isLive = false
    var task: Task<Void, Never>?
    /// Events dropped so far (for tests: the backlog is gone).
    var dropped = 0
}

/// What `QualitySwitcher` needs from the session: its player, and opening and installing streams.
/// The switcher decides when and to what; the session knows how.
@MainActor
protocol QualitySwitchHost: AnyObject {
    var player: (any PlayerAdapter)? { get }
    /// Original, then the conversions below the file's bitrate.
    var qualityChoices: [StreamQuality] { get }
    /// The file's bitrate in kbps, when known.
    var fileBitrate: Int? { get }
    /// The step downloaded to this device (played from its file, needing no connection).
    var downloadedQuality: StreamQuality? { get }
    /// `quality` opens a file as it is (the original or the download), not a server conversion.
    func isDirect(_ quality: StreamQuality) -> Bool
    /// The connection's speed as last measured on this server (bits per second): a downloaded copy
    /// playing measures none, and Auto still needs it to judge a climb.
    var networkEstimate: Double? { get }
    /// Reopens the current file at `quality` from `position` with the current tracks, makes it the
    /// player and plays it. The current player plays until then, and on any failure plays on.
    /// Returns how long opening took (seconds), before getting in step with the playing stream.
    @discardableResult
    func reopen(at quality: StreamQuality, from position: TimeInterval) async throws -> TimeInterval
    /// Restarts playback where it is at `quality`, like a seek: the current stream pauses and the
    /// spinner shows while the new one opens there, then it plays on. On any failure the current
    /// stream carries on from where it paused.
    func restart(at quality: StreamQuality) async throws
    /// Opens `quality` paused at `position` on a new player that isn't the session's yet, with the
    /// current tracks. `created` gets that player as soon as it exists (to show its layer under the
    /// current one). Cleans up after itself when it throws, cancellation included.
    func openStandby(_ quality: StreamQuality, at position: TimeInterval,
                     created: (any PlayerAdapter) -> Void) async throws -> StandbyStream
    /// Makes `standby` the session's player (playing it if `play`); the current one stops.
    func install(_ standby: StandbyStream, play: Bool)
    /// Stops a standby that won't be used, and its conversion.
    func discard(_ standby: StandbyStream)
    /// The player view, to cut from one stream's picture to the next on a frame boundary; nil
    /// without a view (tests, audio only): the switch then happens at once.
    var displayCutter: (any DisplayCutter)? { get }
}

/// How long opening a new stream has been taking, the server's conversions and the original apart
/// (a conversion waits for the server to start converting: 5.8 s on the test server). A switch
/// at once opens the new stream this far ahead, where playback will have got to when it is ready,
/// so it takes over without chasing the playing stream (in a conversion, each seek ahead waits
/// for the server to convert that far).
struct OpenTimes {
    private(set) var conversion: TimeInterval = 6
    private(set) var original: TimeInterval = 3
    static let range: ClosedRange<TimeInterval> = 0.5...20

    func expected(for quality: StreamQuality) -> TimeInterval {
        quality.isOriginal ? original : conversion
    }

    /// A measured opening, weighed equally with what came before.
    mutating func record(_ seconds: TimeInterval, for quality: StreamQuality) {
        guard seconds.isFinite, seconds >= 0 else { return }
        let mixed = min(Self.range.upperBound, max(Self.range.lowerBound, (expected(for: quality) + seconds) / 2))
        if quality.isOriginal { original = mixed } else { conversion = mixed }
    }
}
