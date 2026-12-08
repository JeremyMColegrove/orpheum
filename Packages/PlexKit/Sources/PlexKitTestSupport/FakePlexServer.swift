import Foundation

/// A Plex account on plex.tv and its one media server, in memory, for tests that would otherwise
/// need a real server and a signed-in account. Answers over `session` (a `URLProtocol`, so the
/// real PlexKit request and decoding code runs) with Plex's own response shapes: recorded,
/// scrubbed fixtures where there are some, and Plex's verified behaviour (docs/plex-api-notes.md)
/// for paging, filters and playlists.
///
/// What it serves:
/// - plex.tv: `api/v2/user`, `resources` (this server, one local HTTPS connection), `home/users`,
///   `pins`. Other tokens get 401.
/// - The server: `identity`, `library/sections`, section listings (`type`, paging, `updatedAt>`,
///   `lastViewedAt>`, `dovi`/`hdr10plus`/`hdr`, `artist.id`, `includeGuids`), metadata and
///   children, part files (byte ranges), pictures, preview indexes set with `setPreviewIndex`,
///   timeline and (un)scrobble, and playlists. Everything but `identity` needs the server or
///   account token. Transcoding, conversions and the download queue are not faked.
///
/// Each fake has its own host and tokens, so tests using different fakes can run in parallel.
public final class FakePlexServer: @unchecked Sendable {
    public static let plexTVHost = "plex.tv"

    public let machineIdentifier: String
    /// The account's token, as sign-in would give it.
    public let accountToken: String
    /// The server's own token, as `resources` lists it.
    public let serverToken: String
    public let host: String
    public let baseURL: URL
    /// Routes to this fake; use it wherever PlexKit takes a `URLSession`.
    public let session: URLSession
    public let ownerUUID = "fake-owner-uuid"

    private let lock = NSLock()
    private var sections: [(key: String, type: String, json: [String: Any])]
    private var items: [String: FakePlexLibrary.Item] = [:]
    private var order: [String] = []
    private var playlists: [String: Playlist] = [:]
    private var playlistOrder: [String] = []
    private var previews: [String: Data] = [:]
    private var _requests: [URLRequest] = []
    /// Unix seconds: moves on with every change, so `updatedAt` and `lastViewedAt` always advance.
    private var now = 1_800_000_000
    private var nextPlaylistKey = 90_000
    private var nextEntryID = 5_000

    private let user: Data
    private let resources: Data

    private struct Playlist {
        let key: String
        var title: String
        var summary = ""
        let type: String
        var thumb: String?
        var entries: [(id: Int, item: String)] = []
        let addedAt: Int
        var updatedAt: Int
    }

    /// - Parameter library: what the server holds; the recorded fixtures by default.
    public init(library: FakePlexLibrary? = nil) throws {
        let library = try library ?? .recorded()
        let id = UUID().uuidString.lowercased()
        machineIdentifier = "fake-machine-\(id)"
        accountToken = "fake-account-token-\(id)"
        serverToken = "fake-server-token-\(id)"
        host = "pms-\(id).fake.test"
        guard let baseURL = URL(string: "https://\(host)") else { preconditionFailure("invalid fake host \(host)") }
        self.baseURL = baseURL
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakePlexURLProtocol.self]
        session = URLSession(configuration: configuration)

        var user = try PlexFixtureFiles.json("plextv/user.json") as? [String: Any] ?? [:]
        user["authToken"] = accountToken
        self.user = try JSONSerialization.data(withJSONObject: user)
        var resources = try PlexFixtureFiles.json("plextv/resources.json") as? [[String: Any]] ?? []
        for index in resources.indices where (resources[index]["provides"] as? String ?? "").contains("server") {
            resources[index]["clientIdentifier"] = machineIdentifier
            resources[index]["accessToken"] = serverToken
            resources[index]["name"] = "Fake Plex Server"
            resources[index]["connections"] = [["protocol": "https", "address": host, "port": 443, "uri": baseURL.absoluteString,
                                                "local": true, "relay": false, "IPv6": false]]
        }
        self.resources = try JSONSerialization.data(withJSONObject: resources)

        sections = library.sections.map { ($0["key"] as? String ?? "", $0["type"] as? String ?? "", $0) }
        for item in library.items {
            items[item.key] = item
            order.append(item.key)
        }
        for seed in library.playlists {
            nextPlaylistKey += 1
            var playlist = Playlist(key: String(nextPlaylistKey), title: seed.title, type: seed.type, addedAt: now, updatedAt: now)
            _ = append(seed.keys.flatMap(leaves(of:)), to: &playlist)
            playlists[playlist.key] = playlist
            playlistOrder.append(playlist.key)
        }
        FakePlexURLProtocol.register(self)
    }

    deinit {
        FakePlexURLProtocol.unregister(host: host, token: accountToken)
        session.invalidateAndCancel()
    }

    /// Every request received, plex.tv's included, in order.
    public var requests: [URLRequest] { lock.withLock { _requests } }

    /// Preview thumbnails (a BIF file) for a part, served at `/library/parts/{id}/indexes/sd`.
    public func setPreviewIndex(_ bif: Data, partID: String) {
        lock.withLock { previews[partID] = bif }
    }

    func reply(to request: URLRequest) -> FakePlexReply {
        lock.withLock {
            _requests.append(request)
            let call = FakePlexCall(request)
            return request.url?.host == Self.plexTVHost ? plexTV(call) : server(call)
        }
    }

    private func tick() -> Int {
        now += 1
        return now
    }

    // MARK: plex.tv

    /// What plex.tv answers without a known account: sign-in PINs, and 401 for everything else.
    static func plexTVWithoutAccount(_ call: FakePlexCall) -> FakePlexReply {
        if call.match("POST", "api/v2/pins") != nil {
            return .data((try? PlexFixtureFiles.data("plextv/pin-created.json")) ?? Data(), status: 201)
        }
        if call.match("GET", "api/v2/pins/*") != nil {
            return .data((try? PlexFixtureFiles.data("plextv/pin-pending.json")) ?? Data())
        }
        return .data((try? PlexFixtureFiles.data("plextv/user-unauthorized.json")) ?? Data(), status: 401)
    }

    private func plexTV(_ call: FakePlexCall) -> FakePlexReply {
        if call.match("GET", "api/v2/user") != nil { return .data(user) }
        if call.match("GET", "api/v2/resources") != nil { return .data(resources) }
        if call.match("GET", "api/v2/home/users") != nil {
            return .json(["id": 1, "name": "Fake Home", "users": [owner()]])
        }
        if let captures = call.match("POST", "api/v2/home/users/*/switch") {
            guard captures[0] == ownerUUID else { return .status(404) }
            var switched = owner()
            switched["authToken"] = accountToken
            return .json(switched, status: 201)
        }
        return Self.plexTVWithoutAccount(call)
    }

    private func owner() -> [String: Any] {
        ["id": 1, "uuid": ownerUUID, "title": "Fake Owner", "username": "fake-owner", "admin": true, "guest": false,
         "restricted": false, "protected": false, "home": true]
    }

    // MARK: The media server

    private func server(_ call: FakePlexCall) -> FakePlexReply {
        if call.match("GET", "identity") != nil {
            return .json(["MediaContainer": ["size": 0, "claimed": true, "machineIdentifier": machineIdentifier,
                                             "version": "1.43.6.11212-fa660d0cd", "apiVersion": "1.2.5"]])
        }
        guard call.token == serverToken || call.token == accountToken else { return .status(401) }

        if call.match("GET", "library/sections") != nil {
            return .json(["MediaContainer": ["size": sections.count, "Directory": sections.map(\.json)]])
        }
        if let captures = call.match("GET", "library/sections/*/all") { return listing(section: captures[0], call) }
        if let captures = call.match("GET", "library/metadata/*") { return detail(captures[0]) }
        if let captures = call.match("GET", "library/metadata/*/children") { return children(captures[0], call) }
        if let captures = call.match("POST", "library/metadata/*/posters") { return setPoster(captures[0]) }
        if let captures = call.match("GET", "library/parts/*/indexes/sd") {
            guard let bif = previews[captures[0]] else { return .status(404) }
            return .data(bif, contentType: "application/octet-stream")
        }
        if call.method == "GET", call.path.starts(with: ["library", "parts"]) { return file(call) }
        if call.match("GET", "photo/:/transcode") != nil { return .data(Self.jpeg, contentType: "image/jpeg") }
        if call.match("GET", ":/timeline") != nil { return timeline(call) }
        if call.match("GET", ":/scrobble") != nil { return setWatched(call.query["key"], true) }
        if call.match("GET", ":/unscrobble") != nil { return setWatched(call.query["key"], false) }
        if call.path.first == "playlists" { return playlist(call) }
        return .status(404)
    }

    /// One page of `all`, as Plex pages: `X-Plex-Container-Start`/`Size`, and `totalSize` only when
    /// a start was given (Plex may leave it out otherwise).
    private func page(_ all: [[String: Any]], _ call: FakePlexCall, container: [String: Any] = [:]) -> FakePlexReply {
        let start = call.query["X-Plex-Container-Start"].flatMap { Int($0) }
        let size = call.query["X-Plex-Container-Size"].flatMap { Int($0) } ?? all.count
        let slice = Array(all.dropFirst(max(0, start ?? 0)).prefix(max(0, size)))
        var body = container
        body["size"] = slice.count
        body["offset"] = start ?? 0
        if start != nil { body["totalSize"] = all.count }
        if !slice.isEmpty { body["Metadata"] = slice }
        return .json(["MediaContainer": body])
    }

    private static let typeNames = [1: "movie", 2: "show", 3: "season", 4: "episode", 8: "artist", 9: "album", 10: "track"]

    /// Unknown filters are ignored, as Plex ignores them.
    private func listing(section: String, _ call: FakePlexCall) -> FakePlexReply {
        guard let library = sections.first(where: { $0.key == section }) else { return .status(404) }
        let type = call.query["type"].flatMap { Int($0) }.flatMap { Self.typeNames[$0] } ?? library.type
        var matches = order.compactMap { items[$0] }.filter { $0.section == section && $0.type == type }
        // `updatedAt>=N` arrives as the name `updatedAt>` and the value N, and is inclusive.
        for field in ["updatedAt", "lastViewedAt"] {
            guard let since = call.query[field + ">"].flatMap({ Int($0) }) else { continue }
            matches = matches.filter { ($0.listing[field] as? Int).map { $0 >= since } ?? false }
        }
        for filter in ["dovi", "hdr10plus", "hdr"] where call.query[filter] == "1" {
            matches = matches.filter { $0.dynamicRangeFilters.contains(filter) }
        }
        if let artist = call.query["artist.id"] { matches = matches.filter { $0.parent == artist } }
        let includeGuids = call.query["includeGuids"] == "1"
        return page(matches.map { $0.listed(includeGuids: includeGuids) }, call,
                    container: ["librarySectionID": Int(section) ?? 0, "viewGroup": type])
    }

    private func detail(_ key: String) -> FakePlexReply {
        guard let item = items[key] else { return .status(404) }
        return .json(["MediaContainer": ["size": 1, "librarySectionID": Int(item.section) ?? 0, "Metadata": [item.detailed()]]])
    }

    private func childItems(of key: String) -> [FakePlexLibrary.Item] {
        order.compactMap { items[$0] }.filter { $0.parent == key }.sorted { $0.index < $1.index }
    }

    private func children(_ key: String, _ call: FakePlexCall) -> FakePlexReply {
        guard let parent = items[key] else { return .status(404) }
        var container: [String: Any] = ["key": key, "librarySectionID": Int(parent.section) ?? 0]
        // Plex's own children of an artist leave albums out, all of them for some artists
        // (verified); the fake leaves out all, so the album-listing fallback is what runs.
        if parent.type == "artist" {
            container["viewGroup"] = "album"
            return page([], call, container: container)
        }
        let children = childItems(of: key)
        container["viewGroup"] = children.first?.type ?? ""
        let includeGuids = call.query["includeGuids"] == "1"
        return page(children.map { $0.listed(includeGuids: includeGuids) }, call, container: container)
    }

    /// The first `n` bytes of a part, or a byte range; zeros, as the content doesn't matter here.
    private func file(_ call: FakePlexCall) -> FakePlexReply {
        let key = "/" + call.path.joined(separator: "/")
        guard items.values.contains(where: { $0.partKeys.contains(key) }) else { return .status(404) }
        let size = 1_000_000
        guard let range = call.range else { return .data(Data(count: 4_096), contentType: "application/octet-stream") }
        let end = min(range.upperBound, size - 1)
        guard range.lowerBound <= end else { return .status(416) }
        return FakePlexReply(status: 206, body: Data(count: end - range.lowerBound + 1),
                             headers: ["Content-Type": "application/octet-stream", "Content-Range": "bytes \(range.lowerBound)-\(end)/\(size)"])
    }

    /// A tiny JPEG: start and end markers are all an image check looks at.
    static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0xFF, 0xD9])

    // MARK: Watch state

    /// Progress sets the resume point; at 90% (Plex's default "played" threshold) it counts as watched.
    private func timeline(_ call: FakePlexCall) -> FakePlexReply {
        guard let key = call.query["ratingKey"], items[key] != nil else { return .status(404) }
        let time = call.query["time"].flatMap { Int($0) } ?? 0
        let duration = call.query["duration"].flatMap { Int($0) } ?? 0
        if duration > 0, time * 10 >= duration * 9 { return setWatched(key, true) }
        if time > 0 {
            items[key]?.set("viewOffset", time)
            items[key]?.set("lastViewedAt", tick())
        }
        return .json(["MediaContainer": ["size": 0]])
    }

    /// Watching changes `lastViewedAt` and never `updatedAt` (verified).
    private func setWatched(_ key: String?, _ watched: Bool) -> FakePlexReply {
        guard let key, let item = items[key] else { return .status(404) }
        if watched {
            items[key]?.set("viewCount", (item.listing["viewCount"] as? Int ?? 0) + 1)
            items[key]?.set("lastViewedAt", tick())
        } else {
            items[key]?.set("viewCount", nil)
        }
        items[key]?.set("viewOffset", nil)
        return .status(200)
    }

    private func setPoster(_ key: String) -> FakePlexReply {
        let stamp = tick()
        if var playlist = playlists[key] {
            playlist.thumb = "/library/metadata/\(key)/thumb/\(stamp)"
            playlist.updatedAt = stamp
            playlists[key] = playlist
            return .status(200)
        }
        guard items[key] != nil else { return .status(404) }
        items[key]?.set("thumb", "/library/metadata/\(key)/thumb/\(stamp)")
        return .status(200)
    }

    // MARK: Playlists (docs/plex-api-notes.md, "Playlists")

    private func playlistJSON(_ playlist: Playlist) -> [String: Any] {
        let duration = playlist.entries.reduce(0) { $0 + (items[$1.item]?.listing["duration"] as? Int ?? 0) }
        var json: [String: Any] = [
            "ratingKey": playlist.key, "key": "/playlists/\(playlist.key)/items", "type": "playlist", "title": playlist.title,
            "summary": playlist.summary, "smart": false, "playlistType": playlist.type,
            "composite": "/playlists/\(playlist.key)/composite/\(playlist.updatedAt)", "leafCount": playlist.entries.count,
            "duration": duration, "addedAt": playlist.addedAt, "updatedAt": playlist.updatedAt,
        ]
        if let thumb = playlist.thumb { json["thumb"] = thumb }
        return json
    }

    /// The items a playlist `uri` names, containers expanded to what they hold; the library root
    /// names none. Nil when one is of the wrong kind for the playlist (Plex answers 400).
    private func leaves(uri: String, kind: String) -> [String]? {
        guard let range = uri.range(of: "/library/metadata/") else { return [] }
        let found = uri[range.upperBound...].split(separator: ",").map(String.init).flatMap(leaves(of:))
        let accepted: Set<String> = kind == "audio" ? ["track"] : kind == "video" ? ["movie", "episode"] : []
        guard found.allSatisfy({ accepted.contains(items[$0]?.type ?? "") }) else { return nil }
        return found
    }

    /// An unknown key holds nothing (Plex counts it as neither requested nor added).
    private func leaves(of key: String) -> [String] {
        guard let item = items[key] else { return [] }
        if ["track", "movie", "episode"].contains(item.type) { return [key] }
        return childItems(of: key).flatMap { leaves(of: $0.key) }
    }

    /// Appends what isn't there yet (an item is in a playlist at most once); returns how many.
    private func append(_ leaves: [String], to playlist: inout Playlist) -> Int {
        var added = 0
        for key in leaves where !playlist.entries.contains(where: { $0.item == key }) {
            nextEntryID += 1
            playlist.entries.append((nextEntryID, key))
            added += 1
        }
        return added
    }

    private func playlist(_ call: FakePlexCall) -> FakePlexReply {
        if call.match("GET", "playlists") != nil {
            let list = playlistOrder.compactMap { playlists[$0] }.map(playlistJSON)
            var container: [String: Any] = ["size": list.count]
            if !list.isEmpty { container["Metadata"] = list }
            return .json(["MediaContainer": container])
        }
        if call.match("POST", "playlists") != nil {
            guard let type = call.query["type"], let title = call.query["title"], let uri = call.query["uri"],
                  let requested = leaves(uri: uri, kind: type) else { return .status(400) }
            nextPlaylistKey += 1
            let stamp = tick()
            var playlist = Playlist(key: String(nextPlaylistKey), title: title, type: type, addedAt: stamp, updatedAt: stamp)
            let added = append(requested, to: &playlist)
            playlists[playlist.key] = playlist
            playlistOrder.append(playlist.key)
            return .json(["MediaContainer": ["size": 1, "leafCountAdded": added, "leafCountRequested": requested.count,
                                             "Metadata": [playlistJSON(playlist)]]])
        }
        guard call.path.count >= 2, var playlist = playlists[call.path[1]] else { return .status(404) }
        let key = playlist.key

        if call.match("GET", "playlists/*") != nil {
            // Reading one playlist marks it changed (verified), which is why PlexKit never does.
            playlist.updatedAt = tick()
            playlists[key] = playlist
            return .json(["MediaContainer": ["size": 1, "Metadata": [playlistJSON(playlist)]]])
        }
        if call.match("PUT", "playlists/*") != nil {
            if let title = call.query["title"] { playlist.title = title }
            if let summary = call.query["summary"] { playlist.summary = summary }
            playlist.updatedAt = tick()
            playlists[key] = playlist
            return .status(200)
        }
        if call.match("DELETE", "playlists/*") != nil {
            playlists[key] = nil
            playlistOrder.removeAll { $0 == key }
            return .status(200)
        }
        if call.match("GET", "playlists/*/composite/*") != nil { return .data(Self.jpeg, contentType: "image/jpeg") }
        if call.match("GET", "playlists/*/items") != nil {
            let entries = playlist.entries.map { entry -> [String: Any] in
                var json = items[entry.item]?.listed(includeGuids: false) ?? [:]
                json["playlistItemID"] = entry.id
                return json
            }
            return page(entries, call, container: ["ratingKey": key, "playlistType": playlist.type])
        }
        if call.match("PUT", "playlists/*/items") != nil {
            guard let uri = call.query["uri"], let requested = leaves(uri: uri, kind: playlist.type) else { return .status(400) }
            let added = append(requested, to: &playlist)
            playlist.updatedAt = tick()
            playlists[key] = playlist
            return .json(["MediaContainer": ["size": 1, "leafCountAdded": added, "leafCountRequested": requested.count,
                                             "Metadata": [playlistJSON(playlist)]]])
        }
        if call.match("DELETE", "playlists/*/items") != nil {
            playlist.entries = []
            playlist.updatedAt = tick()
            playlists[key] = playlist
            return .status(200)
        }
        if let captures = call.match("DELETE", "playlists/*/items/*") {
            guard let index = playlist.entries.firstIndex(where: { String($0.id) == captures[1] }) else { return .status(404) }
            playlist.entries.remove(at: index)
            playlist.updatedAt = tick()
            playlists[key] = playlist
            return .status(200)
        }
        if let captures = call.match("PUT", "playlists/*/items/*/move") {
            guard let from = playlist.entries.firstIndex(where: { String($0.id) == captures[1] }) else { return .status(404) }
            // Without `after` the entry goes first; `after=0` is ignored (both verified).
            let after = call.query["after"]
            if after == "0" { return .status(200) }
            let entry = playlist.entries.remove(at: from)
            if let after {
                guard let index = playlist.entries.firstIndex(where: { String($0.id) == after }) else { return .status(404) }
                playlist.entries.insert(entry, at: index + 1)
            } else {
                playlist.entries.insert(entry, at: 0)
            }
            playlist.updatedAt = tick()
            playlists[key] = playlist
            return .status(200)
        }
        return .status(404)
    }
}
