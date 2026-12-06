import Foundation
import MediaCore
import os

/// What a server's downloads hold, taken when a play starts.
struct LocalCopies: Sendable {
    /// Finished files by part ID.
    var files: [String: URL] = [:]
    /// The saved details of each downloaded title.
    var details: [ItemID: MediaItemDetail] = [:]

    var isEmpty: Bool { files.isEmpty }
}

/// A server's backend for playing, with its downloads in front: a downloaded part plays from its
/// file, and a downloaded title opens from its saved details when the server can't be reached.
/// Everything else goes to the server, connected only when first needed, so a downloaded title
/// starts at once with no network.
struct LocalFirstBackend: MediaServerBackend {
    let serverID: String
    let local: LocalCopies
    /// The server's backend if it is connected already (needed for calls that can't wait).
    let connected: (any MediaServerBackend)?
    /// Connects to the server (or throws when it can't be reached).
    let remote: @Sendable () async throws -> any MediaServerBackend

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Downloads")

    var connectionKind: ServerConnection.Kind? { connected?.connectionKind }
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
    /// connection that may never come.
    func item(_ id: ItemID) async throws -> MediaItemDetail {
        guard let saved = local.details[id] else { return try await server().item(id) }
        guard let connected else { return saved }
        do {
            var fresh = try await connected.item(id)
            // The saved copy describes the file on disk (it may be a converted one).
            fresh.item.media = saved.item.media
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

    func convertsVideo() async -> Bool? {
        guard let connected else { return false }
        return await connected.convertsVideo()
    }

    func stopTranscode(_ source: PlaybackSource) async {
        await connected?.stopTranscode(source)
    }

    func subtitleURL(for stream: MediaStream) -> URL? { connected?.subtitleURL(for: stream) }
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
