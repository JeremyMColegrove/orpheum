import Foundation
import MediaCore

/// One score as the detail page shows it: "IMDb 8.7", "RT 73%".
public struct RatingText: Hashable, Sendable {
    public enum Provider: Hashable, Sendable {
        case imdb, rottenTomatoesCritics, rottenTomatoesAudience, tmdb
    }

    public let provider: Provider
    /// The provider's short name: "IMDb", "RT", "Audience", "TMDB".
    public let label: String
    public let value: String
    /// Rotten Tomatoes fresh or rotten; nil elsewhere.
    public let isPositive: Bool?
    /// For VoiceOver: "Rotten Tomatoes critics 73 percent".
    public let accessibilityLabel: String
}

public extension ItemText {
    /// Scores in a fixed order (IMDb, RT critics, RT audience, TMDB), each written the way its
    /// provider does: IMDb out of 10, the others as percentages.
    static func ratings(_ item: MediaItem) -> [RatingText] {
        let ratings = item.ratings ?? []
        func find(_ provider: Rating.Provider, _ kind: Rating.Kind) -> Rating? {
            ratings.first { $0.provider == provider && $0.kind == kind }
        }
        var result: [RatingText] = []
        if let imdb = find(.imdb, .audience) ?? find(.imdb, .critic) {
            let value = String(format: "%.1f", imdb.value)
            result.append(RatingText(provider: .imdb, label: "IMDb", value: value, isPositive: nil, accessibilityLabel: "IMDb \(value) out of 10"))
        }
        if let critics = find(.rottenTomatoes, .critic) {
            let value = percent(critics.value)
            result.append(RatingText(provider: .rottenTomatoesCritics, label: "RT", value: value, isPositive: critics.isPositive,
                                     accessibilityLabel: "Rotten Tomatoes critics \(value)"))
        }
        if let audience = find(.rottenTomatoes, .audience) {
            let value = percent(audience.value)
            result.append(RatingText(provider: .rottenTomatoesAudience, label: "Audience", value: value, isPositive: audience.isPositive,
                                     accessibilityLabel: "Rotten Tomatoes audience \(value)"))
        }
        if let tmdb = find(.tmdb, .audience) ?? find(.tmdb, .critic) {
            let value = percent(tmdb.value)
            result.append(RatingText(provider: .tmdb, label: "TMDB", value: value, isPositive: nil, accessibilityLabel: "TMDB \(value)"))
        }
        return result
    }

    private static func percent(_ value: Double) -> String { "\(Int((value * 10).rounded()))%" }

    /// "2014 · 2 h 49 min · PG-13", "2011–2019 · 8 Seasons · TV-MA", "S1 · E3 · 52 min".
    static func metadataLine(_ item: MediaItem) -> [String] {
        var parts: [String] = []
        switch item.type {
        case .episode:
            let label = episodeLabel(item)
            if !label.isEmpty { parts.append(label) }
            if let date = item.releaseDate { parts.append(String(date.year)) }
            if let runtime = runtime(item.duration) { parts.append(runtime) }
        case .show:
            if let year = item.year { parts.append(String(year)) }
            if let seasons = item.childCount { parts.append(seasons == 1 ? "1 Season" : "\(seasons) Seasons") }
        case .season:
            if let show = item.parentTitle { parts.append(show) }
            if let episodes = item.leafCount { parts.append(episodes == 1 ? "1 Episode" : "\(episodes) Episodes") }
        default:
            if let year = item.year { parts.append(String(year)) }
            if let runtime = runtime(item.duration) { parts.append(runtime) }
        }
        if let rating = item.contentRating, !rating.isEmpty { parts.append(rating) }
        return parts
    }

    /// Up to three genres: "Science Fiction, Adventure, Drama".
    static func genres(_ item: MediaItem) -> String? {
        let genres = item.genres.prefix(3)
        return genres.isEmpty ? nil : genres.joined(separator: ", ")
    }

    /// Short badges for a title from its first version: "4K", "Dolby Vision", "Atmos".
    static func titleBadges(_ item: MediaItem) -> [String] {
        guard let version = item.media.first else { return [] }
        var badges: [String] = []
        if let resolution = resolution(version), resolution == "4K" || resolution == "8K" { badges.append(resolution) }
        if let range = dynamicRange(version.dynamicRange) { badges.append(range) }
        if version.isAtmos { badges.append("Atmos") }
        return badges
    }

    static func extraKind(_ kind: ExtraKind?) -> String {
        switch kind {
        case .trailer: "Trailer"
        case .behindTheScenes: "Behind the Scenes"
        case .deletedScene: "Deleted Scene"
        case .featurette: "Featurette"
        case .interview: "Interview"
        case .sceneOrSample: "Scene"
        case .short: "Short"
        case .other, nil: "Extra"
        }
    }

    /// "Ends at 10:42 PM": when playback finishes if it runs on from `position`.
    static func endsAt(position: TimeInterval, duration: TimeInterval, now: Date = Date(), rate: Double = 1) -> String? {
        guard duration > 0, position < duration else { return nil }
        let end = now.addingTimeInterval((duration - position) / max(0.1, rate))
        return "Ends at \(end.formatted(date: .omitted, time: .shortened))"
    }

    /// What a Continue Watching tile says under its title.
    static func tileCaption(_ item: MediaItem) -> String? {
        let remaining = remaining(item)
        if item.type == .episode {
            return [episodeLabel(item, includeTitle: false), remaining].dotJoined ?? ""
        }
        return remaining ?? runtime(item.duration)
    }

    /// The big title on a tile: a show's name for its episodes.
    static func tileTitle(_ item: MediaItem) -> String {
        item.type == .episode ? (item.grandparentTitle ?? item.title) : item.title
    }
}
