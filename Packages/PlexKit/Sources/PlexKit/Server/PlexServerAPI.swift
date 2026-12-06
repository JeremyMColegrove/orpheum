import Foundation
import MediaCore
import os

/// Talks to one Plex Media Server over a chosen connection.
struct PlexServerAPI: MediaServerBackend {
    let connection: ServerConnection
    let http: PlexHTTPClient
    let token: String
    let pageSize: Int

    var serverID: String { connection.server.id }
    var connectionKind: ServerConnection.Kind? { connection.kind }

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "PlexKit.Server")

    /// - Parameter token: the server's own `accessToken` when it has one (always for shared
    ///   servers); otherwise the account token.
    init(connection: ServerConnection, token: String, client: ClientInfo, session: URLSession = .shared, pageSize: Int = 200) {
        self.connection = connection
        // A 401 from one server means that server refused us, not that the account is signed out.
        self.http = PlexHTTPClient(session: session, client: client, unauthorized: .serverAccessDenied)
        self.token = token
        self.pageSize = pageSize
    }

    /// Uses the server's own token, falling back to the account token.
    init(connection: ServerConnection, accountToken: String, client: ClientInfo, session: URLSession = .shared, pageSize: Int = 200) {
        self.init(connection: connection, token: connection.server.accessToken ?? accountToken, client: client,
                  session: session, pageSize: pageSize)
    }

    // MARK: Library

    func libraries() async throws -> [Library] {
        let response = try await http.decode(ContainerResponse<DirectoryContainer>.self,
                                             from: Endpoint.sections(self))
        return (response.MediaContainer.Directory ?? []).compactValues().map { $0.library(serverID: serverID) }
    }

    /// With `updatedSince`, runs two listings: `updatedAt>=` (metadata and files) and `lastViewedAt>=`
    /// (watching doesn't change `updatedAt`, verified). Items in both are yielded once.
    func items(in library: Library, type: ItemType?, updatedSince: Date?) -> AsyncThrowingStream<[MediaItem], Error> {
        let type = type ?? library.type
        let windows: [[URLQueryItem]] = updatedSince.map { since in
            [Endpoint.changedSince(.updatedAt, since), Endpoint.changedSince(.lastViewedAt, since)]
        } ?? [[]]
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var seen = Set<String>()
                    for window in windows {
                        let ranges = try await dynamicRanges(in: library, type: type, filters: window)
                        for try await page in pages(in: library, type: type, filters: window) {
                            var items = page.filter { seen.insert($0.id.key).inserted }
                            if let ranges { items = items.map { ranges.annotate($0) } }
                            if !items.isEmpty { continuation.yield(items) }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func itemCount(in library: Library, type: ItemType?) async throws -> Int {
        let request = Endpoint.items(self, library: library, type: type ?? library.type, filters: [], start: 0, size: 0)
        let page = try await http.decode(ContainerResponse<MetadataContainer>.self, from: request).MediaContainer
        guard let total = page.totalSize ?? page.size else { throw MediaError.decoding(underlying: "no totalSize in count response") }
        return total
    }

    /// Pages through one listing.
    func pages(in library: Library, type: ItemType, filters: [URLQueryItem]) -> AsyncThrowingStream<[MediaItem], Error> {
        let serverID = serverID
        return paged("library \(library.id)", logger: Self.logger,
                     request: { Endpoint.items(self, library: library, type: type, filters: filters, start: $0, size: $1) },
                     transform: { { $0.item(serverID: serverID) } })
    }

    /// Pages through a listing; `request(start, size)` builds each page's request, and
    /// `transform()` makes the mapping for one run (it may keep state across pages). Items that
    /// don't decode are skipped and logged; paging advances by what the server returned, so they
    /// can't cause a loop.
    func paged<T: Sendable>(_ listing: String, logger: Logger,
                            request: @escaping @Sendable (_ start: Int, _ size: Int) -> PlexRequest,
                            transform: @escaping @Sendable () -> (MetadataDTO) -> T) -> AsyncThrowingStream<[T], Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let map = transform()
                    var start = 0
                    while true {
                        let page = try await http.decode(ContainerResponse<MetadataContainer>.self, from: request(start, pageSize)).MediaContainer
                        let raw = page.Metadata ?? []
                        let values = raw.compactValues().map(map)
                        if values.count < raw.count {
                            logger.error("Skipped \(raw.count - values.count) undecodable items in \(listing, privacy: .public)")
                        }
                        if !values.isEmpty { continuation.yield(values) }
                        start += raw.count
                        if raw.isEmpty || (page.totalSize.map { start >= $0 } ?? (raw.count < pageSize)) { break }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Listings carry no streams, so HDR comes from Plex's own boolean filters (verified): `dovi=1`,
    /// `hdr10plus=1` and `hdr=1` (HDR10-compatible: includes DV profile 8 but not profile 5).
    /// Nil for types without video.
    func dynamicRanges(in library: Library, type: ItemType, filters: [URLQueryItem]) async throws -> ListingDynamicRanges? {
        guard type == .movie || type == .episode else { return nil }
        func keys(_ flag: String) async throws -> Set<String> {
            var keys = Set<String>()
            for try await page in pages(in: library, type: type, filters: filters + [URLQueryItem(name: flag, value: "1")]) {
                keys.formUnion(page.map(\.id.key))
            }
            return keys
        }
        return ListingDynamicRanges(dolbyVision: try await keys("dovi"), hdr10Plus: try await keys("hdr10plus"), hdr: try await keys("hdr"))
    }

    func item(_ id: ItemID) async throws -> MediaItemDetail {
        try await item(id, extras: false)
    }

    func itemWithExtras(_ id: ItemID) async throws -> MediaItemDetail {
        try await item(id, extras: true)
    }

    private func item(_ id: ItemID, extras: Bool) async throws -> MediaItemDetail {
        let response = try await http.decode(ContainerResponse<MetadataContainer>.self,
                                             from: Endpoint.metadata(self, ratingKey: id.key, extras: extras))
        guard let dto = (response.MediaContainer.Metadata ?? []).compactValues().first else { throw MediaError.notFound }
        return dto.detail(serverID: serverID)
    }

    func children(of id: ItemID) async throws -> [MediaItem] {
        let container = try await http.decode(ContainerResponse<MetadataContainer>.self,
                                              from: Endpoint.children(self, ratingKey: id.key)).MediaContainer
        let items = (container.Metadata ?? []).compactValues().map { $0.item(serverID: serverID) }
        // An artist's `children` leaves albums out: some artists get none (`size: 0`), others only
        // some, although every one of those albums names them as its artist (verified:
        // 38 of 85 artists on the test server). The library's album listing, filtered by artist,
        // has them all, so artists use that.
        if container.viewGroup?.value == "album", let section = container.librarySectionID?.value {
            let response = try await http.decode(ContainerResponse<MetadataContainer>.self,
                                                 from: Endpoint.artistAlbums(self, section: section, artistKey: id.key))
            return (response.MediaContainer.Metadata ?? []).compactValues().map { $0.item(serverID: serverID) }
        }
        return items
    }

    // MARK: URLs for players and image loaders (token in the query; never log these)

    /// Absolute URLs (cast photos hosted by plex.tv) are returned unchanged and never get the server token.
    func imageURL(for image: ImageRef, width: Int, height: Int) -> URL? {
        let path = image.rawValue
        if path.hasPrefix("http://") || path.hasPrefix("https://") { return URL(string: path) }
        return url(path: "/photo/:/transcode", query: [
            URLQueryItem(name: "width", value: String(width)),
            URLQueryItem(name: "height", value: String(height)),
            URLQueryItem(name: "minSize", value: "1"),
            URLQueryItem(name: "upscale", value: "1"),
            URLQueryItem(name: "url", value: path),
        ])
    }

    /// Direct play. First asks for one byte, reading only the status, so a refusal becomes a typed
    /// error instead of a silent player failure, and a server that ignores `Range` can't make us
    /// download the whole file.
    func playbackSource(for part: MediaPart) async throws -> PlaybackSource {
        // Plex's online extras (trailers) can point straight at their host: play that as is, and
        // never send the server's token there.
        if let external = Self.externalURL(part.key) { return PlaybackSource(url: external) }
        do {
            try await http.checkStatus(of: Endpoint.directPlayProbe(self, part: part))
        } catch let error as MediaError {
            throw Self.playbackError(error, over: connection.kind)
        }
        return PlaybackSource(url: url(path: part.key, query: []))
    }

    /// Plex refuses remote playback of personal media when neither the owner nor the viewer has the
    /// required subscription. NOT VERIFIED (the test account has Plex Pass, so it can't be reproduced): we
    /// assume the refusal is HTTP 403 on a non-local connection. Local playback is never affected.
    /// A part key that is a whole web address rather than a path on the server.
    static func externalURL(_ key: String) -> URL? {
        guard key.hasPrefix("http://") || key.hasPrefix("https://"), let url = URL(string: key), url.host != nil else { return nil }
        return url
    }

    static func playbackError(_ error: MediaError, over kind: ServerConnection.Kind) -> MediaError {
        if error == .http(status: 403), kind != .local { return .remoteStreamingNotAllowed }
        return error
    }

    /// The part's file with the token and client identity as headers (byte ranges work with the
    /// token in a header, verified), so the URL itself carries no credential.
    func downloadSource(for part: MediaPart) async throws -> PlaybackSource {
        // Online extras live on another host: never send the server's token there.
        guard Self.externalURL(part.key) == nil else { throw MediaError.unsupported }
        let request = Endpoint.request(self, part.key)
        return PlaybackSource(url: request.url, headers: http.client.plexHeaders(token: token).filter { $0.key != "Accept" })
    }

    func subtitleURL(for stream: MediaStream) -> URL? {
        stream.key.map { url(path: $0, query: []) }
    }

    func url(path: String, query: [URLQueryItem]) -> URL {
        connection.baseURL.plexURL(path: path, query: query + [URLQueryItem(name: "X-Plex-Token", value: token)])
    }

    // MARK: Preview thumbnails

    func previewThumbnails(for part: MediaPart) async throws -> PreviewThumbnails? {
        guard part.hasPreviewThumbnails else { return nil }
        let data = try await http.data(for: Endpoint.previewIndex(self, partID: part.id))
        do {
            return try BIFParser.parse(data)
        } catch {
            throw MediaError.decoding(underlying: String(describing: error))
        }
    }

    // MARK: Progress

    func reportProgress(_ progress: PlaybackProgress) async throws {
        _ = try await http.data(for: Endpoint.timeline(self, progress: progress))
    }

    func markWatched(_ id: ItemID, watched: Bool) async throws {
        _ = try await http.data(for: Endpoint.scrobble(self, ratingKey: id.key, watched: watched))
    }

    // MARK: Requests

    enum Endpoint {
        static func request(_ api: PlexServerAPI, _ path: String, _ query: [URLQueryItem] = []) -> PlexRequest {
            PlexRequest(baseURL: api.connection.baseURL, path: path, query: query, token: api.token)
        }

        /// The preview thumbnails (BIF) of a part. A few MB for a movie, so a longer timeout.
        static func previewIndex(_ api: PlexServerAPI, partID: String) -> PlexRequest {
            var request = request(api, "/library/parts/\(partID)/indexes/sd")
            request.timeout = 60
            return request
        }

        static func sections(_ api: PlexServerAPI) -> PlexRequest {
            request(api, "/library/sections")
        }

        enum ChangeField: String {
            case updatedAt, lastViewedAt
        }

        /// Encodes as `updatedAt%3E=<seconds>`, i.e. field >= seconds (inclusive). Plex silently ignores
        /// unknown filter names, so a typo here would quietly turn every sync into a full sync.
        static func changedSince(_ field: ChangeField, _ date: Date) -> [URLQueryItem] {
            [URLQueryItem(name: "\(field.rawValue)>", value: String(Int(date.timeIntervalSince1970)))]
        }

        static func items(_ api: PlexServerAPI, library: Library, type: ItemType, updatedSince: Date?, start: Int, size: Int) -> PlexRequest {
            items(api, library: library, type: type, filters: updatedSince.map { changedSince(.updatedAt, $0) } ?? [], start: start, size: size)
        }

        /// `includeGuids=1` adds `Guid[]` (imdb/tmdb/tvdb) to every item (verified), which
        /// cross-server matching needs.
        static func items(_ api: PlexServerAPI, library: Library, type: ItemType, filters: [URLQueryItem], start: Int, size: Int) -> PlexRequest {
            var query: [URLQueryItem] = []
            if let number = type.plexTypeNumber { query.append(URLQueryItem(name: "type", value: String(number))) }
            query.append(URLQueryItem(name: "includeGuids", value: "1"))
            query += filters
            // Both are needed: without Start, Plex may omit totalSize.
            query.append(URLQueryItem(name: "X-Plex-Container-Start", value: String(start)))
            query.append(URLQueryItem(name: "X-Plex-Container-Size", value: String(size)))
            return request(api, "/library/sections/\(library.id)/all", query)
        }

        /// `extras`: trailers, featurettes and reviews too (the detail screen; playing doesn't need them).
        static func metadata(_ api: PlexServerAPI, ratingKey: String, extras: Bool = false) -> PlexRequest {
            var query = [URLQueryItem(name: "includeMarkers", value: "1"), URLQueryItem(name: "includeChapters", value: "1")]
            if extras {
                query += [URLQueryItem(name: "includeExtras", value: "1"), URLQueryItem(name: "includeReviews", value: "1")]
            }
            return request(api, "/library/metadata/\(ratingKey)", query)
        }

        /// An artist's albums from its library's listing (where `children` comes back empty).
        static func artistAlbums(_ api: PlexServerAPI, section: Int, artistKey: String) -> PlexRequest {
            request(api, "/library/sections/\(section)/all", [
                URLQueryItem(name: "type", value: String(ItemType.album.plexTypeNumber ?? 9)),
                URLQueryItem(name: "artist.id", value: artistKey),
                URLQueryItem(name: "includeGuids", value: "1"),
            ])
        }

        static func children(_ api: PlexServerAPI, ratingKey: String) -> PlexRequest {
            request(api, "/library/metadata/\(ratingKey)/children", [URLQueryItem(name: "includeGuids", value: "1")])
        }

        static func directPlayProbe(_ api: PlexServerAPI, part: MediaPart) -> PlexRequest {
            var request = request(api, part.key)
            request.headers["Range"] = "bytes=0-0"
            return request
        }

        static func timeline(_ api: PlexServerAPI, progress: PlaybackProgress) -> PlexRequest {
            request(api, "/:/timeline", [
                URLQueryItem(name: "ratingKey", value: progress.item.key),
                URLQueryItem(name: "key", value: "/library/metadata/\(progress.item.key)"),
                URLQueryItem(name: "state", value: progress.state.rawValue),
                // Clamped: an engine can report NaN (an invalid CMTime), which `Int(_:)` traps on.
                URLQueryItem(name: "time", value: String(max(0, SafeMath.clampedInt(progress.position * 1000)))),
                URLQueryItem(name: "duration", value: String(max(0, SafeMath.clampedInt(progress.duration * 1000)))),
            ])
        }

        static func scrobble(_ api: PlexServerAPI, ratingKey: String, watched: Bool) -> PlexRequest {
            request(api, watched ? "/:/scrobble" : "/:/unscrobble", [
                URLQueryItem(name: "key", value: ratingKey),
                URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library"),
            ])
        }
    }
}

/// Which items of one listing Plex's HDR filters matched.
struct ListingDynamicRanges: Sendable {
    let dolbyVision: Set<String>
    let hdr10Plus: Set<String>
    let hdr: Set<String>

    /// Plex filters match an item, not a version, so every video version of a matched item gets the
    /// range. Item detail has the exact per-version value.
    func annotate(_ item: MediaItem) -> MediaItem {
        let key = item.id.key
        let range: DynamicRange = if dolbyVision.contains(key) { .dolbyVision(profile: nil) }
            else if hdr10Plus.contains(key) { .hdr10Plus }
            else if hdr.contains(key) { .hdr10 }
            else { .sdr }
        var item = item
        for index in item.media.indices where item.media[index].videoCodec != nil {
            item.media[index].dynamicRange = range
        }
        return item
    }
}
