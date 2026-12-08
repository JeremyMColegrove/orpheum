import Foundation

/// The recorded, scrubbed Plex responses in /Fixtures/plex.
public enum PlexFixtureFiles {
    public static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // PlexKitTestSupport
        .deletingLastPathComponent()  // Sources
        .deletingLastPathComponent()  // PlexKit
        .deletingLastPathComponent()  // Packages
        .deletingLastPathComponent()  // repo root
        .appendingPathComponent("Fixtures/plex")

    public static func data(_ path: String) throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(path))
    }

    static func json(_ path: String) throws -> Any {
        try JSONSerialization.jsonObject(with: data(path))
    }

    /// `MediaContainer` of a recorded server response.
    static func container(_ path: String) throws -> [String: Any] {
        guard let root = try json(path) as? [String: Any], let container = root["MediaContainer"] as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return container
    }
}

/// What a `FakePlexServer` holds: libraries, their items and playlists, as Plex's own JSON.
///
/// `recorded()` is the scrubbed responses in Fixtures/plex: two movie libraries (SDR, HDR10,
/// Dolby Vision 5/7/8), two shows with their seasons and episodes, and a generated music
/// library (nothing is recorded for music), with an audio and a video playlist.
public struct FakePlexLibrary {
    /// One library item: how it is listed, and its detail (the listing plus streams, markers, …).
    struct Item {
        /// Neither carries `Guid`: listings get it only when asked for (`includeGuids=1`).
        var listing: [String: Any]
        var detail: [String: Any]
        var guids: Any?
        let section: String

        var key: String { listing["ratingKey"] as? String ?? "" }
        var type: String { listing["type"] as? String ?? "" }
        var parent: String? { listing["parentRatingKey"] as? String }
        var index: Int { listing["index"] as? Int ?? 0 }

        func listed(includeGuids: Bool) -> [String: Any] {
            var listing = listing
            if includeGuids, let guids { listing["Guid"] = guids }
            return listing
        }

        func detailed() -> [String: Any] {
            var detail = detail
            if let guids { detail["Guid"] = guids }
            return detail
        }

        /// Watch state and pictures change both.
        mutating func set(_ field: String, _ value: Any?) {
            listing[field] = value
            detail[field] = value
        }

        /// Which of Plex's listing filters match, from the video streams in the detail, as Plex
        /// answers them (docs/plex-api-notes.md): `dovi=1` any Dolby Vision, `hdr10plus=1`, and
        /// `hdr=1` HDR10-compatible, so DV profile 8 but not profile 5 (no HDR10 base layer).
        var dynamicRangeFilters: Set<String> {
            let media = detail["Media"] as? [[String: Any]] ?? []
            let parts = media.flatMap { $0["Part"] as? [[String: Any]] ?? [] }
            let streams = parts.flatMap { $0["Stream"] as? [[String: Any]] ?? [] }
            var filters = Set<String>()
            for stream in streams where stream["streamType"] as? Int == 1 {
                let dolbyVision = stream["DOVIPresent"] as? Bool == true
                if dolbyVision { filters.insert("dovi") }
                if stream["HDR10PlusPresent"] as? Bool == true { filters.insert("hdr10plus") }
                let profile5 = dolbyVision && stream["DOVIProfile"] as? Int == 5
                if stream["colorTrc"] as? String == "smpte2084", !profile5 { filters.insert("hdr") }
            }
            return filters
        }

        /// The part keys its files are served at.
        var partKeys: [String] {
            let media = detail["Media"] as? [[String: Any]] ?? []
            return media.flatMap { $0["Part"] as? [[String: Any]] ?? [] }.compactMap { $0["key"] as? String }
        }
    }

    struct PlaylistSeed {
        let title: String
        let type: String
        let keys: [String]
    }

    /// `/library/sections` entries, in the server's order.
    var sections: [[String: Any]]
    var items: [Item] = []
    var playlists: [PlaylistSeed] = []

    /// - Parameter sections: `Directory` entries of `/library/sections` (`key`, `type`, `title`, …).
    public init(sections: [[String: Any]]) {
        self.sections = sections
    }

    /// Adds an item to library `section` (a section `key`). `listing` is the item as a library
    /// listing has it; `detail`, as `/library/metadata/{key}` has it, defaults to the listing.
    public mutating func add(_ listing: [String: Any], detail: [String: Any]? = nil, section: String) {
        var listing = listing
        var detail = detail ?? listing
        let guids = detail.removeValue(forKey: "Guid") ?? listing["Guid"]
        listing["Guid"] = nil
        items.append(Item(listing: listing, detail: detail, guids: guids, section: section))
    }

    /// A playlist of `type` (`audio` or `video`) holding these item keys, in order.
    public mutating func addPlaylist(title: String, type: String, keys: [String]) {
        playlists.append(PlaylistSeed(title: title, type: type, keys: keys))
    }

    /// A listing as Plex gives it for an item recorded only in detail: no streams, chapters or markers.
    static func listing(fromDetail detail: [String: Any]) -> [String: Any] {
        var listing = detail
        for field in ["Chapter", "Marker", "Extras", "Related", "Review", "Guid"] { listing[field] = nil }
        if let media = detail["Media"] as? [[String: Any]] {
            listing["Media"] = media.map { version in
                var version = version
                if let parts = version["Part"] as? [[String: Any]] {
                    version["Part"] = parts.map { part in
                        var part = part
                        part["Stream"] = nil
                        return part
                    }
                }
                return version
            }
        }
        return listing
    }

    public static func recorded() throws -> FakePlexLibrary {
        let sections = try PlexFixtureFiles.container("server/sections.json")["Directory"] as? [[String: Any]] ?? []
        var library = FakePlexLibrary(sections: sections)

        func metadata(_ file: String) throws -> [[String: Any]] {
            try PlexFixtureFiles.container("server/\(file).json")["Metadata"] as? [[String: Any]] ?? []
        }
        let detailFiles = ["movie-detail", "detail-hdr10", "detail-dv-p8-hdr10plus-mp4", "detail-dv-p5-mkv",
                           "detail-dv-p7-truehd-atmos", "episode-detail", "detail-episode-intro"]
        var details: [(key: String, json: [String: Any])] = []
        for file in detailFiles {
            for detail in try metadata(file) { details.append((detail["ratingKey"] as? String ?? "", detail)) }
        }
        func takeDetail(_ key: String) -> [String: Any]? {
            guard let index = details.firstIndex(where: { $0.key == key }) else { return nil }
            return details.remove(at: index).json
        }

        // Listings as recorded, each with its recorded detail where there is one.
        for (file, section) in [("movies-page", "2"), ("shows-page", "3"), ("show-children", "3"), ("season-children", "3")] {
            for listing in try metadata(file) {
                library.add(listing, detail: takeDetail(listing["ratingKey"] as? String ?? ""), section: section)
            }
        }
        // Items recorded only in detail; an episode's season that wasn't recorded is made up.
        for (_, detail) in details {
            let section = (detail["librarySectionID"] as? Int).map(String.init) ?? "2"
            if detail["type"] as? String == "episode", let seasonKey = detail["parentRatingKey"] as? String,
               !library.items.contains(where: { $0.key == seasonKey }) {
                library.add(season(seasonKey, of: detail), section: section)
            }
            library.add(listing(fromDetail: detail), detail: detail, section: section)
        }

        library.addMusic(section: "1")
        library.addPlaylist(title: "Fake Mix", type: "audio", keys: ["9201", "9204", "9207"])
        library.addPlaylist(title: "Fake Watchlist", type: "video", keys: ["3688", "3850", "3849"])
        return library
    }

    private static func season(_ key: String, of episode: [String: Any]) -> [String: Any] {
        [
            "ratingKey": key, "key": "/library/metadata/\(key)/children", "guid": "plex://season/fake-\(key)",
            "type": "season", "title": "Season \(episode["parentIndex"] as? Int ?? 1)", "index": episode["parentIndex"] as? Int ?? 1,
            "parentRatingKey": episode["grandparentRatingKey"] as? String ?? "", "parentTitle": episode["grandparentTitle"] as? String ?? "",
            "leafCount": 1, "addedAt": episode["addedAt"] as? Int ?? 0, "updatedAt": episode["updatedAt"] as? Int ?? 0,
        ]
    }

    /// Two artists, three albums, nine lossless songs: keys 9001–9002, 9101–9103, 9201–9209.
    mutating func addMusic(section: String) {
        let stamp = 1_790_000_000
        let artists = [("9001", "Fake Artist A"), ("9002", "Fake Artist B")]
        let albums = [("9101", "First Album", "9001"), ("9102", "Second Album", "9001"), ("9103", "Only Album", "9002")]
        for (key, title) in artists {
            add(["ratingKey": key, "key": "/library/metadata/\(key)/children", "guid": "plex://artist/fake-\(key)", "type": "artist",
                 "title": title, "index": 1, "addedAt": stamp, "updatedAt": stamp], section: section)
        }
        var trackKey = 9201
        for (albumIndex, (key, title, artist)) in albums.enumerated() {
            let artistTitle = artists.first { $0.0 == artist }?.1 ?? ""
            add(["ratingKey": key, "key": "/library/metadata/\(key)/children", "guid": "plex://album/fake-\(key)", "type": "album",
                 "title": title, "index": albumIndex + 1, "parentRatingKey": artist, "parentTitle": artistTitle, "year": 2020 + albumIndex,
                 "leafCount": 3, "addedAt": stamp, "updatedAt": stamp], section: section)
            for index in 1...3 {
                let duration = 180_000 + index * 1_000
                let part: [String: Any] = ["id": trackKey, "key": "/library/parts/\(trackKey)/\(stamp)/file.flac",
                                           "duration": duration, "size": 20_000_000, "container": "flac"]
                let listing: [String: Any] = [
                    "ratingKey": String(trackKey), "key": "/library/metadata/\(trackKey)", "guid": "plex://track/fake-\(trackKey)",
                    "type": "track", "title": "Song \(albumIndex + 1).\(index)", "index": index, "parentIndex": 1,
                    "parentRatingKey": key, "parentTitle": title, "grandparentRatingKey": artist, "grandparentTitle": artistTitle,
                    "duration": duration, "addedAt": stamp, "updatedAt": stamp,
                    "Media": [["id": trackKey, "duration": duration, "bitrate": 900, "audioChannels": 2, "audioCodec": "flac",
                               "container": "flac", "Part": [part]]],
                ]
                var detail = listing
                var detailPart = part
                detailPart["Stream"] = [["id": trackKey * 10, "streamType": 2, "codec": "flac", "channels": 2, "selected": true,
                                         "index": 0, "displayTitle": "FLAC (Stereo)"]]
                detail["Media"] = [["id": trackKey, "duration": duration, "bitrate": 900, "audioChannels": 2, "audioCodec": "flac",
                                    "container": "flac", "Part": [detailPart]]]
                add(listing, detail: detail, section: section)
                trackKey += 1
            }
        }
    }
}
