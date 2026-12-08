import Foundation

/// What a player needs to stream one part: the URL plus any headers it must send.
public struct PlaybackSource: Sendable, Equatable {
    public let url: URL
    /// Extra request headers. Empty when the credential is already in the URL.
    public let headers: [String: String]
    /// Ties progress reports to this playback, for backends that track sessions.
    public let playSessionID: String?

    public init(url: URL, headers: [String: String] = [:], playSessionID: String? = nil) {
        self.url = url
        self.headers = headers
        self.playSessionID = playSessionID
    }
}

/// A progress report sent to the server while playing.
public struct PlaybackProgress: Sendable, Equatable {
    public enum State: String, Sendable { case playing, paused, stopped, buffering }

    public let item: ItemID
    public let state: State
    public let position: TimeInterval
    public let duration: TimeInterval
    /// From the `PlaybackSource` being played.
    public let playSessionID: String?

    public init(item: ItemID, state: State, position: TimeInterval, duration: TimeInterval, playSessionID: String? = nil) {
        self.item = item
        self.state = state
        self.position = position
        self.duration = duration
        self.playSessionID = playSessionID
    }
}

/// A server-converted stream at a lower bitrate: the bandwidth fallback (direct play is the default).
public struct StreamQuality: Sendable, Equatable, Hashable, Identifiable, Codable {
    /// Kilobits per second; nil: the original file (direct play).
    public let maxBitrate: Int?
    /// The tallest picture, in lines.
    public let maxHeight: Int?

    public init(maxBitrate: Int?, maxHeight: Int?) {
        self.maxBitrate = maxBitrate
        self.maxHeight = maxHeight
    }

    public var id: String { maxBitrate.map { "\($0)" } ?? "original" }
    public var isOriginal: Bool { maxBitrate == nil }
    /// The picture's width for `maxHeight`, at 16:9.
    public var maxWidth: Int? { maxHeight.map { $0 * 16 / 9 } }

    public static let original = StreamQuality(maxBitrate: nil, maxHeight: nil)

    /// Original, then lower steps (Plex's own ladder, roughly).
    public static let ladder: [StreamQuality] = [
        .original,
        StreamQuality(maxBitrate: 20_000, maxHeight: 1080),
        StreamQuality(maxBitrate: 12_000, maxHeight: 1080),
        StreamQuality(maxBitrate: 8_000, maxHeight: 1080),
        StreamQuality(maxBitrate: 4_000, maxHeight: 720),
        StreamQuality(maxBitrate: 2_000, maxHeight: 720),
        StreamQuality(maxBitrate: 1_000, maxHeight: 480),
    ]

    /// The choices for a file of `bitrate` kbps: original, then every step below the file's bitrate.
    public static func choices(forFileBitrate bitrate: Int?) -> [StreamQuality] {
        guard let bitrate else { return ladder }
        return ladder.filter { $0.maxBitrate.map { $0 < bitrate } ?? true }
    }

    /// The steps a title can play at. From the server (`canStream`): the original, and its
    /// conversions below the file's bitrate when the server converts. A downloaded copy is its own
    /// step and the lowest: nothing below it is offered, since it plays without the network and a
    /// lower stream would only be worse. A downloaded original is the only step.
    public static func playChoices(fileBitrate: Int?, serverConverts: Bool, canStream: Bool,
                                   downloaded: StreamQuality?) -> [StreamQuality] {
        let server = canStream ? (serverConverts ? choices(forFileBitrate: fileBitrate) : [.original]) : []
        guard let downloaded else { return server.isEmpty ? [.original] : server }
        guard let floor = downloaded.maxBitrate else { return [.original] }
        return server.filter { ($0.maxBitrate ?? .max) > floor } + [downloaded]
    }
}

/// What to convert, for `MediaServerBackend.transcodedSource`.
public struct TranscodeRequest: Sendable, Equatable {
    public let item: ItemID
    /// The version's position in `MediaItem.media`.
    public let versionIndex: Int
    public let partIndex: Int
    /// The part's backend ID: the server converts the streams selected on the part, so the chosen
    /// ones are selected there first (`audioStreamID`, `subtitleStreamID`).
    public let partID: String?
    public let quality: StreamQuality
    public let audioStreamID: String?
    /// Burned into the picture; nil: none.
    public let subtitleStreamID: String?
    /// Where the player will start (seconds into the file): the server converts from here first.
    /// The stream still covers the whole file, so player time is file time.
    public let offset: TimeInterval

    public init(item: ItemID, versionIndex: Int, partIndex: Int = 0, partID: String? = nil, quality: StreamQuality,
                audioStreamID: String?, subtitleStreamID: String?, offset: TimeInterval = 0) {
        self.offset = max(0, offset)
        self.partID = partID
        self.item = item
        self.versionIndex = versionIndex
        self.partIndex = partIndex
        self.quality = quality
        self.audioStreamID = audioStreamID
        self.subtitleStreamID = subtitleStreamID
    }
}
