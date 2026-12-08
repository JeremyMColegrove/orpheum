import Foundation
import GRDB
import MediaCore

/// Writes items and everything hanging off them within one transaction. Lookup tables (genres,
/// people, collections) are cached for the transaction, since a page of items shares most of them.
struct ItemWriter {
    let db: Database
    /// Sorted keys: the same item always encodes to the same bytes, so an unchanged one is seen.
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()
    private var genreIDs: [String: Int64] = [:]
    private var personIDs: [String: Int64] = [:]
    private var collectionIDs: [String: Int64] = [:]

    init(_ db: Database) {
        self.db = db
    }

    /// Inserts or updates `item` (matched on server and key), unless the cache already holds it as
    /// it is. Returns whether it wrote: an incremental listing repeats the items at its inclusive
    /// boundary, and counting those as changes would refresh every screen after every sync.
    @discardableResult
    mutating func upsert(_ item: MediaItem, libraryID: Int64) throws -> Bool {
        let payload = try encoder.encode(item)
        // The watch columns too: `updateWatchState` changes them without the payload.
        let unchanged = try Bool.fetchOne(db.cachedStatement(sql: """
            SELECT 1 FROM item WHERE serverID = ? AND key = ? AND libraryID = ? AND payload = ?
                AND playCount IS ? AND resumePosition IS ? AND lastPlayedAt IS ?
            """), arguments: [item.id.serverID, item.id.key, libraryID, payload,
                               item.playCount, item.resumePosition, item.lastPlayedAt]) ?? false
        if unchanged { return false }
        try write(item, libraryID: libraryID, payload: payload)
        return true
    }

    private mutating func write(_ item: MediaItem, libraryID: Int64, payload: Data) throws {
        let id = try Int64.fetchOne(db.cachedStatement(sql: """
            INSERT INTO item (serverID, key, libraryID, type, title, sortKey, year, releaseDate, duration, addedAt,
                              updatedAt, criticRating, audienceRating, contentRating, playCount, resumePosition,
                              lastPlayedAt, leafCount, viewedLeafCount, itemIndex, parentIndex, parentKey,
                              grandparentKey, payload)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (serverID, key) DO UPDATE SET
                libraryID = excluded.libraryID, type = excluded.type, title = excluded.title,
                sortKey = excluded.sortKey, year = excluded.year, releaseDate = excluded.releaseDate,
                duration = excluded.duration, addedAt = excluded.addedAt, updatedAt = excluded.updatedAt,
                criticRating = excluded.criticRating, audienceRating = excluded.audienceRating,
                contentRating = excluded.contentRating, playCount = excluded.playCount,
                resumePosition = excluded.resumePosition, lastPlayedAt = excluded.lastPlayedAt,
                leafCount = excluded.leafCount, viewedLeafCount = excluded.viewedLeafCount,
                itemIndex = excluded.itemIndex, parentIndex = excluded.parentIndex,
                parentKey = excluded.parentKey, grandparentKey = excluded.grandparentKey,
                payload = excluded.payload
            RETURNING id
            """), arguments: [
                item.id.serverID, item.id.key, libraryID, item.type.rawValue, item.title,
                SearchText.fold(item.sortTitle ?? item.title), item.year, item.releaseDate?.description,
                item.duration, item.addedAt, item.updatedAt, item.criticRating, item.audienceRating,
                item.contentRating, item.playCount, item.resumePosition, item.lastPlayedAt, item.leafCount,
                item.viewedLeafCount, item.index, item.parentIndex, item.parentID?.key, item.grandparentID?.key,
                payload,
            ])
        guard let id else { throw DatabaseError(message: "upsert returned no row") }

        for table in ["itemGenre", "credit", "itemCollection", "mediaVersion", "externalID"] {
            try db.cachedStatement(sql: "DELETE FROM \(table) WHERE itemID = ?").execute(arguments: [id])
        }
        try db.cachedStatement(sql: "DELETE FROM itemSearch WHERE rowid = ?").execute(arguments: [id])

        for genre in Set(item.genres) {
            try db.cachedStatement(sql: "INSERT OR IGNORE INTO itemGenre (itemID, genreID) VALUES (?, ?)")
                .execute(arguments: [id, try genreID(genre)])
        }
        let credits = item.cast.map { ("actor", $0.name, $0.role) }
            + item.directors.map { ("director", $0, nil) }
            + item.writers.map { ("writer", $0, nil) }
        var positions: [String: Int] = [:]
        for (kind, name, character) in credits {
            let position = positions[kind, default: 0]
            positions[kind] = position + 1
            try db.cachedStatement(sql: "INSERT INTO credit (itemID, personID, kind, position, character) VALUES (?, ?, ?, ?, ?)")
                .execute(arguments: [id, try personID(name), kind, position, character])
        }
        for collection in Set(item.collections) {
            try db.cachedStatement(sql: "INSERT OR IGNORE INTO itemCollection (itemID, collectionID) VALUES (?, ?)")
                .execute(arguments: [id, try collectionID(collection, serverID: item.id.serverID)])
        }
        for version in item.media {
            let dolbyVisionProfile: Int? = if case let .dolbyVision(profile) = version.dynamicRange { profile } else { nil }
            try db.cachedStatement(sql: """
                INSERT OR REPLACE INTO mediaVersion (itemID, versionKey, width, height, resolution, container, videoCodec,
                    audioCodec, audioChannels, bitrate, dynamicRange, dolbyVisionProfile, isAtmos)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """).execute(arguments: [
                    id, version.id, version.width, version.height,
                    VideoResolution(width: version.width, height: version.height)?.rawValue,
                    version.container?.lowercased(), version.videoCodec?.lowercased(), version.audioCodec?.lowercased(),
                    version.audioChannels, version.bitrate, version.dynamicRange.map { DynamicRangeKind($0).rawValue },
                    dolbyVisionProfile, version.isAtmos,
                ])
        }
        for externalID in Set(item.externalIDs) {
            try db.cachedStatement(sql: "INSERT OR IGNORE INTO externalID (itemID, provider, value) VALUES (?, ?, ?)")
                .execute(arguments: [id, externalID.provider.rawValue, externalID.value])
        }

        guard SearchText.indexedTypes.contains(item.type) else { return }
        let people = (item.cast.flatMap { [$0.name, $0.role].compactMap(\.self) } + item.directors + item.writers)
            .joined(separator: "\n")
        try db.cachedStatement(sql: "INSERT INTO itemSearch (rowid, title, originalTitle, people, summary) VALUES (?, ?, ?, ?, ?)")
            .execute(arguments: [id, SearchText.fold(item.title), SearchText.fold(item.originalTitle ?? ""),
                                 SearchText.fold(people), SearchText.fold(item.summary ?? "")])
    }

    private mutating func genreID(_ name: String) throws -> Int64 {
        if let id = genreIDs[name] { return id }
        let id = try lookup("INSERT INTO genre (name) VALUES (?) ON CONFLICT (name) DO UPDATE SET name = genre.name RETURNING id", [name])
        genreIDs[name] = id
        return id
    }

    private mutating func personID(_ name: String) throws -> Int64 {
        if let id = personIDs[name] { return id }
        let id = try lookup("INSERT INTO person (name) VALUES (?) ON CONFLICT (name) DO UPDATE SET name = person.name RETURNING id", [name])
        personIDs[name] = id
        return id
    }

    private mutating func collectionID(_ title: String, serverID: String) throws -> Int64 {
        let cacheKey = serverID + "\n" + title
        if let id = collectionIDs[cacheKey] { return id }
        let id = try lookup("""
            INSERT INTO collection (serverID, title) VALUES (?, ?)
            ON CONFLICT (serverID, title) DO UPDATE SET title = collection.title RETURNING id
            """, [serverID, title])
        collectionIDs[cacheKey] = id
        return id
    }

    private func lookup(_ sql: String, _ arguments: StatementArguments) throws -> Int64 {
        guard let id = try Int64.fetchOne(db.cachedStatement(sql: sql), arguments: arguments) else {
            throw DatabaseError(message: "lookup returned no row")
        }
        return id
    }
}
