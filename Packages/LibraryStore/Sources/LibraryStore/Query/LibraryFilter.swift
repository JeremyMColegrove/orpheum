import Foundation
import MediaCore

/// What to list from the cache. Every field narrows the result; empty sets and nils mean "any".
/// Media filters (resolution, HDR, audio) match an item when any of its versions matches; a show or
/// season matches when any of its episodes does.
public struct LibraryFilter: Sendable, Equatable {
    /// Search text. Matches titles, original titles, people and character names, and summaries.
    public var text: String?
    public var servers: Set<String> = []
    public var libraries: Set<LibraryRef> = []
    /// The kind of library: movie, show or artist (music).
    public var libraryTypes: Set<ItemType> = []
    /// Item types. Empty means every type except seasons.
    public var types: Set<ItemType> = []
    public var watch: WatchFilter?
    public var years: ClosedRange<Int>?
    /// A decade by its first year (1990 for the 1990s). Combines with `years` (both must hold).
    public var decade: Int?
    /// Any of these genres.
    public var genres: Set<String> = []
    /// A cast member, director or writer, by exact name (case-insensitive).
    public var person: String?
    /// Seconds.
    public var runtime: ClosedRange<TimeInterval>?
    public var resolutions: Set<VideoResolution> = []
    public var dynamicRanges: Set<DynamicRangeKind> = []
    /// FFmpeg codec names: "truehd", "dca" (DTS), "eac3", "ac3", "aac", "flac"…
    public var audioCodecs: Set<String> = []
    public var atmos = false
    public var addedAfter: Date?
    public var addedBefore: Date?
    /// Last played at or after this date (never-played items don't match).
    public var playedAfter: Date?
    /// Last played before this date (never-played items don't match).
    public var playedBefore: Date?
    /// Played at least this many times.
    public var minimumPlayCount: Int?
    /// Only these items (e.g. what's downloaded, with the shows, seasons, albums and artists
    /// holding it); nil: any. An empty set matches nothing.
    public var onlyItems: Set<ItemID>?
    public var sort: LibrarySort = .relevance

    public init(text: String? = nil) {
        self.text = text
    }

    /// The search words, or nil when there is no search text.
    var searchWords: [String]? {
        guard let words = text.map(SearchText.words), !words.isEmpty else { return nil }
        return words
    }
}

public enum WatchFilter: Sendable, Equatable {
    /// Not played; for shows, seasons, artists and albums: not every episode or track played.
    case unwatched
    case watched
    /// Partly played: a resume position, or some but not all episodes played.
    case inProgress
}

public struct LibrarySort: Sendable, Equatable {
    public enum Field: Sendable, Equatable {
        /// Best search match first; without search text, the same as `.title`.
        case relevance
        case title, year, addedAt, releaseDate, lastPlayedAt, audienceRating, criticRating, duration
        /// How many times it was played (never played counts as 0).
        case playCount
    }

    public var field: Field
    public var ascending: Bool

    public init(_ field: Field, ascending: Bool = true) {
        self.field = field
        self.ascending = ascending
    }

    public static let relevance = LibrarySort(.relevance)
    public static let title = LibrarySort(.title)
    public static let recentlyAdded = LibrarySort(.addedAt, ascending: false)
}
