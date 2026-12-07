import Foundation
import MediaCore

// Wire formats, exactly as Plex returns them (verified against a real server: see
// docs/plex-api-notes.md). Everything is optional so missing fields never fail a decode.
// These types stay internal: other modules see only MediaCore's models.

struct ContainerResponse<Content: Decodable>: Decodable {
    let MediaContainer: Content
}

struct MetadataContainer: Decodable {
    let size: Int?
    let totalSize: Int?
    let offset: Int?
    let Metadata: [Failable<MetadataDTO>]?
    /// A `children` listing's kind of child (`album` for an artist) and the item's library.
    let viewGroup: Failable<String>?
    let librarySectionID: Failable<Int>?
}

struct DirectoryContainer: Decodable {
    let Directory: [Failable<DirectoryDTO>]?
}

struct IdentityDTO: Decodable {
    let machineIdentifier: String?
    let version: String?
}

/// The server's root (`/`): what it can do.
struct ServerRootDTO: Decodable {
    /// The server has a video transcoder (false on servers without one, e.g. some NAS builds).
    /// `true` in JSON, though some servers send `1`.
    let transcoderVideo: LenientBool?
}

struct DirectoryDTO: Decodable {
    let key: String
    let type: String?
    let title: String?
    let updatedAt: Int?
}

struct TagDTO: Decodable {
    let tag: String?
}

struct RoleDTO: Decodable {
    let tag: String?
    let role: String?
    let thumb: String?
}

struct GuidDTO: Decodable {
    let id: String?
}

/// `Image[]`: `coverPoster`, `background`, `clearLogo`, `backgroundSquare`, `snapshot` (verified, PMS 1.43.6).
struct ImageDTO: Decodable {
    let type: String?
    let url: String?
}

/// `Rating[]`: `image` names the provider (`imdb://image.rating`, `rottentomatoes://image.rating.ripe`,
/// `themoviedb://image.rating`), `type` is `critic` or `audience`, `value` is 0–10 (verified).
struct RatingDTO: Decodable {
    let image: String?
    let value: Double?
    let type: String?
}

/// `Review[]` (detail with `includeReviews=1`; Rotten Tomatoes critics on movies, verified).
struct ReviewDTO: Decodable {
    let tag: String?
    let text: String?
    let image: String?
    let link: String?
    let source: String?
}

/// `UltraBlurColors`: four hex colours without `#` (verified).
struct UltraBlurColorsDTO: Decodable {
    let topLeft: String?
    let topRight: String?
    let bottomLeft: String?
    let bottomRight: String?
}

/// `Extras` (detail with `includeExtras=1`): clips with `subtype` such as `trailer`.
struct ExtrasDTO: Decodable {
    let Metadata: [Failable<MetadataDTO>]?
}

struct MarkerDTO: Decodable {
    let type: String?
    let startTimeOffset: Int?
    let endTimeOffset: Int?
    let final: Bool?
}

struct ChapterDTO: Decodable {
    let index: Int?
    let tag: String?
    let startTimeOffset: Int?
    let endTimeOffset: Int?
    let thumb: String?
}

struct StreamDTO: Decodable {
    let id: PlexID
    let streamType: Int
    let codec: String?
    let index: Int?
    let language: String?
    let languageCode: String?
    let languageTag: String?
    let title: String?
    let displayTitle: String?
    let extendedDisplayTitle: String?
    let selected: Bool?
    let isDefault: Bool?
    let forced: Bool?
    /// Subtitles: SDH/CC (seen on real SRT sidecars, `Fixtures/plex/server/episode-detail.json`).
    let hearingImpaired: Bool?
    let channels: Int?
    let audioChannelLayout: String?
    let bitDepth: Int?
    let colorPrimaries: String?
    let colorTrc: String?
    let profile: String?
    let key: String?
    let format: String?
    let codecID: String?
    let width: Int?
    let height: Int?
    let frameRate: Double?
    let level: Int?
    let colorSpace: String?
    let colorRange: String?
    let samplingRate: Int?
    let bitrate: Int?
    let DOVIPresent: Bool?
    let DOVIProfile: Int?
    let DOVILevel: Int?
    let DOVIBLCompatID: Int?
    let DOVIELPresent: Bool?
    let DOVIVersion: String?
    let HDR10PlusPresent: Bool?

    enum CodingKeys: String, CodingKey {
        case id, streamType, codec, index, language, languageCode, languageTag, title, displayTitle,
             extendedDisplayTitle, selected, forced, hearingImpaired, channels, audioChannelLayout, bitDepth,
             colorPrimaries, colorTrc, profile, key, format, codecID, width, height, frameRate,
             level, colorSpace, colorRange, samplingRate, bitrate, DOVIPresent, DOVIProfile, DOVILevel,
             DOVIBLCompatID, DOVIELPresent, DOVIVersion, HDR10PlusPresent
        case isDefault = "default"
    }
}

struct PartDTO: Decodable {
    /// Absent on some extras (Plex's online trailers): the key stands in.
    let id: PlexID?
    let key: String
    let duration: Int?
    let size: Int64?
    let container: String?
    let file: String?
    /// "sd" when the server has made preview thumbnails (UNVERIFIED on the test server: none of
    /// its recorded parts have them).
    let indexes: String?
    let Stream: [Failable<StreamDTO>]?
}

struct MediaDTO: Decodable {
    /// Absent on some extras (Plex's online trailers): the position stands in.
    let id: PlexID?
    let duration: Int?
    let bitrate: Int?
    let width: Int?
    let height: Int?
    let aspectRatio: Double?
    let container: String?
    let videoCodec: String?
    let videoProfile: String?
    let videoResolution: String?
    let videoFrameRate: String?
    let audioCodec: String?
    let audioChannels: Int?
    let audioProfile: String?
    let Part: [Failable<PartDTO>]?
}

struct MetadataDTO: Decodable {
    let ratingKey: String
    let type: String?
    let title: String?
    let titleSort: String?
    let originalTitle: String?
    let summary: String?
    let year: Int?
    let guid: String?
    let thumb: String?
    let art: String?
    let duration: Int?
    let addedAt: Int?
    let updatedAt: Int?
    let originallyAvailableAt: String?
    let contentRating: String?
    let rating: Double?
    let audienceRating: Double?
    let studio: String?
    let viewCount: Int?
    let viewOffset: Int?
    let lastViewedAt: Int?
    let index: Int?
    let parentIndex: Int?
    let parentRatingKey: String?
    let grandparentRatingKey: String?
    let parentTitle: String?
    let grandparentTitle: String?
    let grandparentThumb: String?
    let leafCount: Int?
    let viewedLeafCount: Int?
    let childCount: Int?
    let Genre: [Failable<TagDTO>]?
    let Director: [Failable<TagDTO>]?
    let Writer: [Failable<TagDTO>]?
    let Country: [Failable<TagDTO>]?
    let Collection: [Failable<TagDTO>]?
    let Role: [Failable<RoleDTO>]?
    let Media: [Failable<MediaDTO>]?
    let Marker: [Failable<MarkerDTO>]?
    let Chapter: [Failable<ChapterDTO>]?
    let Guid: [Failable<GuidDTO>]?
    let tagline: String?
    let subtype: String?
    let Image: [Failable<ImageDTO>]?
    let Rating: [Failable<RatingDTO>]?
    let Review: [Failable<ReviewDTO>]?
    let UltraBlurColors: UltraBlurColorsDTO?
    let Extras: ExtrasDTO?
    /// Only in playlist listings: the entry's own ID, for moving and removing it.
    let playlistItemID: Int?
}
