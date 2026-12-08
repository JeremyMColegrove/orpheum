import Foundation
import GRDB
import MediaCore
import os

/// Local cache of every server's libraries: a GRDB (SQLite) database with full-text search.
/// Everything in it can be rebuilt from the servers, so the file can live in Caches (tvOS may purge
/// it) and is recreated whenever it is missing, damaged or from a newer app version.
///
/// `LibrarySync` fills it; the UI reads it with `items(matching:)`.
public final class LibraryStore: Sendable {
    static let logger = Logger(subsystem: AppLog.subsystem, category: "LibraryStore")

    let writer: any DatabaseWriter

    init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try writer.write { db in
            // A database from a newer version has migrations we don't know: start again.
            if try Schema.migrator.hasBeenSuperseded(db) { throw SchemaSuperseded() }
        }
        try Schema.migrator.migrate(writer)
    }

    private struct SchemaSuperseded: Error {}

    /// Opens (or creates) the cache at `url`. If the file can't be used, it is deleted and recreated empty.
    public static func open(at url: URL) throws -> LibraryStore {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            return try LibraryStore(writer: DatabasePool(path: url.path, configuration: configuration))
        } catch {
            logger.error("Rebuilding the library cache: \(String(describing: error), privacy: .public)")
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: url.path + suffix)
            }
            return try LibraryStore(writer: DatabasePool(path: url.path, configuration: configuration))
        }
    }

    /// A cache that lives only in memory (tests, previews).
    public static func inMemory() throws -> LibraryStore {
        try LibraryStore(writer: DatabaseQueue(configuration: configuration))
    }

    static var configuration: Configuration {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        configuration.label = "LibraryStore"
        return configuration
    }

    /// Deletes everything. The next sync of each server is a full one.
    public func erase() async throws {
        try await writer.erase()
        try Schema.migrator.migrate(writer)
    }

    /// Forgets a server (for example, one no longer shared with the account).
    public func removeServer(_ serverID: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM server WHERE id = ?", arguments: [serverID])
            try Self.pruneLookups(db)
        }
    }

    // MARK: Reading

    /// Libraries in server order, optionally only one server's.
    public func libraries(serverID: String? = nil) async throws -> [Library] {
        try await writer.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT serverID, key, title, type, updatedAt FROM library
                WHERE ?1 IS NULL OR serverID = ?1 ORDER BY serverID, position
                """, arguments: [serverID])
            return rows.map { row in
                Library(id: row["key"], serverID: row["serverID"], title: row["title"],
                        type: ItemType(rawValue: row["type"]), updatedAt: row["updatedAt"])
            }
        }
    }

    /// Items matching `filter`, in its sort order. With search text and `.relevance`, best match first.
    public func items(matching filter: LibraryFilter, limit: Int = 100, offset: Int = 0) async throws -> [MediaItem] {
        let query = QueryBuilder(filter).select(limit: limit, offset: offset)
        return try await fetchItems(query.sql, query.arguments)
    }

    /// A page of `items(matching:)` with the number of matches, read in one pass.
    public func page(matching filter: LibraryFilter, limit: Int = 100, offset: Int = 0) async throws -> ItemPage {
        let query = QueryBuilder(filter).selectWithTotal(limit: limit, offset: offset)
        let page = try await writer.read { db in
            try Self.decodePage(Row.fetchCursor(db, sql: query.sql, arguments: query.arguments))
        }
        // Past the last match there are no rows to carry the total.
        if page.items.isEmpty, offset > 0 { return ItemPage(items: [], total: try await count(matching: filter)) }
        return page
    }

    /// The best `limit` matches of each item type (in the filter's order within a type), grouped
    /// by type, with the number of matches of every type. For search results shown a shelf per kind.
    public func pagePerType(matching filter: LibraryFilter, limit: Int) async throws -> ItemPage {
        let query = QueryBuilder(filter).selectPerType(limit: limit)
        return try await writer.read { db in
            try Self.decodePage(Row.fetchCursor(db, sql: query.sql, arguments: query.arguments))
        }
    }

    public func count(matching filter: LibraryFilter) async throws -> Int {
        let query = QueryBuilder(filter).count()
        return try await writer.read { db in try Int.fetchOne(db, sql: query.sql, arguments: query.arguments) ?? 0 }
    }

    /// Ranked search across every server: title matches first, then original titles, people, summaries.
    public func search(_ text: String, limit: Int = 50) async throws -> [MediaItem] {
        try await items(matching: LibraryFilter(text: text), limit: limit)
    }

    public func item(_ id: ItemID) async throws -> MediaItem? {
        try await fetchItems("SELECT \(QueryBuilder.itemColumns) FROM item WHERE serverID = ? AND key = ?", [id.serverID, id.key]).first
    }

    /// Cached children: seasons of a show, episodes of a season, albums of an artist, tracks of an album.
    public func children(of id: ItemID) async throws -> [MediaItem] {
        try await fetchItems("""
            SELECT \(QueryBuilder.itemColumns) FROM item WHERE serverID = ? AND parentKey = ?
            ORDER BY itemIndex IS NULL, itemIndex, sortKey, id
            """, [id.serverID, id.key])
    }

    /// The songs of these albums, album by album in the order given, each disc by disc. Albums
    /// not in the cache (or without cached songs) add nothing. For mixes built from album rows.
    public func tracks(inAlbums albums: [ItemID]) async throws -> [MediaItem] {
        guard !albums.isEmpty else { return [] }
        let pairs = albums.map { _ in "(item.serverID = ? AND item.parentKey = ?)" }.joined(separator: " OR ")
        let order = albums.enumerated().map { _ in "WHEN item.serverID = ? AND item.parentKey = ? THEN ?" }.joined(separator: " ")
        var values: [(any DatabaseValueConvertible)?] = albums.flatMap { [$0.serverID, $0.key] as [(any DatabaseValueConvertible)?] }
        for (index, album) in albums.enumerated() { values += [album.serverID, album.key, index] }
        let arguments = StatementArguments(values)
        let sql = """
            SELECT \(QueryBuilder.itemColumns) FROM item
            WHERE item.type = 'track' AND (\(pairs))
            ORDER BY CASE \(order) END, item.parentIndex IS NULL, item.parentIndex, item.itemIndex IS NULL, item.itemIndex, item.sortKey, item.id
            """
        return try await fetchItems(sql, arguments)
    }

    /// "Up next": for each show with an episode played since `since`, the first unwatched, unstarted
    /// episode after the most recently played one (specials, season 0, skipped). Shows with an
    /// episode in progress are left out: that episode is in Continue Watching. Most recently
    /// played show first.
    public func upNext(since: Date, limit: Int = 20) async throws -> [MediaItem] {
        try await upNextEntries(since: since, limit: limit).map(\.item)
    }

    /// `upNext`, each episode with when its show was last played (for ordering it among titles in progress).
    public func upNextEntries(since: Date, limit: Int = 20) async throws -> [(item: MediaItem, playedAt: Date)] {
        try await writer.read { db in
            let decoder = JSONDecoder()
            return try Row.fetchAll(db, sql: """
                WITH latest AS (
                    SELECT serverID, grandparentKey, MAX(lastPlayedAt) AS played FROM item
                    WHERE type = 'episode' AND grandparentKey IS NOT NULL AND lastPlayedAt >= ?
                    GROUP BY serverID, grandparentKey
                ), anchor AS (
                    SELECT e.serverID, e.grandparentKey, MAX(e.parentIndex * 100000 + e.itemIndex) AS position, latest.played
                    FROM item e JOIN latest ON e.serverID = latest.serverID AND e.grandparentKey = latest.grandparentKey
                        AND e.lastPlayedAt = latest.played
                    WHERE e.type = 'episode'
                    GROUP BY e.serverID, e.grandparentKey
                ), candidates AS (
                    SELECT item.id, anchor.played,
                        ROW_NUMBER() OVER (PARTITION BY item.serverID, item.grandparentKey ORDER BY item.parentIndex, item.itemIndex) AS rank
                    FROM item JOIN anchor ON item.serverID = anchor.serverID AND item.grandparentKey = anchor.grandparentKey
                    WHERE item.type = 'episode' AND item.parentIndex > 0
                        AND item.parentIndex * 100000 + item.itemIndex > anchor.position
                        AND coalesce(item.playCount, 0) = 0 AND coalesce(item.resumePosition, 0) = 0
                        AND NOT EXISTS (
                            SELECT 1 FROM item busy WHERE busy.serverID = item.serverID AND busy.grandparentKey = item.grandparentKey
                                AND busy.type = 'episode' AND coalesce(busy.resumePosition, 0) > 0 AND coalesce(busy.playCount, 0) = 0)
                )
                SELECT \(QueryBuilder.itemColumns), candidates.played AS showPlayedAt FROM candidates JOIN item ON item.id = candidates.id
                WHERE candidates.rank = 1
                ORDER BY candidates.played DESC
                LIMIT ?
                """, arguments: [since, limit]).map { row in
                (item: try Self.decodeItem(row, decoder: decoder), playedAt: row["showPlayedAt"] as Date)
            }
        }
    }

    /// Shows with the most recently added episodes, newest first (one query: Home's "New Episodes").
    /// Shows not in the cache are left out.
    public func recentlyAddedShows(limit: Int = 24) async throws -> [MediaItem] {
        try await fetchItems("""
                WITH latest AS (
                    SELECT serverID, grandparentKey, MAX(addedAt) AS added FROM item
                    WHERE type = 'episode' AND grandparentKey IS NOT NULL AND addedAt IS NOT NULL
                    GROUP BY serverID, grandparentKey
                )
                SELECT \(QueryBuilder.itemColumns) FROM latest
                JOIN item ON item.serverID = latest.serverID AND item.key = latest.grandparentKey
                WHERE item.type = 'show'
                ORDER BY latest.added DESC
                LIMIT ?
                """, [limit])
    }

    /// The same title on other servers: items of the same type sharing any catalogue ID.
    public func otherSources(of id: ItemID) async throws -> [MediaItem] {
        try await fetchItems("""
                SELECT DISTINCT \(QueryBuilder.itemColumns), item.serverID, item.key FROM item
                JOIN externalID other ON other.itemID = item.id
                JOIN externalID mine ON mine.provider = other.provider AND mine.value = other.value
                JOIN item me ON me.id = mine.itemID
                WHERE me.serverID = ? AND me.key = ? AND item.serverID <> me.serverID AND item.type = me.type
                ORDER BY item.serverID, item.key
                """, [id.serverID, id.key])
    }

    /// Genre names used by items matching `filter`, for filter pickers.
    public func genres(matching filter: LibraryFilter = LibraryFilter()) async throws -> [String] {
        let query = QueryBuilder(filter).count()
        let sql = query.sql.replacingOccurrences(of: "SELECT COUNT(*) FROM item", with: """
            SELECT DISTINCT genre.name FROM item JOIN itemGenre ON itemGenre.itemID = item.id JOIN genre ON genre.id = itemGenre.genreID
            """)
        return try await writer.read { db in try String.fetchAll(db, sql: sql + " ORDER BY genre.name", arguments: query.arguments) }
    }

    /// Watch state changes made here (after playback) without waiting for the next sync.
    public func updateWatchState(_ id: ItemID, playCount: Int?, resumePosition: TimeInterval?, lastPlayedAt: Date?) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE item SET playCount = ?, resumePosition = ?, lastPlayedAt = ? WHERE serverID = ? AND key = ?",
                           arguments: [playCount, resumePosition, lastPlayedAt, id.serverID, id.key])
        }
    }

    /// Items read by `sql`, which selects `QueryBuilder.itemColumns`.
    private func fetchItems(_ sql: String, _ arguments: StatementArguments) async throws -> [MediaItem] {
        try await writer.read { db in try Self.decodeItems(Row.fetchCursor(db, sql: sql, arguments: arguments)) }
    }

    /// Payload plus the watch-state columns, which may be newer than the payload.
    static func decodeItems(_ rows: RowCursor) throws -> [MediaItem] {
        let decoder = JSONDecoder()
        var items: [MediaItem] = []
        while let row = try rows.next() {
            items.append(try decodeItem(row, decoder: decoder))
        }
        return items
    }

    /// Rows of `itemColumns` plus `total`.
    static func decodePage(_ rows: RowCursor) throws -> ItemPage {
        let decoder = JSONDecoder()
        var page = ItemPage(items: [], total: 0)
        while let row = try rows.next() {
            if page.items.isEmpty { page.total = row["total"] }
            page.items.append(try decodeItem(row, decoder: decoder))
        }
        return page
    }

    /// One row of `QueryBuilder.itemColumns`: the payload with the watch-state columns over it.
    static func decodeItem(_ row: Row, decoder: JSONDecoder) throws -> MediaItem {
        var item = try decoder.decode(MediaItem.self, from: row["payload"] as Data)
        item.playCount = row["playCount"]
        item.resumePosition = row["resumePosition"]
        item.lastPlayedAt = row["lastPlayedAt"]
        item.viewedLeafCount = row["viewedLeafCount"]
        return item
    }

    // MARK: Writing (used by LibrarySync)

    /// Saves a server's libraries in the given order and deletes the ones it no longer has, with their items.
    /// Returns how many were deleted.
    @discardableResult
    func saveLibraries(_ libraries: [Library], serverID: String) async throws -> Int {
        try await writer.write { db in
            try db.ensureServer(serverID)
            for (position, library) in libraries.enumerated() {
                try db.execute(sql: """
                    INSERT INTO library (serverID, key, title, type, updatedAt, position) VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT (serverID, key) DO UPDATE SET title = excluded.title, type = excluded.type,
                        updatedAt = excluded.updatedAt, position = excluded.position
                    """, arguments: [serverID, library.id, library.title, library.type.rawValue, library.updatedAt, position])
            }
            return try db.deleteRows(from: "library", "SELECT id, key FROM library WHERE serverID = ?", arguments: [serverID],
                                     keeping: Set(libraries.map(\.id)))
        }
    }

    func libraryRowID(_ db: Database, _ library: Library) throws -> Int64 {
        guard let id = try Int64.fetchOne(db, sql: "SELECT id FROM library WHERE serverID = ? AND key = ?",
                                          arguments: [library.serverID, library.id]) else {
            throw DatabaseError(message: "library \(library.serverID)/\(library.id) not saved")
        }
        return id
    }

    /// Saves `items`; returns how many were new or changed.
    @discardableResult
    func upsert(_ items: [MediaItem], in library: Library) async throws -> Int {
        try await writer.write { db in
            let libraryID = try self.libraryRowID(db, library)
            var writer = ItemWriter(db)
            var changed = 0
            for item in items {
                if try writer.upsert(item, libraryID: libraryID) { changed += 1 }
            }
            return changed
        }
    }

    func itemCount(in library: Library, type: ItemType) async throws -> Int {
        try await writer.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM item JOIN library ON library.id = item.libraryID
                WHERE library.serverID = ? AND library.key = ? AND item.type = ?
                """, arguments: [library.serverID, library.id, type.rawValue]) ?? 0
        }
    }

    /// Deletes the library's items of `type` whose keys aren't in `keep`. Returns how many.
    func deleteItems(in library: Library, type: ItemType, keeping keep: Set<String>) async throws -> Int {
        try await writer.write { db in
            let libraryID = try self.libraryRowID(db, library)
            return try db.deleteRows(from: "item", "SELECT id, key FROM item WHERE libraryID = ? AND type = ?",
                                     arguments: [libraryID, type.rawValue], keeping: keep)
        }
    }

    struct SyncState: Equatable {
        var highWaterMark: Date?
        var lastFullSyncAt: Date?
    }

    func syncState(_ library: Library, type: ItemType) async throws -> SyncState? {
        try await writer.read { db in
            try Row.fetchOne(db, sql: """
                SELECT syncState.highWaterMark, syncState.lastFullSyncAt FROM syncState
                JOIN library ON library.id = syncState.libraryID
                WHERE library.serverID = ? AND library.key = ? AND syncState.itemType = ?
                """, arguments: [library.serverID, library.id, type.rawValue])
                .map { SyncState(highWaterMark: $0["highWaterMark"], lastFullSyncAt: $0["lastFullSyncAt"]) }
        }
    }

    func saveSyncState(_ state: SyncState, _ library: Library, type: ItemType) async throws {
        try await writer.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO syncState (libraryID, itemType, highWaterMark, lastFullSyncAt) VALUES (?, ?, ?, ?)",
                           arguments: [try self.libraryRowID(db, library), type.rawValue, state.highWaterMark, state.lastFullSyncAt])
        }
    }

    func finishSync(serverID: String, at date: Date) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE server SET lastSyncedAt = ? WHERE id = ?", arguments: [date, serverID])
            try Self.pruneLookups(db)
        }
    }

    /// Genres, people and collections no item refers to any more.
    static func pruneLookups(_ db: Database) throws {
        try db.execute(sql: """
            DELETE FROM genre WHERE NOT EXISTS (SELECT 1 FROM itemGenre WHERE genreID = genre.id);
            DELETE FROM person WHERE NOT EXISTS (SELECT 1 FROM credit WHERE personID = person.id);
            DELETE FROM collection WHERE NOT EXISTS (SELECT 1 FROM itemCollection WHERE collectionID = collection.id);
            """)
    }
}

/// Some matches of a filter, and how many there are in all.
public struct ItemPage: Sendable, Equatable {
    public var items: [MediaItem]
    public var total: Int

    public init(items: [MediaItem], total: Int) {
        self.items = items
        self.total = total
    }
}
