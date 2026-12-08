import Foundation
import MediaCore
import os
import Synchronization

/// What a server's downloads hold, taken when a play starts.
struct LocalCopies: Sendable {
    /// Files that stand in for the server's part of the same ID: originals, and songs (music has
    /// no quality list, so its copy, converted or not, simply plays).
    var files: [String: URL] = [:]
    /// Downloaded videos, each a step of its quality list (`LocalCopy`), the session's to choose.
    var videos: [ItemID: LocalCopy] = [:]
    /// The saved details of each downloaded title.
    var details: [ItemID: MediaItemDetail] = [:]
    /// Kept sidecar subtitles, by stream ID: used in place of the server's, online or not.
    var subtitles: [String: URL] = [:]

    var isEmpty: Bool { files.isEmpty && videos.isEmpty }
}

/// A server's backend for playing, with its downloads in front. A downloaded video is offered to
/// the session as a quality step (`localCopy`), which decides when to play it; a downloaded original
/// or song plays from its file in place of the server's. A downloaded title opens from its saved
/// details when the server can't be reached. Everything else goes to the server, connected only
/// when first needed, so a downloaded title starts at once with no network.
struct LocalFirstBackend: MediaServerBackend {
    let serverID: String
    let local: LocalCopies
    /// Connects to the server (or throws when it can't be reached).
    let remote: @Sendable () async throws -> any MediaServerBackend
    private let link: ServerLink

    /// - Parameter connected: the server's backend if it is connected already (needed for calls
    ///   that can't wait); `connect` gives it later, when it can be reached again.
    init(serverID: String, local: LocalCopies, connected: (any MediaServerBackend)?,
         remote: @escaping @Sendable () async throws -> any MediaServerBackend) {
        self.serverID = serverID
        self.local = local
        self.remote = remote
        link = ServerLink(connected)
    }

    /// The server's backend while it is connected.
    var connected: (any MediaServerBackend)? { link.backend }

    /// The server can be reached again (a play started without it): from now on it is used as if
    /// it had been connected from the start.
    func connect(_ backend: any MediaServerBackend) { link.backend = backend }

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Downloads")

    var connectionKind: ServerConnection.Kind? { connected?.connectionKind }
    /// Not connected (yet): only what is downloaded plays.
    var canStream: Bool { connected != nil }

    func localCopy(of id: ItemID) -> LocalCopy? { local.videos[id] }
    var playlists: (any PlaylistBackend)? { connected?.playlists }

    private func server() async throws -> any MediaServerBackend {
        if let connected { return connected }
        return try await remote()
    }

    func playbackSource(for part: MediaPart) async throws -> PlaybackSource {
        if let file = local.files[part.id] { return PlaybackSource(url: file) }
        return try await server().playbackSource(for: part)
    }

    /// A downloaded title's details come from the server when it is connected (current watch
    /// state, markers), else from the copy saved with the download, without waiting for a
    /// connection that may never come. A video keeps the server's description of its versions:
    /// its download is a step of its own (`localCopy`), not a replacement of the original.
    func item(_ id: ItemID) async throws -> MediaItemDetail {
        guard let saved = local.details[id] else { return try await server().item(id) }
        guard let connected else { return saved }
        do {
            var fresh = try await connected.item(id)
            // A song plays from its file in place of the server's: it is described as that file.
            if local.videos[id] == nil, saved.item.type == .track { fresh.item.media = saved.item.media }
            return fresh
        } catch let error as MediaError where error.isConnectivity {
            return saved
        }
    }

    func itemWithExtras(_ id: ItemID) async throws -> MediaItemDetail {
        guard local.details[id] != nil, connected == nil else { return try await server().itemWithExtras(id) }
        return try await item(id)
    }

    /// Progress of a downloaded title played without its server is not sent (yet): playing on
    /// shouldn't warn that it isn't saved.
    func reportProgress(_ progress: PlaybackProgress) async throws {
        do {
            try await server().reportProgress(progress)
        } catch let error as MediaError where error.isConnectivity && local.details[progress.item] != nil {
            Self.logger.info("Progress of a downloaded title not sent: the server can't be reached")
        }
    }

    func markWatched(_ id: ItemID, watched: Bool) async throws {
        try await server().markWatched(id, watched: watched)
    }

    func previewThumbnails(for part: MediaPart) async throws -> PreviewThumbnails? {
        guard let connected else { return nil }
        return try await connected.previewThumbnails(for: part)
    }

    func transcodedSource(_ request: TranscodeRequest) async throws -> PlaybackSource {
        try await server().transcodedSource(request)
    }

    /// Not known while the server can't be reached (it may be reached again later).
    func convertsVideo() async -> Bool? {
        guard let connected else { return nil }
        return await connected.convertsVideo()
    }

    func stopTranscode(_ source: PlaybackSource) async {
        await connected?.stopTranscode(source)
    }

    func subtitleURL(for stream: MediaStream) -> URL? { local.subtitles[stream.id] ?? connected?.subtitleURL(for: stream) }
    func imageURL(for image: ImageRef, width: Int, height: Int) -> URL? {
        connected?.imageURL(for: image, width: width, height: height)
    }

    func downloadSource(for part: MediaPart) async throws -> PlaybackSource {
        try await server().downloadSource(for: part)
    }

    func libraries() async throws -> [Library] { try await server().libraries() }
    func items(in library: Library, type: ItemType?, updatedSince: Date?) -> AsyncThrowingStream<[MediaItem], Error> {
        let remote = remote, connected = connected
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let server: any MediaServerBackend
                    if let connected { server = connected } else { server = try await remote() }
                    for try await page in server.items(in: library, type: type, updatedSince: updatedSince) { continuation.yield(page) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    func itemCount(in library: Library, type: ItemType?) async throws -> Int { try await server().itemCount(in: library, type: type) }
    func children(of id: ItemID) async throws -> [MediaItem] { try await server().children(of: id) }
}

/// The server's backend once it is connected, shared by the copies of a `LocalFirstBackend`.
private final class ServerLink: Sendable {
    private let value: Mutex<(any MediaServerBackend)?>

    init(_ backend: (any MediaServerBackend)?) { value = Mutex(backend) }

    var backend: (any MediaServerBackend)? {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
}
