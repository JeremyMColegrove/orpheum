import Foundation
import MediaCore

/// Keeps the cache in step with each server.
///
/// Per library and item type: the first sync (or one after `fullSyncInterval`) lists everything and
/// deletes what the server no longer has. Otherwise it asks only for items changed since the latest
/// change it has seen, then compares the server's item count with the cache's; if they differ
/// (something was deleted, or a change was missed) it falls back to a full listing.
///
/// A sync of a server that is already running is joined, not started twice.
public actor LibrarySync {
    public struct Options: Sendable {
        /// How often to re-list everything, which is what catches deletions that the count check
        /// can't see (one item deleted and another added) and watch state cleared elsewhere.
        public var fullSyncInterval: TimeInterval
        /// List everything now.
        public var forceFull: Bool

        public init(fullSyncInterval: TimeInterval = 24 * 60 * 60, forceFull: Bool = false) {
            self.fullSyncInterval = fullSyncInterval
            self.forceFull = forceFull
        }
    }

    let store: LibraryStore
    let now: @Sendable () -> Date
    private var running: [String: Task<SyncReport, Error>] = [:]

    public init(store: LibraryStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
    }

    public func sync(_ backend: any MediaServerBackend, options: Options = Options()) async throws -> SyncReport {
        let serverID = backend.serverID
        if let task = running[serverID] { return try await task.value }
        let store = store, now = now
        let task = Task { try await Self.run(backend, store: store, options: options, now: now) }
        running[serverID] = task
        defer { running[serverID] = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// The item types listed for each kind of library. Others (photos…) are kept as libraries only.
    public static func itemTypes(for libraryType: ItemType) -> [ItemType] {
        switch libraryType {
        case .movie: [.movie]
        case .show: [.show, .season, .episode]
        case .artist: [.artist, .album, .track]
        default: []
        }
    }

    private static func run(_ backend: any MediaServerBackend, store: LibraryStore, options: Options,
                            now: @Sendable () -> Date) async throws -> SyncReport {
        let started = now()
        let libraries = try await backend.libraries()
        var report = SyncReport(serverID: backend.serverID)
        report.removedLibraries = try await store.saveLibraries(libraries, serverID: backend.serverID)
        for library in libraries {
            for type in itemTypes(for: library.type) {
                try Task.checkCancellation()
                report.entries.append(try await sync(library, type: type, backend: backend, store: store,
                                                     options: options, started: started))
            }
        }
        if let playlists = backend.playlists {
            report.playlists = try await syncPlaylists(playlists, serverID: backend.serverID, store: store, now: now)
        }
        try await store.finishSync(serverID: backend.serverID, at: started)
        LibraryStore.logger.info("Synced \(backend.serverID, privacy: .private): \(report.summary, privacy: .public)")
        return report
    }

    private static func sync(_ library: Library, type: ItemType, backend: any MediaServerBackend, store: LibraryStore,
                             options: Options, started: Date) async throws -> SyncReport.Entry {
        let state = try await store.syncState(library, type: type)
        var entry = SyncReport.Entry(library: LibraryRef(library), type: type, mode: .incremental)
        var mark = state?.highWaterMark

        let fullDue = state?.lastFullSyncAt.map { started.timeIntervalSince($0) >= options.fullSyncInterval } ?? true
        if !options.forceFull, !fullDue, let since = state?.highWaterMark {
            let serverCount = try await backend.itemCount(in: library, type: type)
            for try await page in backend.items(in: library, type: type, updatedSince: since) {
                entry.upserted += try await store.upsert(page, in: library)
                mark = latestChange(page, after: mark)
            }
            if try await store.itemCount(in: library, type: type) == serverCount {
                try await store.saveSyncState(.init(highWaterMark: mark, lastFullSyncAt: state?.lastFullSyncAt), library, type: type)
                return entry
            }
            // The counts differ: something was deleted, or a change was missed. List everything.
        }

        entry.mode = .full
        var seen = Set<String>()
        for try await page in backend.items(in: library, type: type, updatedSince: nil) {
            entry.upserted += try await store.upsert(page, in: library)
            seen.formUnion(page.map(\.id.key))
            mark = latestChange(page, after: mark)
        }
        entry.deleted = try await store.deleteItems(in: library, type: type, keeping: seen)
        try await store.saveSyncState(.init(highWaterMark: mark, lastFullSyncAt: started), library, type: type)
        return entry
    }

    /// The latest server-side change time in `items`: incremental listings ask for changes at or after it.
    static func latestChange(_ items: [MediaItem], after mark: Date?) -> Date? {
        items.flatMap { [$0.updatedAt, $0.lastPlayedAt] }.compactMap(\.self).reduce(mark) { latest, date in
            latest.map { max($0, date) } ?? date
        }
    }
}

public struct SyncReport: Sendable, Equatable {
    public struct Playlists: Sendable, Equatable {
        /// Playlists the server listed.
        public var listed = 0
        /// Playlists whose entries were fetched (new or changed).
        public var fetched = 0
        /// Playlists the server no longer has, deleted here.
        public var removed = 0
        /// Fetched, but not saved because they were edited here meanwhile.
        public var skipped = 0
    }

    public enum Mode: Sendable, Equatable {
        case full, incremental
    }

    public struct Entry: Sendable, Equatable {
        public let library: LibraryRef
        public let type: ItemType
        public var mode: Mode
        /// Items written (new or changed; a full sync rewrites everything).
        public var upserted = 0
        public var deleted = 0
    }

    public let serverID: String
    public var entries: [Entry] = []
    /// Libraries the server no longer has, deleted with their items.
    public var removedLibraries = 0
    /// Nil when the backend has no playlists or they couldn't be synced (the libraries still were).
    public var playlists: Playlists?

    var summary: String {
        let libraries = entries.map { "\($0.library.libraryID)/\($0.type.rawValue) \($0.mode) +\($0.upserted) -\($0.deleted)" }
        let playlists = playlists.map { ["playlists \($0.listed) listed, \($0.fetched) fetched, -\($0.removed)"] } ?? []
        return (libraries + playlists).joined(separator: ", ")
    }
}
