import Foundation

/// One version of an item (e.g. 4K and 1080p copies of the same movie).
public struct MediaVersion: Sendable, Equatable, Codable {
    public let id: String
    public var duration: TimeInterval?
    /// Kilobits per second.
    public var bitrate: Int?
    public var width: Int?
    public var height: Int?
    public var aspectRatio: Double?
    public var container: String?
    public var videoCodec: String?
    public var videoProfile: String?
    public var audioCodec: String?
    public var audioChannels: Int?
    /// The version's video dynamic range. Nil when the backend didn't say (and for audio-only media).
    /// Listings may report Dolby Vision without a profile; item detail has the full stream info.
    public var dynamicRange: DynamicRange?
    /// Dolby Atmos audio, as reported by the backend.
    public var isAtmos = false
    public var parts: [MediaPart] = []

    public init(id: String) {
        self.id = id
    }
}

/// A file. `MediaServerBackend.playbackSource(for:)` turns it into a stream URL.
public struct MediaPart: Sendable, Equatable, Codable {
    public let id: String
    /// How the backend addresses the file. Opaque: only the backend that issued it interprets it.
    public let key: String
    public var duration: TimeInterval?
    public var size: Int64?
    public var container: String?
    /// The file's path on the server, for display only.
    public var file: String?
    /// Only filled in by item detail.
    public var streams: [MediaStream] = []
    /// The server has made scrubber pictures for this file (`MediaServerBackend.previewThumbnails`).
    public var hasPreviewThumbnails = false

    public init(id: String, key: String) {
        self.id = id
        self.key = key
    }

    private enum CodingKeys: String, CodingKey {
        case id, key, duration, size, container, file, streams, hasPreviewThumbnails
    }

    /// `hasPreviewThumbnails` may be missing (cached and canonical copies made before it existed).
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        key = try container.decode(String.self, forKey: .key)
        duration = try container.decodeIfPresent(TimeInterval.self, forKey: .duration)
        size = try container.decodeIfPresent(Int64.self, forKey: .size)
        self.container = try container.decodeIfPresent(String.self, forKey: .container)
        file = try container.decodeIfPresent(String.self, forKey: .file)
        streams = try container.decodeIfPresent([MediaStream].self, forKey: .streams) ?? []
        hasPreviewThumbnails = try container.decodeIfPresent(Bool.self, forKey: .hasPreviewThumbnails) ?? false
    }
}

/// A video, audio or subtitle track. Codec and colour names follow FFmpeg ("hevc", "smpte2084").
public struct MediaStream: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Equatable, Codable {
        case video, audio, subtitle, other
    }

    public let id: String
    public let kind: Kind
    public var codec: String?
    /// Position in the file. Nil for sidecar (external) subtitles.
    public var index: Int?
    public var language: String?
    public var languageCode: String?   // ISO 639-2, e.g. "eng"
    public var languageTag: String?    // BCP 47, e.g. "en"
    /// The most precise language identifier there is: the BCP 47 tag, else the ISO 639-2 code.
    public var languageID: String? { languageTag ?? languageCode }
    public var title: String?
    public var displayTitle: String?
    public var extendedDisplayTitle: String?
    public var selected = false
    public var isDefault = false
    public var forced = false
    /// Subtitles for the deaf and hard of hearing (SDH/CC: dialogue plus sounds), as the backend
    /// reports it. Optional so library rows cached before it existed still decode.
    public var hearingImpaired: Bool?
    public var channels: Int?
    public var audioChannelLayout: String?
    public var bitDepth: Int?
    public var colorPrimaries: String?
    public var colorTransfer: String?
    public var profile: String?
    /// Set for sidecar subtitles: how the backend addresses the file (opaque).
    public var key: String?
    /// Sidecar subtitle format, e.g. "srt".
    public var format: String?

    // Video detail
    /// Container sample-entry tag, e.g. "hvc1", "hev1", "dvh1". AVPlayer needs hvc1/dvh1 for HEVC in MP4.
    public var codecTag: String?
    public var width: Int?
    public var height: Int?
    public var frameRate: Double?
    /// Codec level as the bitstream signals it: H.264 level × 10 (41 = 4.1), HEVC `general_level_idc`
    /// = level × 30 (153 = 5.1, 183 = 6.1). For information (stats overlay).
    public var level: Int?
    public var colorSpace: String?
    public var colorRange: String?
    public var dolbyVision: DolbyVision?
    public var hdr10Plus = false
    /// Set by the backend; see `DynamicRange.from(colorTransfer:dolbyVision:hdr10Plus:)`.
    public var dynamicRange: DynamicRange = .sdr

    // Audio detail
    public var samplingRate: Int?
    public var bitrate: Int?
    /// Dolby Atmos, as reported by the backend.
    public var isAtmos = false

    /// Subtitles with sound descriptions (SDH/CC): the backend's flag, else the track's name.
    public var isSDH: Bool {
        guard kind == .subtitle else { return false }
        if let hearingImpaired { return hearingImpaired }
        return Self.names(self, contain: ["sdh", "closed caption", "hearing impaired", "deaf"])
    }

    /// An audio description track (narration of what's on screen, for blind and low-vision
    /// viewers). No backend flag is verified yet, so this reads the track's name.
    public var describesVideo: Bool {
        kind == .audio && Self.names(self, contain: ["audio description", "audio-description", "descriptive",
                                                     "described video", "visually impaired", "visual impaired"])
    }

    private static func names(_ stream: MediaStream, contain words: [String]) -> Bool {
        let text = [stream.title, stream.displayTitle, stream.extendedDisplayTitle].compactMap(\.self)
            .joined(separator: " ").lowercased()
        return words.contains { text.contains($0) }
    }

    public init(id: String, kind: Kind) {
        self.id = id
        self.kind = kind
    }

    public var isExternal: Bool { key != nil }
}

public enum DynamicRange: Sendable, Hashable, Codable {
    case sdr, hdr10, hdr10Plus, hlg
    case dolbyVision(profile: Int?)
}

public extension DynamicRange {
    /// From FFmpeg-style stream fields. Dolby Vision takes precedence: a profile 8.1 stream is
    /// also HDR10-compatible, but the player should treat it as Dolby Vision.
    static func from(colorTransfer: String?, dolbyVision: DolbyVision?, hdr10Plus: Bool) -> DynamicRange {
        if let dolbyVision { return .dolbyVision(profile: dolbyVision.profile) }
        switch colorTransfer {
        case "smpte2084": return hdr10Plus ? .hdr10Plus : .hdr10
        case "arib-std-b67": return .hlg
        default: return .sdr
        }
    }

    var isHDR: Bool { self != .sdr }
}

/// Dolby Vision configuration of a video stream.
public struct DolbyVision: Sendable, Equatable, Codable {
    public let profile: Int?
    public let level: Int?
    /// Base-layer compatibility ID: 1 = HDR10 (profile 8.1), 4 = HLG, 6 = Blu-ray HDR10 (profile 7), 0 = none (profile 5).
    public let baseLayerCompatibility: Int?
    public let hasEnhancementLayer: Bool
    public let version: String?

    public init(profile: Int?, level: Int?, baseLayerCompatibility: Int?, hasEnhancementLayer: Bool, version: String?) {
        self.profile = profile
        self.level = level
        self.baseLayerCompatibility = baseLayerCompatibility
        self.hasEnhancementLayer = hasEnhancementLayer
        self.version = version
    }
}
