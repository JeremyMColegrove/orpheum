import Foundation
import GRDB
import MediaCore
import os

/// The list of downloads, in its own database beside the files. Unlike the library cache it can't
/// be rebuilt from the server (it says which files are ours and what they hold), so it lives in
/// Application Support and is never deleted to start over: a newer schema it doesn't know is an
/// error, not a reset.
public final class DownloadStore: Sendable {
    static let logger = Logger(subsystem: AppLog.subsystem, category: "LibraryStore.Downloads")

    let writer: any DatabaseWriter

    init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    public static func open(at url: URL) throws -> DownloadStore {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.label = "DownloadStore"
        return try DownloadStore(writer: DatabasePool(path: url.path, configuration: configuration))
    }

    /// A store that lives only in memory (tests, previews).
    public static func inMemory() throws -> DownloadStore {
        try DownloadStore(writer: DatabaseQueue())
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE download (
                    id TEXT PRIMARY KEY,
                    serverID TEXT NOT NULL,
                    itemKey TEXT NOT NULL,
                    -- DownloadStatus.kind, for filtering without decoding.
                    status TEXT NOT NULL,
                    createdAt DATETIME NOT NULL,
                    -- The whole DownloadRecord as JSON: what reads return.
                    payload BLOB NOT NULL
                );
                CREATE INDEX download_item ON download(serverID, itemKey);
                """)
        }
        return migrator
    }

    /// Every download, oldest first.
    public func all() async throws -> [DownloadRecord] {
        try await writer.read { db in
            let decoder = JSONDecoder()
            var records: [DownloadRecord] = []
            let rows = try Row.fetchCursor(db, sql: "SELECT payload FROM download ORDER BY createdAt, id")
            while let row = try rows.next() {
                do {
                    records.append(try decoder.decode(DownloadRecord.self, from: row["payload"] as Data))
                } catch {
                    // Written by a newer version: left alone rather than lost.
                    Self.logger.error("Skipped a download record that can't be read: \(String(describing: error), privacy: .public)")
                }
            }
            return records
        }
    }

    /// Inserts or replaces each record.
    public func save(_ records: [DownloadRecord]) async throws {
        guard !records.isEmpty else { return }
        let encoder = JSONEncoder()
        let rows = try records.map { record in
            (record, try encoder.encode(record))
        }
        try await writer.write { db in
            for (record, payload) in rows {
                try db.execute(sql: """
                    INSERT OR REPLACE INTO download (id, serverID, itemKey, status, createdAt, payload)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: [record.id, record.itemID.serverID, record.itemID.key, record.status.kind, record.createdAt, payload])
            }
        }
    }

    public func save(_ record: DownloadRecord) async throws {
        try await save([record])
    }

    public func delete(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        try await writer.write { db in
            for id in ids { try db.execute(sql: "DELETE FROM download WHERE id = ?", arguments: [id]) }
        }
    }

    /// Deletes every record (sign-out; the files go with them).
    public func eraseAll() async throws {
        try await writer.write { db in try db.execute(sql: "DELETE FROM download") }
    }
}
