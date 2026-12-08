import Foundation

/// What a download keeps: the original file, or one the server converts first.
public enum DownloadQuality: Sendable, Hashable, Codable {
    case original
    /// Video converted to at most this bitrate and size.
    case video(StreamQuality)
    /// Lossless audio converted to a compressed format at this bitrate (kbps).
    case audio(bitrate: Int)

    public var isOriginal: Bool { self == .original }

    /// The step of the video quality list this is (`.original` for the original); nil for music,
    /// which has no quality list when it plays.
    public var streamQuality: StreamQuality? {
        switch self {
        case .original: .original
        case let .video(quality): quality
        case .audio: nil
        }
    }

    /// Music's Space Saver: AAC at 256 kbps, which listeners can't tell from lossless.
    public static let spaceSaver = DownloadQuality.audio(bitrate: 256)

    /// The bitrate a converted file is made at (kbps); nil for the original.
    public var bitrate: Int? {
        switch self {
        case .original: nil
        case let .video(quality): quality.maxBitrate
        case let .audio(bitrate): bitrate
        }
    }

    /// What `item` really needs: a conversion only when it makes the file smaller. A video at or
    /// below the chosen bitrate, and a song already in a lossy format, download as they are.
    public func effective(for item: MediaItem) -> DownloadQuality {
        guard let media = item.media.first else { return self }
        switch self {
        case .original:
            return .original
        case let .video(quality):
            guard let limit = quality.maxBitrate else { return .original }
            if let fileBitrate = media.bitrate, fileBitrate <= limit { return .original }
            return self
        case .audio:
            guard let codec = media.audioCodec?.lowercased() else { return self }
            return Self.losslessAudio.contains(codec) ? self : .original
        }
    }

    /// Audio codecs Space Saver converts; everything else is already compressed.
    static let losslessAudio: Set<String> = ["flac", "alac", "wav", "aiff", "pcm", "ape", "wavpack", "dsd"]

    /// Bytes a converted copy of `duration` seconds is likely to take; nil for the original.
    public func estimatedSize(duration: TimeInterval) -> Int64? {
        guard let bitrate, duration > 0 else { return nil }
        return Int64(Double(bitrate) * 1000 / 8 * duration)
    }
}

/// A conversion for keeping: the server makes a whole file at `quality`, then serves it.
public struct ConversionRequest: Sendable, Equatable {
    public let item: ItemID
    /// The version's position in `MediaItem.media`.
    public let versionIndex: Int
    public let partIndex: Int
    /// Never `.original`.
    public let quality: DownloadQuality

    public init(item: ItemID, versionIndex: Int = 0, partIndex: Int = 0, quality: DownloadQuality) {
        self.item = item
        self.versionIndex = versionIndex
        self.partIndex = partIndex
        self.quality = quality
    }
}

/// A video downloaded to this device: one step of the title's quality list, played from the file
/// instead of the server.
public struct LocalCopy: Sendable, Equatable {
    /// The step it was downloaded at (`.original`: the original file itself).
    public let quality: StreamQuality
    /// The file on disk, described as it is (a converted copy's own container, codecs and streams).
    public let version: MediaVersion
    public let file: URL
    /// The server part it is a copy of, so it is used only for that version of the title.
    public let originalPartID: String

    public init(quality: StreamQuality, version: MediaVersion, file: URL, originalPartID: String) {
        self.quality = quality
        self.version = version
        self.file = file
        self.originalPartID = originalPartID
    }
}

/// Where a server's conversion is.
public enum ConversionState: Sendable, Equatable {
    /// 0…1.
    case converting(progress: Double)
    /// The file is finished and can be downloaded.
    case ready
    /// The server couldn't make it; the reason, when it gave one.
    case failed(String?)
}
