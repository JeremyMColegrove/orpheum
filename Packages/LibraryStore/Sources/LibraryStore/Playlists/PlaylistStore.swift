import Foundation
import GRDB
import MediaCore

/// How a list of playlists is ordered.
public enum PlaylistOrder: Sendable, Equatable {
    /// Most recently played first (started here, or played elsewhere as the server says). Never
    /// played ones follow, most recently changed first.
    case recentlyPlayed
    /// Most recently changed first (added to, reordered, renamed, here or elsewhere): the order an
    /// "Add to Playlist" picker offers them in.
    case recentlyUpdated
    /// Newest playlist first.
    case recentlyAdded
    /// A–Z by title.
    case title
}

/// The local copy of each server's playlists. `LibrarySync` fills it; AppCore also writes its own
/// edits here as soon as they're made (`savePlaylist`, `saveEntries`), so the screen changes before
/// the server confirms. A sync that started before such an edit never overwrites it.
extension LibraryStore {
    // MARK: Reading

    /// Playlists of every server (or one), optionally of one kind.
    public func playlists(kind: Playlist.Kind? = nil, serverID: String? = nil, order: PlaylistOrder = .title,
                          limit: Int? = nil) async throws -> [Playlist] {
        let orderBy = switch order {
        case .recentlyPlayed: "\(Self.playedAt) DESC, updatedAt DESC, sortKey, id"
        case .recentlyUpdated: "updatedAt DESC, sortKey, id"
        case .recentlyAdded: "addedAt DESC, sortKey, id"
        case .title: "sortKey, id"
        }
        return try await writer.read { db in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT \(Self.playlistColumns) FROM playlist
                WHERE (?1 IS NULL OR kind = ?1) AND (?2 IS NULL OR serverID = ?2)
                ORDER BY \(orderBy) LIMIT ?3
                """, arguments: [kind?.rawValue, serverID, limit ?? -1])
            let decoder = JSONDecoder()
            var playlists: [Playlist] = []
            while let row = try rows.next() { playlists.append(try Self.decodePlaylist(row, decoder: decoder)) }
            return playlists
        }
    }

    public func playlist(_ id: PlaylistID) async throws -> Playlist? {
        try await writer.read { db in
            try Row.fetchOne(db, sql: "SELECT \(Self.playlistColumns) FROM playlist WHERE serverID = ? AND key = ?",
                             arguments: [id.serverID, id.key])
                .map { try Self.decodePlaylist($0, decoder: JSONDecoder()) }
        }
    }

    /// The playlist's entries in order, with watch state from the library where the item is cached.
    /// Nil when the playlist isn't saved or its entries were never fetched (show a placeholder and
    /// fetch them), which is different from an empty playlist.
    public func entries(of id: PlaylistID) async throws -> [PlaylistEntry]? {
        try await writer.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT id, entriesSavedAt IS NOT NULL AS known FROM playlist
                WHERE serverID = ? AND key = ?
                """, arguments: [id.serverID, id.key]), row["known"] as Bool else { return nil }
            let rows = try Row.fetchCursor(db, sql: """
                SELECT playlistEntry.entryKey, playlistEntry.payload, item.id AS cachedID, item.playCount,
                    item.resumePosition, item.lastPlayedAt, item.viewedLeafCount
                FROM playlistEntry
                LEFT JOIN item ON item.serverID = ? AND item.key = playlistEntry.itemKey
                WHERE playlistEntry.playlistID = ? ORDER BY playlistEntry.position
                """, arguments: [id.serverID, row["id"] as Int64])
            let decoder = JSONDecoder()
            var entries: [PlaylistEntry] = []
            while let row = try rows.next() {
                var item = try decoder.decode(MediaItem.self, from: row["payload"] as Data)
                if row["cachedID"] as Int64? != nil {
                    item.playCount = row["playCount"]
                    item.resumePosition = row["resumePosition"]
                    item.lastPlayedAt = row["lastPlayedAt"]
                    item.viewedLeafCount = row["viewedLeafCount"]
                }
                entries.append(PlaylistEntry(id: PlaylistEntryID(rawValue: row["entryKey"]), item: item))
            }
            return entries
        }
    }

    /// For each playlist holding any of `items`, how many of them it holds (each item counted
    /// once). An "Add to Playlist" picker greys out playlists that already hold all of them.
    /// Playlists whose entries were never fetched aren't counted.
    public func playlistMembership(of items: [ItemID]) async throws -> [PlaylistID: Int] {
        let byServer = Dictionary(grouping: Set(items), by: \.serverID)
        guard !byServer.isEmpty else { return [:] }
        return try await writer.read { db in
            var counts: [PlaylistID: Int] = [:]
            for (serverID, ids) in byServer {
                // SQLite allows 32,766 parameters; stay well under in chunks.
                var perPlaylist: [String: Set<String>] = [:]
                for chunk in stride(from: 0, to: ids.count, by: 10_000).map({ Array(ids[$0..<min($0 + 10_000, ids.count)]) }) {
                    let marks = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                    let rows = try Row.fetchCursor(db, sql: """
                        SELECT DISTINCT playlist.key, playlistEntry.itemKey FROM playlistEntry
                        JOIN playlist ON playlist.id = playlistEntry.playlistID
                        WHERE playlist.serverID = ? AND playlistEntry.itemKey IN (\(marks))
                        """, arguments: StatementArguments([serverID] + chunk.map(\.key)))
                    while let row = try rows.next() { perPlaylist[row["key"], default: []].insert(row["itemKey"]) }
                }
                for (key, held) in perPlaylist { counts[PlaylistID(serverID: serverID, key: key)] = held.count }
            }
            return counts
        }
    }

    // MARK: Edits made here

    /// Saves the playlist's fields (title, summary, picture, counts…) as edited here or as the
    /// server returned them after an edit, adding it if it's new. Entries are left as they are.
    public func savePlaylist(_ playlist: Playlist, editedAt: Date = Date()) async throws {
        try await writer.write { db in
            try db.ensureServer(playlist.id.serverID)
            try Self.upsertPlaylist(db, playlist)
            try db.execute(sql: "UPDATE playlist SET editedAt = ? WHERE serverID = ? AND key = ?",
                           arguments: [editedAt, playlist.id.serverID, playlist.id.key])
        }
    }

    /// Replaces the playlist's entries with `entries`, as edited here (added, moved, removed).
    /// Does nothing when the playlist isn't saved.
    public func saveEntries(_ entries: [PlaylistEntry], of id: PlaylistID, editedAt: Date = Date()) async throws {
        try await writer.write { db in
            guard let rowID = try Int64.fetchOne(db, sql: "SELECT id FROM playlist WHERE serverID = ? AND key = ?",
                                                 arguments: [id.serverID, id.key]) else { return }
            try Self.replaceEntries(db, entries, playlistRowID: rowID)
            try db.execute(sql: "UPDATE playlist SET editedAt = ?, entriesSavedAt = ? WHERE id = ?",
                           arguments: [editedAt, editedAt, rowID])
        }
    }

    /// Forgets a playlist deleted here (its entries go with it).
    public func deletePlaylist(_ id: PlaylistID) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM playlist WHERE serverID = ? AND key = ?", arguments: [id.serverID, id.key])
        }
    }

    /// Notes that the playlist started playing here, for "recently played" (Plex doesn't count
    /// a playlist as played when its songs are played one by one).
    public func markPlaylistPlayed(_ id: PlaylistID, at date: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE playlist SET playedHereAt = ? WHERE serverID = ? AND key = ?",
                           arguments: [date, id.serverID, id.key])
        }
    }

    // MARK: Writing (used by LibrarySync)

    /// Saves a server's playlist listing and (unless `removingOthers` is false, for a listing of
    /// some playlists only) deletes the playlists it no longer has. Returns the
    /// playlists whose entries need fetching: never fetched, or changed since (updatedAt, item
    /// count or duration differ from when they were fetched). Playlists edited here after
    /// `listedAt` keep their fields as edited, and aren't deleted for missing from the listing
    /// (one created here while it was on its way isn't in it).
    func savePlaylistListing(_ playlists: [Playlist], serverID: String, listedAt: Date,
                             removingOthers: Bool = true) async throws -> (stale: [Playlist], removed: Int) {
        try await writer.write { db in
            try db.ensureServer(serverID)
            var stale: [Playlist] = []
            for playlist in playlists {
                let saved = try Row.fetchOne(db, sql: """
                    SELECT editedAt, entriesFetchedAt, entriesUpdatedAt, entriesItemCount, entriesDuration
                    FROM playlist WHERE serverID = ? AND key = ?
                    """, arguments: [serverID, playlist.id.key])
                if let editedAt = saved?["editedAt"] as Date?, editedAt >= listedAt {
                    // Edited here while the listing was on its way: it's older than what we have.
                    continue
                }
                try Self.upsertPlaylist(db, playlist)
                let changed = saved.map { saved in
                    saved["entriesFetchedAt"] as Date? == nil
                        || saved["entriesUpdatedAt"] as Date? != playlist.updatedAt
                        || saved["entriesItemCount"] as Int? != playlist.itemCount
                        || saved["entriesDuration"] as Double? != playlist.duration
                } ?? true
                if changed { stale.append(playlist) }
            }
            guard removingOthers else { return (stale, 0) }
            // Playlists edited here after the listing started aren't deleted for missing from it.
            let removed = try db.deleteRows(from: "playlist", "SELECT id, key FROM playlist WHERE serverID = ? AND (editedAt IS NULL OR editedAt < ?)",
                                            arguments: [serverID, listedAt], keeping: Set(playlists.map(\.id.key)))
            return (stale, removed)
        }
    }

    /// Saves entries fetched from the server for `playlist` (as it was listed before the fetch).
    /// Returns false, saving nothing, when the playlist is gone or was edited here after
    /// `fetchStarted`: the next sync fetches it again.
    func saveFetchedEntries(_ entries: [PlaylistEntry], of playlist: Playlist, fetchStarted: Date) async throws -> Bool {
        try await writer.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT id, editedAt FROM playlist WHERE serverID = ? AND key = ?",
                                             arguments: [playlist.id.serverID, playlist.id.key]) else { return false }
            if let editedAt = row["editedAt"] as Date?, editedAt >= fetchStarted { return false }
            let rowID: Int64 = row["id"]
            try Self.replaceEntries(db, entries, playlistRowID: rowID)
            try db.execute(sql: """
                UPDATE playlist SET entriesUpdatedAt = ?, entriesItemCount = ?, entriesDuration = ?, entriesFetchedAt = ?,
                    entriesSavedAt = ?
                WHERE id = ?
                """, arguments: [playlist.updatedAt, playlist.itemCount, playlist.duration, fetchStarted, fetchStarted, rowID])
            return true
        }
    }

    // MARK: Rows

    /// Played here or elsewhere, whichever is later; '' when never (sorts last, descending).
    /// DATETIME columns are ISO-like text, so text order is time order.
    private static let playedAt = "MAX(coalesce(lastPlayedAt, ''), coalesce(playedHereAt, ''))"

    static let playlistColumns = "payload, playedHereAt"

    static func decodePlaylist(_ row: Row, decoder: JSONDecoder) throws -> Playlist {
        var playlist = try decoder.decode(Playlist.self, from: row["payload"] as Data)
        if let here = row["playedHereAt"] as Date?, playlist.lastPlayedAt.map({ here > $0 }) ?? true {
            playlist.lastPlayedAt = here
        }
        return playlist
    }

    private static func upsertPlaylist(_ db: Database, _ playlist: Playlist) throws {
        try db.execute(sql: """
            INSERT INTO playlist (serverID, key, kind, isSmart, sortKey, addedAt, updatedAt, lastPlayedAt, payload)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (serverID, key) DO UPDATE SET
                kind = excluded.kind, isSmart = excluded.isSmart, sortKey = excluded.sortKey,
                addedAt = excluded.addedAt, updatedAt = excluded.updatedAt,
                lastPlayedAt = excluded.lastPlayedAt, payload = excluded.payload
            """, arguments: [
                playlist.id.serverID, playlist.id.key, playlist.kind.rawValue, playlist.isSmart,
                SearchText.fold(playlist.title), playlist.addedAt, playlist.updatedAt, playlist.lastPlayedAt,
                try JSONEncoder().encode(playlist),
            ])
    }

    private static func replaceEntries(_ db: Database, _ entries: [PlaylistEntry], playlistRowID: Int64) throws {
        try db.execute(sql: "DELETE FROM playlistEntry WHERE playlistID = ?", arguments: [playlistRowID])
        let encoder = JSONEncoder()
        let insert = try db.cachedStatement(sql: """
            INSERT INTO playlistEntry (playlistID, position, entryKey, itemKey, payload) VALUES (?, ?, ?, ?, ?)
            """)
        for (position, entry) in entries.enumerated() {
            try insert.execute(arguments: [playlistRowID, position, entry.id.rawValue, entry.item.id.key,
                                           try encoder.encode(entry.item)])
        }
    }
}
