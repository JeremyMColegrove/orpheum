import Foundation
import LibraryStore
import MediaCore
import Observation
import os

/// Runs library syncs in the background so the UI never waits for one:
/// when a server connects (app launch), when the app comes back to the foreground and the last
/// sync is older than `staleAfter`, every `interval` while the app stays open, and on "Sync Now",
/// which re-lists everything (`forceFull`) so deletions show up at once.
///
/// The UI keeps showing the cache throughout; `didChange` tells it to re-read after a sync that
/// changed something.
@MainActor
@Observable
public final class SyncCoordinator {
    public enum ServerState: Equatable, Sendable {
        case idle
        case syncing
        /// The last sync failed; the cache still shows what it had.
        case failed(String)
    }

    public struct Policy: Sendable {
        /// A foreground return syncs again only when the last sync is older than this.
        public var staleAfter: TimeInterval
        /// Background syncs while the app stays open.
        public var interval: TimeInterval

        public init(staleAfter: TimeInterval = 5 * 60, interval: TimeInterval = 15 * 60) {
            self.staleAfter = staleAfter
            self.interval = interval
        }
    }

    public private(set) var states: [String: ServerState] = [:]
    /// When each server's last successful sync started.
    public private(set) var lastSynced: [String: Date] = [:]
    public var isSyncing: Bool { states.values.contains(.syncing) }
    /// The most recent successful sync of any server.
    public var lastSyncedAt: Date? { lastSynced.values.max() }

    /// Called with the server ID after a sync that changed the cache.
    var didChange: @MainActor (String) -> Void = { _ in }

    private let librarySync: LibrarySync
    private let policy: Policy
    private let now: @Sendable () -> Date
    private var running: [String: Task<Void, Never>] = [:]
    /// A "Sync Now" that arrived while a normal sync was running: runs right after it.
    private var pendingFull: [String: any MediaServerBackend] = [:]
    private var periodic: Task<Void, Never>?
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Sync")

    public init(store: LibraryStore, policy: Policy = Policy(), now: @escaping @Sendable () -> Date = { Date() }) {
        librarySync = LibrarySync(store: store, now: now)
        self.policy = policy
        self.now = now
    }

    /// Syncs one server unless a sync of it is already running. `force` re-lists everything; if a
    /// sync is running it runs once that one finishes.
    public func sync(_ backend: any MediaServerBackend, force: Bool = false) {
        let serverID = backend.serverID
        if running[serverID] != nil {
            if force { pendingFull[serverID] = backend }
            return
        }
        states[serverID] = .syncing
        let started = now()
        // Below the UI's priority: a first sync decodes and writes thousands of titles, and on
        // Apple TV it would otherwise compete with scrolling and transitions for the CPU.
        running[serverID] = Task(priority: .utility) { [librarySync] in
            let result: Result<SyncReport, Error>
            do {
                result = .success(try await librarySync.sync(backend, options: LibrarySync.Options(forceFull: force)))
            } catch {
                result = .failure(error)
            }
            self.finish(serverID, started: started, result: result)
        }
    }

    /// Syncs every server in `backends` whose last sync is older than `staleAfter` (or never ran).
    public func syncStale(_ backends: [any MediaServerBackend]) {
        let cutoff = now().addingTimeInterval(-policy.staleAfter)
        for backend in backends where (lastSynced[backend.serverID] ?? .distantPast) <= cutoff {
            sync(backend)
        }
    }

    /// Waits for every running sync (tests, and "Sync Now" feedback).
    public func waitUntilIdle() async {
        while let task = running.values.first {
            await task.value
        }
    }

    /// Re-syncs stale servers every `interval` until `stopPeriodic()`.
    public func startPeriodic(_ backends: @escaping @MainActor () -> [any MediaServerBackend]) {
        periodic?.cancel()
        let interval = policy.interval
        periodic = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { return }
                self.syncStale(backends())
            }
        }
    }

    public func stopPeriodic() {
        periodic?.cancel()
        periodic = nil
    }

    /// Stops everything (sign-out).
    func cancelAll() {
        stopPeriodic()
        pendingFull = [:]
        running.values.forEach { $0.cancel() }
        running = [:]
        states = [:]
    }

    func forget(_ serverID: String) {
        running[serverID]?.cancel()
        running[serverID] = nil
        pendingFull[serverID] = nil
        states[serverID] = nil
        lastSynced[serverID] = nil
    }

    private func finish(_ serverID: String, started: Date, result: Result<SyncReport, Error>) {
        // Cancelled by sign-out or `forget`: nothing to record.
        guard running[serverID] != nil else { return }
        running[serverID] = nil
        switch result {
        case let .success(report):
            states[serverID] = .idle
            lastSynced[serverID] = started
            let changed = report.removedLibraries > 0 || report.entries.contains { $0.upserted > 0 || $0.deleted > 0 }
            if changed { didChange(serverID) }
        case let .failure(error):
            if error is CancellationError {
                states[serverID] = .idle
            } else {
                Self.logger.error("Sync failed: \(String(describing: error), privacy: .public)")
                states[serverID] = .failed(UserMessage.for(error))
            }
        }
        if let backend = pendingFull.removeValue(forKey: serverID) {
            sync(backend, force: true)
        }
    }
}
