#if os(tvOS)
import AVFoundation
#endif
import Foundation
import MediaCore
import Observation
import os

// The session's public value types.
extension PlaybackSession {
    /// Choices to apply when playback starts (the app's settings, and what was remembered for the
    /// series or the item).
    public struct Preferences: Sendable, Equatable {
        public var audioLanguage: String?
        /// The language subtitles are wanted in.
        public var subtitleLanguage: String?
        /// When subtitles come on by themselves (`SubtitleMode`).
        public var subtitleMode: SubtitleMode
        public var subtitleOffset: Double
        /// Markers jumped over without asking (intro; credits that aren't the final ones).
        public var autoSkip: Set<Marker.Kind>
        /// Play the next episode when the next-up countdown ends.
        public var autoplayNext: Bool
        /// Auto quality: switch streams by themselves to keep playing (`AutoQuality`).
        public var autoQuality: Bool
        /// The stream to start on (Auto picks it from the measured connection; `AutoQuality.startQuality`).
        public var startQuality: StreamQuality
        /// The audio track remembered for this item or series: wins over `audioLanguage` when the
        /// file has a track in its language.
        public var audioTrack: TrackHint?
        /// The subtitle remembered for this item or series (subtitles on): wins over the automatic choice.
        public var subtitleTrack: TrackHint?
        /// The system's accessibility media preferences (`PlaybackPreferences.prefersSDH`, `.prefersAudioDescription`).
        public var prefersSDH = false
        public var prefersAudioDescription = false

        public init(audioLanguage: String? = nil, subtitleLanguage: String? = nil, subtitleMode: SubtitleMode = .always,
                    subtitleOffset: Double = 0, autoSkip: Set<Marker.Kind> = [], autoplayNext: Bool = false,
                    autoQuality: Bool = false, startQuality: StreamQuality = .original,
                    audioTrack: TrackHint? = nil, subtitleTrack: TrackHint? = nil) {
            self.audioTrack = audioTrack
            self.subtitleTrack = subtitleTrack
            self.autoQuality = autoQuality
            self.startQuality = startQuality
            self.audioLanguage = audioLanguage
            self.subtitleLanguage = subtitleLanguage
            self.subtitleMode = subtitleMode
            self.subtitleOffset = subtitleOffset
            self.autoSkip = autoSkip
            self.autoplayNext = autoplayNext
        }
    }

    /// How long the next-up card counts down at the final credits before the next episode plays.
    public nonisolated static let nextUpCountdown: TimeInterval = 10

    /// What the user just chose, for remembering (`onTrackChoice`).
    public struct TrackChoice: Sendable, Equatable {
        public var audioLanguage: String?
        public var subtitleLanguage: String?
        public var subtitlesOn: Bool
        /// The chosen subtitle is a forced track.
        public var subtitleForced: Bool
        public var subtitleOffset: Double
        /// The chosen tracks themselves (nil: none, or subtitles off).
        public var audio: TrackHint?
        public var subtitle: TrackHint?

        public init(audioLanguage: String?, subtitleLanguage: String?, subtitlesOn: Bool, subtitleForced: Bool = false,
                    subtitleOffset: Double, audio: TrackHint? = nil, subtitle: TrackHint? = nil) {
            self.audio = audio
            self.subtitle = subtitle
            self.audioLanguage = audioLanguage
            self.subtitleLanguage = subtitleLanguage
            self.subtitlesOn = subtitlesOn
            self.subtitleForced = subtitleForced
            self.subtitleOffset = subtitleOffset
        }
    }

    public enum SessionError: Error, Equatable, Sendable {
        case noPlayableVersion
        case playback(PlaybackError)
        case server(MediaError)
    }
}
