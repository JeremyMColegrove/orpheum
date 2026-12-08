import Foundation

/// Signs in to one backend and finds its servers. One implementation per backend
/// (`PlexAccountProvider`; a Jellyfin provider would sign in to one server with Quick Connect).
/// AppCore uses only this protocol; the concrete provider is chosen in its composition root.
public protocol AccountProvider: Sendable {
    var backend: BackendKind { get }
    /// The service's name for the UI, e.g. "Plex" in "Sign in with Plex".
    var displayName: String { get }
    /// Runs a link-code sign-in. Cancel by dropping the stream.
    func signIn() -> AsyncThrowingStream<SignInEvent, Error>
    /// Re-checks a saved session and returns the up-to-date account.
    /// Throws `MediaError.unauthorized` when the sign-in is no longer valid.
    func refresh(_ session: AccountSession) async throws -> Account
    /// Every server the account can use.
    func servers(for session: AccountSession) async throws -> [MediaServer]
    /// Chooses a working connection to `server` and returns a client for it.
    func connect(to server: MediaServer, session: AccountSession) async throws -> any MediaServerBackend
    /// The household's members (Plex Home); empty when the account has none or the backend has no such thing.
    func homeUsers(for session: AccountSession) async throws -> [HomeUser]
    /// Becomes `user`, from any member's session. Throws `MediaError.wrongPIN` for a wrong PIN.
    func switchUser(to user: HomeUser, pin: String?, from session: AccountSession) async throws -> AccountSession
}

public extension AccountProvider {
    func homeUsers(for session: AccountSession) async throws -> [HomeUser] { [] }
    func switchUser(to user: HomeUser, pin: String?, from session: AccountSession) async throws -> AccountSession {
        throw MediaError.unsupported
    }
}

/// Everything the app needs from one media server. All values are in MediaCore's units:
/// seconds (`TimeInterval`), `Date`, and opaque keys the backend issued.
public protocol MediaServerBackend: Sendable {
    var serverID: String { get }
    /// Local, remote or relay, for the stats overlay; nil when the backend doesn't say.
    var connectionKind: ServerConnection.Kind? { get }
    func libraries() async throws -> [Library]
    /// Pages through a library. `type` nil means the library's own type (movies, shows, artists).
    /// `updatedSince` limits to items whose metadata or watch state changed at or after that time
    /// (for incremental sync), in the server's clock. An item may be yielded more than once.
    func items(in library: Library, type: ItemType?, updatedSince: Date?) -> AsyncThrowingStream<[MediaItem], Error>
    /// How many items of `type` (nil: the library's own type) the library holds, without listing them.
    /// Sync compares it with the cache to notice deletions.
    func itemCount(in library: Library, type: ItemType?) async throws -> Int
    /// Lean: what playing needs (markers, chapters, streams).
    func item(_ id: ItemID) async throws -> MediaItemDetail
    /// For the detail screen: also extras (trailers, featurettes) and reviews, when the backend
    /// has them. Defaults to `item(_:)`.
    func itemWithExtras(_ id: ItemID) async throws -> MediaItemDetail
    /// Seasons of a show, episodes of a season, albums of an artist, tracks of an album.
    func children(of id: ItemID) async throws -> [MediaItem]
    /// A resized image. May carry a credential in the query: never log it.
    func imageURL(for image: ImageRef, width: Int, height: Int) -> URL?
    /// Checks the server will stream `part` to us, then returns what a player needs. Refusals
    /// surface here as typed errors (e.g. `remoteStreamingNotAllowed`), not as a silent player failure.
    func playbackSource(for part: MediaPart) async throws -> PlaybackSource
    /// Download URL for a sidecar subtitle (`stream.isExternal`); nil for embedded streams.
    func subtitleURL(for stream: MediaStream) -> URL?
    /// Where to fetch `part`'s original file to keep it on this device. Any credential is in
    /// `headers`, never the URL, because the request is handed to the system's download service.
    /// Throws `MediaError.unsupported` when the backend can't.
    func downloadSource(for part: MediaPart) async throws -> PlaybackSource
    /// Asks the server to convert a title into a file to keep; returns the conversion's ID.
    /// Throws `MediaError.unsupported` when the backend can't.
    func startConversion(_ request: ConversionRequest) async throws -> String
    /// Where a conversion is. Throws `MediaError.notFound` when the server no longer has it.
    func conversionState(_ id: String) async throws -> ConversionState
    /// What the finished conversion holds (container, codecs, streams), so the planner plans for
    /// the file kept rather than the original.
    func convertedMedia(_ id: String) async throws -> MediaVersion
    /// Where to fetch the finished conversion; any credential is in `headers`, as for `downloadSource`.
    func convertedSource(_ id: String) async throws -> PlaybackSource
    /// Stops a conversion, or deletes its file from the server (best effort).
    func removeConversion(_ id: String) async
    /// The title's copy on this device, when it was downloaded (a quality step played from the file).
    func localCopy(of id: ItemID) -> LocalCopy?
    /// The server can be streamed from now; false when only downloads can play.
    var canStream: Bool { get }
    func reportProgress(_ progress: PlaybackProgress) async throws
    func markWatched(_ id: ItemID, watched: Bool) async throws
    /// The scrubber pictures for `part`, when `part.hasPreviewThumbnails`; nil when there are none.
    func previewThumbnails(for part: MediaPart) async throws -> PreviewThumbnails?
    /// A stream the server converts to `request.quality` (HLS, H.264), from the start of the file.
    /// Throws `MediaError.unsupported` when the backend can't convert.
    func transcodedSource(_ request: TranscodeRequest) async throws -> PlaybackSource
    /// Whether the server converts video at all: false when it is known not to (no transcoder, or
    /// it's turned off), nil when it can't tell. A refused conversion teaches the session too.
    func convertsVideo() async -> Bool?
    /// Tells the server it can stop converting (best effort).
    func stopTranscode(_ source: PlaybackSource) async
    /// The server's playlists, or nil when this backend has none.
    var playlists: (any PlaylistBackend)? { get }
}

/// Lists and edits one server's playlists, as the signed-in user. Every call is one or a few
/// requests; nothing is cached here (AppCore keeps the copy the UI shows).
///
/// Edits to a playlist's contents take the `Playlist` itself, so they can be checked against its
/// kind and smartness (`Playlist.rejection(for:)`) before anything is sent: those throw
/// `PlaylistRejection`. Everything else throws `MediaError`; a playlist or entry that no longer
/// exists is `MediaError.notFound`.
public protocol PlaylistBackend: Sendable {
    var capabilities: PlaylistCapabilities { get }
    /// Every playlist the user can see on this server.
    func playlists() async throws -> [Playlist]
    /// One playlist's current fields. Throws `MediaError.notFound` when it's gone.
    func playlist(_ id: PlaylistID) async throws -> Playlist
    /// The entries in order, a page at a time. Entries the backend can't read are left out.
    func entries(of id: PlaylistID) -> AsyncThrowingStream<[PlaylistEntry], Error>
    /// A new playlist holding `items` (containers add what they hold), or empty. Items that
    /// `kind` doesn't take are refused before anything is created.
    func create(title: String, kind: Playlist.Kind, items: [MediaItem]) async throws -> Playlist
    /// Appends `items` (containers add what they hold).
    func add(_ items: [MediaItem], to playlist: Playlist) async throws -> PlaylistAddResult
    /// Puts `entry` right after `after`, or first when `after` is nil. For a whole new order, send
    /// the moves `PlaylistReorder.moves(from:to:)` gives.
    func move(_ entry: PlaylistEntryID, after: PlaylistEntryID?, in playlist: Playlist) async throws
    /// Removes entries, one request each, in order. An entry already gone is skipped.
    func remove(_ entries: [PlaylistEntryID], from playlist: Playlist) async throws
    /// Empties the playlist, keeping the playlist itself.
    func removeAll(from playlist: Playlist) async throws
    /// Renames and/or redescribes the playlist (nil leaves a field as it is; an empty summary
    /// clears it). Returns the playlist as the server now has it.
    func update(_ id: PlaylistID, title: String?, summary: String?) async throws -> Playlist
    /// Sets the playlist's picture (JPEG or PNG data). `MediaError.unsupported` when the backend can't.
    func setImage(_ imageData: Data, for id: PlaylistID) async throws
    /// Deletes the playlist (not its items).
    func delete(_ id: PlaylistID) async throws
}

public extension MediaServerBackend {
    var connectionKind: ServerConnection.Kind? { nil }
    func previewThumbnails(for part: MediaPart) async throws -> PreviewThumbnails? { nil }
    func transcodedSource(_ request: TranscodeRequest) async throws -> PlaybackSource { throw MediaError.unsupported }
    func downloadSource(for part: MediaPart) async throws -> PlaybackSource { throw MediaError.unsupported }
    func startConversion(_ request: ConversionRequest) async throws -> String { throw MediaError.unsupported }
    func conversionState(_ id: String) async throws -> ConversionState { throw MediaError.unsupported }
    func convertedMedia(_ id: String) async throws -> MediaVersion { throw MediaError.unsupported }
    func convertedSource(_ id: String) async throws -> PlaybackSource { throw MediaError.unsupported }
    func removeConversion(_ id: String) async {}
    func localCopy(of id: ItemID) -> LocalCopy? { nil }
    var canStream: Bool { true }
    func convertsVideo() async -> Bool? { nil }
    func stopTranscode(_ source: PlaybackSource) async {}
    var playlists: (any PlaylistBackend)? { nil }

    func items(in library: Library) -> AsyncThrowingStream<[MediaItem], Error> {
        items(in: library, type: nil, updatedSince: nil)
    }

    func items(in library: Library, updatedSince: Date?) -> AsyncThrowingStream<[MediaItem], Error> {
        items(in: library, type: nil, updatedSince: updatedSince)
    }
}

public extension MediaServerBackend {
    func itemWithExtras(_ id: ItemID) async throws -> MediaItemDetail { try await item(id) }
}
