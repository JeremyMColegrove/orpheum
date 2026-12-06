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
    let transcoderVideo: Bool?

    private enum CodingKeys: String, CodingKey { case transcoderVideo }

    init(transcoderVideo: Bool?) { self.transcoderVideo = transcoderVideo }

    /// `true` in JSON, though some servers send `1`.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let flag = try? container.decodeIfPresent(Bool.self, forKey: .transcoderVideo) {
            transcoderVideo = flag
        } else {
            transcoderVideo = (try? container.decodeIfPresent(Int.self, forKey: .transcoderVideo)).map { $0 != 0 }
        }
    }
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
    let id: Int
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
    let id: Int?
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
    let id: Int?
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

// MARK: - Mapping to MediaCore
//
// Plex units become MediaCore's: milliseconds and Unix seconds become `TimeInterval` and `Date`;
// numeric IDs become strings; server paths become opaque `ImageRef`s and keys.

extension DirectoryDTO {
    func library(serverID: String) -> Library {
        Library(id: key, serverID: serverID, title: title ?? "Untitled", type: ItemType(plexType: type),
                updatedAt: Date(plexSeconds: updatedAt))
    }
}

extension ItemType {
    /// Plex's type names match MediaCore's raw values ("movie", "show", "season"…).
    init(plexType: String?) {
        self.init(rawValue: plexType ?? "unknown")
    }

    /// The numeric type Plex uses in `type=` filters.
    var plexTypeNumber: Int? {
        switch self {
        case .movie: 1
        case .show: 2
        case .season: 3
        case .episode: 4
        case .artist: 8
        case .album: 9
        case .track: 10
        case .other: nil
        }
    }
}

extension ExternalID {
    /// Plex GUIDs: `imdb://tt1877830`, `tmdb://414906`, `tvdb://15778`, and the item's own
    /// `plex://movie/5d77…`. Legacy agent forms (`com.plexapp.agents.imdb://tt…?lang=en`) are
    /// normalised. `local://` IDs mean nothing outside one server and are dropped.
    init?(plexGuid: String) {
        guard let separator = plexGuid.range(of: "://") else { return nil }
        var provider = String(plexGuid[..<separator.lowerBound]).lowercased()
        var value = String(plexGuid[separator.upperBound...])
        if let query = value.firstIndex(of: "?") { value = String(value[..<query]) }
        if provider.hasPrefix("com.plexapp.agents.") { provider.removeFirst("com.plexapp.agents.".count) }
        guard !value.isEmpty else { return nil }
        switch provider {
        case "imdb": self.init(provider: .imdb, value: value)
        case "tmdb", "themoviedb": self.init(provider: .tmdb, value: value)
        case "tvdb", "thetvdb": self.init(provider: .tvdb, value: value)
        case "plex": self.init(provider: .plex, value: value)
        case "local", "none", "": return nil
        default: self.init(provider: .init(rawValue: provider), value: value)
        }
    }
}

private func tags(_ list: [Failable<TagDTO>]?) -> [String] {
    (list ?? []).compactValues().compactMap(\.tag)
}

private func image(_ path: String?) -> ImageRef? {
    path.flatMap { $0.isEmpty ? nil : ImageRef(rawValue: $0) }
}

extension MetadataDTO {
    func item(serverID: String) -> MediaItem {
        var item = MediaItem(id: ItemID(serverID: serverID, key: ratingKey), type: ItemType(plexType: type),
                             title: title ?? "Untitled")
        item.sortTitle = titleSort
        item.originalTitle = originalTitle
        item.summary = summary
        item.year = year
        // The item's own plex:// GUID first, then catalogue IDs (listings need includeGuids=1).
        var externalIDs = ([guid] + (Guid ?? []).compactValues().map(\.id)).compactMap { $0.flatMap(ExternalID.init(plexGuid:)) }
        var seen = Set<ExternalID>()
        externalIDs.removeAll { !seen.insert($0).inserted }
        item.externalIDs = externalIDs
        item.primaryImage = image(thumb)
        item.backdrop = image(art)
        item.duration = TimeInterval(plexMilliseconds: duration)
        item.addedAt = Date(plexSeconds: addedAt)
        item.updatedAt = Date(plexSeconds: updatedAt)
        item.releaseDate = originallyAvailableAt.flatMap(CalendarDate.init(iso8601:))
        item.contentRating = contentRating
        item.criticRating = rating
        item.audienceRating = audienceRating
        item.studio = studio
        item.playCount = viewCount
        item.resumePosition = TimeInterval(plexMilliseconds: viewOffset)
        item.lastPlayedAt = Date(plexSeconds: lastViewedAt)
        item.index = index
        item.parentIndex = parentIndex
        item.parentID = parentRatingKey.map { ItemID(serverID: serverID, key: $0) }
        item.grandparentID = grandparentRatingKey.map { ItemID(serverID: serverID, key: $0) }
        item.parentTitle = parentTitle
        item.grandparentTitle = grandparentTitle
        item.grandparentImage = image(grandparentThumb)
        item.leafCount = leafCount
        item.viewedLeafCount = viewedLeafCount
        item.childCount = childCount
        item.genres = tags(Genre)
        item.directors = tags(Director)
        item.writers = tags(Writer)
        item.countries = tags(Country)
        item.collections = tags(Collection)
        item.cast = (Role ?? []).compactValues().compactMap { role in
            role.tag.map { Person(name: $0, role: role.role, image: image(role.thumb)) }
        }
        item.media = (Media ?? []).compactValues().enumerated().map { $0.element.version(fallbackID: "media-\($0.offset)") }
        item.logo = image((Image ?? []).compactValues().first { $0.type == "clearLogo" }?.url)
        item.tagline = tagline.flatMap { $0.isEmpty ? nil : $0 }
        let ratings = (Rating ?? []).compactValues().compactMap(\.rating)
        item.ratings = ratings.isEmpty ? nil : ratings
        item.ambientColors = UltraBlurColors?.colors
        item.extraKind = type == "clip" ? ExtraKind(plexSubtype: subtype) : nil
        return item
    }

    func detail(serverID: String) -> MediaItemDetail {
        MediaItemDetail(
            item: item(serverID: serverID),
            markers: (Marker ?? []).compactValues().compactMap(\.marker),
            chapters: (Chapter ?? []).compactValues().enumerated().compactMap { offset, chapter in
                chapter.chapter(fallbackIndex: offset + 1)
            },
            reviews: (Review ?? []).compactValues().compactMap(\.review),
            extras: (Extras?.Metadata ?? []).compactValues().map { $0.item(serverID: serverID) }
        )
    }
}

extension RatingDTO {
    var rating: MediaCore.Rating? {
        guard let value, let image else { return nil }
        let provider: MediaCore.Rating.Provider
        var positive: Bool?
        if image.hasPrefix("imdb://") {
            provider = .imdb
        } else if image.hasPrefix("rottentomatoes://") {
            provider = .rottenTomatoes
            // ripe/fresh/certified and upright are positive; rotten and spilled are not.
            if image.hasSuffix(".rotten") || image.hasSuffix(".spilled") { positive = false }
            else if image.hasSuffix(".ripe") || image.hasSuffix(".fresh") || image.hasSuffix(".upright") || image.hasSuffix(".certified") { positive = true }
        } else if image.hasPrefix("themoviedb://") || image.hasPrefix("tmdb://") {
            provider = .tmdb
        } else {
            provider = .other
        }
        return MediaCore.Rating(provider: provider, kind: type == "critic" ? .critic : .audience, value: value, isPositive: positive)
    }
}

extension ReviewDTO {
    var review: MediaCore.Review? {
        guard let text, !text.isEmpty else { return nil }
        let positive: Bool? = image.map { $0.hasSuffix(".fresh") ? true : $0.hasSuffix(".rotten") ? false : nil } ?? nil
        return MediaCore.Review(author: tag, source: source, text: text, link: link.flatMap(URL.init(string:)), isPositive: positive)
    }
}

extension UltraBlurColorsDTO {
    var colors: AmbientColors? {
        guard let topLeft = topLeft.flatMap(RGBColor.init(hex:)), let topRight = topRight.flatMap(RGBColor.init(hex:)),
              let bottomLeft = bottomLeft.flatMap(RGBColor.init(hex:)), let bottomRight = bottomRight.flatMap(RGBColor.init(hex:))
        else { return nil }
        return AmbientColors(topLeft: topLeft, topRight: topRight, bottomLeft: bottomLeft, bottomRight: bottomRight)
    }
}

extension ExtraKind {
    init(plexSubtype: String?) {
        switch plexSubtype {
        case "trailer": self = .trailer
        case "behindTheScenes": self = .behindTheScenes
        case "deletedScene": self = .deletedScene
        case "featurette": self = .featurette
        case "interview": self = .interview
        case "sceneOrSample": self = .sceneOrSample
        case "short": self = .short
        default: self = .other
        }
    }
}

extension MediaDTO {
    func version(fallbackID: String) -> MediaVersion {
        var version = MediaVersion(id: id.map(String.init) ?? fallbackID)
        version.duration = TimeInterval(plexMilliseconds: duration)
        version.bitrate = bitrate
        version.width = width
        version.height = height
        version.aspectRatio = aspectRatio
        version.container = container
        version.videoCodec = videoCodec
        version.videoProfile = videoProfile
        version.audioCodec = audioCodec
        version.audioChannels = audioChannels
        version.parts = (Part ?? []).compactValues().map(\.part)
        // Detail has streams: take the range from the first video stream. Listings have none; see
        // `ListingDynamicRanges`.
        version.dynamicRange = version.parts.lazy.flatMap(\.streams).first { $0.kind == .video }?.dynamicRange
        // Plex reports Atmos only as text, e.g. "dolby truehd + dolby atmos" (also in listings).
        version.isAtmos = audioProfile?.localizedCaseInsensitiveContains("atmos") ?? false
        return version
    }
}

extension PartDTO {
    var part: MediaPart {
        var part = MediaPart(id: id.map(String.init) ?? key, key: key)
        part.duration = TimeInterval(plexMilliseconds: duration)
        part.size = size
        part.container = container
        part.file = file
        part.hasPreviewThumbnails = indexes?.split(separator: ",").contains("sd") ?? false
        part.streams = (Stream ?? []).compactValues().map(\.stream)
        return part
    }
}

extension StreamDTO {
    var kind: MediaStream.Kind {
        switch streamType {
        case 1: .video
        case 2: .audio
        case 3: .subtitle
        default: .other
        }
    }

    var stream: MediaStream {
        var stream = MediaStream(id: String(id), kind: kind)
        stream.codec = codec
        stream.index = index
        stream.language = language
        stream.languageCode = languageCode
        stream.languageTag = languageTag
        stream.title = title
        stream.displayTitle = displayTitle
        stream.extendedDisplayTitle = extendedDisplayTitle
        stream.selected = selected ?? false
        stream.isDefault = isDefault ?? false
        stream.forced = forced ?? false
        stream.hearingImpaired = hearingImpaired
        stream.channels = channels
        stream.audioChannelLayout = audioChannelLayout
        stream.bitDepth = bitDepth
        stream.colorPrimaries = colorPrimaries
        stream.colorTransfer = colorTrc
        stream.profile = profile
        stream.key = key
        stream.format = format
        stream.codecTag = codecID
        stream.width = width
        stream.height = height
        stream.frameRate = frameRate
        if stream.kind == .video { stream.level = level }
        stream.colorSpace = colorSpace
        stream.colorRange = colorRange
        stream.samplingRate = samplingRate
        stream.bitrate = bitrate
        stream.hdr10Plus = HDR10PlusPresent ?? false
        if DOVIPresent == true {
            stream.dolbyVision = DolbyVision(profile: DOVIProfile, level: DOVILevel, baseLayerCompatibility: DOVIBLCompatID,
                                             hasEnhancementLayer: DOVIELPresent ?? false, version: DOVIVersion)
        }
        if stream.kind == .video {
            stream.dynamicRange = .from(colorTransfer: colorTrc, dolbyVision: stream.dolbyVision, hdr10Plus: stream.hdr10Plus)
        }
        // Plex reports Atmos only as text in the profile, e.g. "dolby truehd + dolby atmos".
        stream.isAtmos = stream.kind == .audio && (profile?.localizedCaseInsensitiveContains("atmos") ?? false)
        return stream
    }
}

extension MarkerDTO {
    var marker: MediaCore.Marker? {
        guard let start = TimeInterval(plexMilliseconds: startTimeOffset),
              let end = TimeInterval(plexMilliseconds: endTimeOffset) else { return nil }
        return MediaCore.Marker(kind: .init(rawValue: type ?? "unknown"), start: start, end: end, isFinal: final ?? false)
    }
}

extension ChapterDTO {
    /// Chapter names come from `tag` (unverified: no file on the test server has named chapters).
    func chapter(fallbackIndex: Int) -> MediaCore.Chapter? {
        guard let start = TimeInterval(plexMilliseconds: startTimeOffset),
              let end = TimeInterval(plexMilliseconds: endTimeOffset) else { return nil }
        return MediaCore.Chapter(index: index ?? fallbackIndex, title: tag.flatMap { $0.isEmpty ? nil : $0 },
                                 start: start, end: end, image: image(thumb))
    }
}
