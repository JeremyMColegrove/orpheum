import Foundation
import MediaCore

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
