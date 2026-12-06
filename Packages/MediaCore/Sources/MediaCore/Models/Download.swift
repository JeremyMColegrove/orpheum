import Foundation

/// What a download keeps: the original file, or one the server converts first.
public enum DownloadQuality: Sendable, Hashable, Codable {
    case original
    /// Video converted to at most this bitrate and size.
    case video(StreamQuality)
    /// Lossless audio converted to a compressed format at this bitrate (kbps).
    case audio(bitrate: Int)

    public var isOriginal: Bool { self == .original }
}
