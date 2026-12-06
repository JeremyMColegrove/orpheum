import Foundation
import MediaCore
import PlaybackPlanner

/// A remembered audio or subtitle track: enough to find the same track again in this file (its
/// stream ID) or the matching track in another episode of the series (language, title, codec,
/// channels, forced), where stream IDs differ.
public struct TrackHint: Codable, Sendable, Equatable {
    public var streamID: String?
    public var language: String?
    public var title: String?
    public var codec: String?
    public var channels: Int?
    public var forced: Bool

    public init(streamID: String? = nil, language: String? = nil, title: String? = nil, codec: String? = nil,
                channels: Int? = nil, forced: Bool = false) {
        self.streamID = streamID
        self.language = language
        self.title = title
        self.codec = codec
        self.channels = channels
        self.forced = forced
    }

    public init(_ stream: MediaStream) {
        self.init(streamID: stream.id, language: stream.languageID, title: stream.title,
                  codec: stream.codec, channels: stream.channels, forced: stream.forced)
    }

    /// The stream this hint describes: the same stream, else the best match in the same language
    /// (title counts most, then forced, codec and channels; ties go to the earlier stream).
    /// Nil when no stream has the language.
    public func match(in streams: [MediaStream]) -> MediaStream? {
        if let streamID, let same = streams.first(where: { $0.id == streamID }) { return same }
        let candidates = streams.filter { stream in
            let other = stream.languageID
            guard let language else { return other == nil || Language.normalized(other!) == "und" }
            return Language.same(other, language)
        }
        func score(_ stream: MediaStream) -> Int {
            var score = 0
            if let title, stream.title?.caseInsensitiveCompare(title) == .orderedSame { score += 8 }
            if stream.forced == forced { score += 4 }
            if let codec, stream.codec?.lowercased() == codec.lowercased() { score += 2 }
            if let channels, stream.channels == channels { score += 1 }
            return score
        }
        var best: (stream: MediaStream, score: Int)?
        for stream in candidates {
            let value = score(stream)
            if best == nil || value > best!.score { best = (stream, value) }
        }
        return best?.stream
    }
}
