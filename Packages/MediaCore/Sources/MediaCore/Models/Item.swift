import Foundation

/// Identifies an item across servers: a backend's item IDs are only unique within one server.
public struct ItemID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let serverID: String
    /// The backend's own ID for the item. Opaque: only the backend that issued it interprets it.
    public let key: String

    public init(serverID: String, key: String) {
        self.serverID = serverID
        self.key = key
    }

    public var description: String { "\(serverID)/\(key)" }
}

public enum ItemType: OpenEnum {
    case movie, show, season, episode, artist, album, track
    case other(String)

    public static let known: [Self] = [.movie, .show, .season, .episode, .artist, .album, .track]

    public var rawValue: String {
        switch self {
        case .movie: "movie"
        case .show: "show"
        case .season: "season"
        case .episode: "episode"
        case .artist: "artist"
        case .album: "album"
        case .track: "track"
        case let .other(value): value
        }
    }
}

/// An image the backend can render at any size with `MediaServerBackend.imageURL(for:width:height:)`.
/// Opaque: only the backend that issued it interprets it.
public struct ImageRef: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// A catalogue ID such as IMDb `tt1877830`. The same title on two servers, even on different
/// backends, shares at least one of these; cross-server matching uses them.
public struct ExternalID: Hashable, Sendable, Codable, CustomStringConvertible {
    public struct Provider: RawRepresentable, Hashable, Sendable, Codable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        public static let imdb = Provider(rawValue: "imdb")
        public static let tmdb = Provider(rawValue: "tmdb")
        public static let tvdb = Provider(rawValue: "tvdb")
    }

    public let provider: Provider
    public let value: String

    public init(provider: Provider, value: String) {
        self.provider = provider
        self.value = value
    }

    public var description: String { "\(provider.rawValue)://\(value)" }
}

/// A date without a time or time zone, such as a release date. Never shifts a day across time zones.
public struct CalendarDate: Hashable, Sendable, Comparable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// Parses the leading `YYYY-MM-DD` of an ISO 8601 string ("2022-03-01" or "2022-03-01T00:00:00Z").
    public init?(iso8601 string: String) {
        let parts = string.prefix(10).split(separator: "-")
        guard parts.count == 3, parts[0].count == 4,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        self.init(year: year, month: month, day: day)
    }

    public var description: String { String(format: "%04d-%02d-%02d", year, month, day) }

    public static func < (lhs: CalendarDate, rhs: CalendarDate) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }
}

extension CalendarDate: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let string = try container.decode(String.self)
        guard let date = CalendarDate(iso8601: string) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a YYYY-MM-DD date: \(string)")
        }
        self = date
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// A library (section) on one server.
public struct Library: Sendable, Equatable, Identifiable, Codable {
    /// The backend's ID for the library, unique within its server.
    public let id: String
    public let serverID: String
    public let title: String
    /// The library's content type: movie, show, artist (music)…
    public let type: ItemType
    public let updatedAt: Date?

    public init(id: String, serverID: String, title: String, type: ItemType, updatedAt: Date?) {
        self.id = id
        self.serverID = serverID
        self.title = title
        self.type = type
        self.updatedAt = updatedAt
    }
}

public struct Person: Sendable, Equatable, Codable {
    public let name: String
    /// Character name for cast members.
    public let role: String?
    public let image: ImageRef?

    public init(name: String, role: String?, image: ImageRef?) {
        self.name = name
        self.role = role
        self.image = image
    }
}

/// A movie, show, season, episode, artist, album or track.
public struct MediaItem: Sendable, Equatable, Identifiable, Codable {
    public let id: ItemID
    public let type: ItemType
    public let title: String
    public var sortTitle: String?
    public var originalTitle: String?
    public var summary: String?
    public var year: Int?
    /// Catalogue IDs, plus the backend's own agent ID where it has one.
    public var externalIDs: [ExternalID] = []
    /// Poster for movies and shows, still frame for episodes, cover for albums.
    public var primaryImage: ImageRef?
    public var backdrop: ImageRef?
    /// The title drawn as a transparent logo, where the server has one.
    /// (New fields are optional so items cached by an older version still decode.)
    public var logo: ImageRef?
    /// Four corner colours of a soft blur of the backdrop: a background while artwork loads.
    public var ambientColors: AmbientColors?
    public var tagline: String?
    /// Scores by provider (IMDb, Rotten Tomatoes, TMDB), where the server has them.
    public var ratings: [Rating]?
    /// Set on extras (trailers, featurettes…).
    public var extraKind: ExtraKind?
    public var duration: TimeInterval?
    public var addedAt: Date?
    public var updatedAt: Date?
    public var releaseDate: CalendarDate?
    public var contentRating: String?
    /// Critic score, 0–10.
    public var criticRating: Double?
    /// Audience score, 0–10.
    public var audienceRating: Double?
    public var studio: String?

    // Watch state
    public var playCount: Int?
    public var resumePosition: TimeInterval?
    public var lastPlayedAt: Date?

    // Hierarchy (seasons, episodes, albums, tracks)
    /// Season, episode or track number.
    public var index: Int?
    /// Season number of an episode, disc of a track.
    public var parentIndex: Int?
    public var parentID: ItemID?
    public var grandparentID: ItemID?
    public var parentTitle: String?
    public var grandparentTitle: String?
    public var grandparentImage: ImageRef?
    /// Playable descendants: episodes of a show or season, tracks of an artist or album.
    public var leafCount: Int?
    public var viewedLeafCount: Int?
    /// Direct children: seasons of a show, albums of an artist.
    public var childCount: Int?

    // Tags
    public var genres: [String] = []
    public var directors: [String] = []
    public var writers: [String] = []
    public var countries: [String] = []
    public var collections: [String] = []
    public var cast: [Person] = []

    public var media: [MediaVersion] = []

    public init(id: ItemID, type: ItemType, title: String) {
        self.id = id
        self.type = type
        self.title = title
    }

    public var isWatched: Bool { (playCount ?? 0) > 0 }
}

public struct Marker: Sendable, Equatable, Codable {
    public enum Kind: OpenEnum {
        case intro, credits, commercial
        case other(String)

        public static let known: [Self] = [.intro, .credits, .commercial]

        public var rawValue: String {
            switch self {
            case .intro: "intro"
            case .credits: "credits"
            case .commercial: "commercial"
            case let .other(value): value
            }
        }
    }

    public let kind: Kind
    public let start: TimeInterval
    public let end: TimeInterval
    /// For credits: true when they run to the end of the file.
    public let isFinal: Bool

    public init(kind: Kind, start: TimeInterval, end: TimeInterval, isFinal: Bool) {
        self.kind = kind
        self.start = start
        self.end = end
        self.isFinal = isFinal
    }
}

public struct Chapter: Sendable, Equatable, Codable {
    public let index: Int
    public let title: String?
    public let start: TimeInterval
    public let end: TimeInterval
    public let image: ImageRef?

    public init(index: Int, title: String?, start: TimeInterval, end: TimeInterval, image: ImageRef?) {
        self.index = index
        self.title = title
        self.start = start
        self.end = end
        self.image = image
    }
}

/// Everything about one item: the listing fields plus streams, markers and chapters, critics'
/// reviews and extras. Absent markers are normal: servers only create them when they have
/// analysed the media.
public struct MediaItemDetail: Sendable, Equatable, Codable {
    public var item: MediaItem
    public var markers: [Marker] = []
    public var chapters: [Chapter] = []
    public var reviews: [Review] = []
    /// Trailers, behind the scenes, deleted scenes… playable like any item.
    public var extras: [MediaItem] = []

    public init(item: MediaItem, markers: [Marker] = [], chapters: [Chapter] = [], reviews: [Review] = [], extras: [MediaItem] = []) {
        self.item = item
        self.markers = markers
        self.chapters = chapters
        self.reviews = reviews
        self.extras = extras
    }

    private enum CodingKeys: String, CodingKey { case item, markers, chapters, reviews, extras }

    /// Fields added later may be missing from saved fixtures.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        item = try container.decode(MediaItem.self, forKey: .item)
        markers = try container.decodeIfPresent([Marker].self, forKey: .markers) ?? []
        chapters = try container.decodeIfPresent([Chapter].self, forKey: .chapters) ?? []
        reviews = try container.decodeIfPresent([Review].self, forKey: .reviews) ?? []
        extras = try container.decodeIfPresent([MediaItem].self, forKey: .extras) ?? []
    }
}

/// A score from a ratings provider, as the server reports it.
public struct Rating: Sendable, Hashable, Codable {
    public enum Provider: String, Sendable, Codable {
        case imdb, rottenTomatoes, tmdb, other
    }

    public enum Kind: String, Sendable, Codable {
        case critic, audience
    }

    public let provider: Provider
    public let kind: Kind
    /// 0–10.
    public let value: Double
    /// Rotten Tomatoes only: fresh (true) or rotten (false).
    public let isPositive: Bool?

    public init(provider: Provider, kind: Kind, value: Double, isPositive: Bool? = nil) {
        self.provider = provider
        self.kind = kind
        self.value = value
        self.isPositive = isPositive
    }
}

/// A critic's review.
public struct Review: Sendable, Equatable, Codable {
    public let author: String?
    /// The publication.
    public let source: String?
    public let text: String
    public let link: URL?
    /// Fresh (true) or rotten (false), where the provider says.
    public let isPositive: Bool?

    public init(author: String?, source: String?, text: String, link: URL?, isPositive: Bool?) {
        self.author = author
        self.source = source
        self.text = text
        self.link = link
        self.isPositive = isPositive
    }
}

/// What kind of extra a clip is.
public enum ExtraKind: String, Sendable, Codable, CaseIterable {
    case trailer, behindTheScenes, deletedScene, featurette, interview, sceneOrSample, short, other
}

/// An sRGB colour, 0–1 per channel.
public struct RGBColor: Sendable, Hashable, Codable {
    public let red: Double
    public let green: Double
    public let blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// "12323f" or "#12323F".
    public init?(hex: String) {
        var text = hex.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        self.init(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}

/// The corner colours of a blurred backdrop.
public struct AmbientColors: Sendable, Hashable, Codable {
    public let topLeft: RGBColor
    public let topRight: RGBColor
    public let bottomLeft: RGBColor
    public let bottomRight: RGBColor

    public init(topLeft: RGBColor, topRight: RGBColor, bottomLeft: RGBColor, bottomRight: RGBColor) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomLeft = bottomLeft
        self.bottomRight = bottomRight
    }
}
