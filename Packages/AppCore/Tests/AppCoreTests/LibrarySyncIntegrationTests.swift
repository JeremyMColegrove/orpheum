import Foundation
import LibraryStore
import MediaCore
import PlexKit
import Testing
@testable import AppCore

/// A full sync of the real test server into the cache. Read-only. Runs when the
/// Debug Mac app has written its developer session (sign in once), and is skipped otherwise.
@Suite(.enabled(if: LiveSync.session != nil, "No Plex session: sign in with the Debug Mac app"))
struct LibrarySyncIntegrationTests {
    @Test func fullSyncOfTheTestServer() async throws {
        let session = try #require(LiveSync.session)
        let client = ClientIdentity.make(clientIdentifier: session.clientIdentifier, deviceName: "Orpheum Integration Tests", version: "0.1.0-tests")
        let provider = PlexAccountProvider(client: client)
        let account = AccountSession(account: Account(backend: .plex, id: "tests", username: session.username), token: session.token)
        let server = try #require(try await provider.servers(for: account).first, "account has no servers")
        let backend = try await provider.connect(to: server, session: account)

        let store = try LibraryStore.inMemory()
        let sync = LibrarySync(store: store)
        let clock = ContinuousClock()
        var report: SyncReport?
        let fullTime = try await clock.measure { report = try await sync.sync(backend) }
        let full = try #require(report)
        #expect(full.entries.allSatisfy { $0.mode == .full })

        // Every synced library type holds exactly what the server says it has.
        for library in try await backend.libraries() {
            for type in LibrarySync.itemTypes(for: library.type) {
                var filter = LibraryFilter()
                filter.libraries = [LibraryRef(library)]
                filter.types = [type]
                let cached = try await store.count(matching: filter)
                #expect(cached == (try await backend.itemCount(in: library, type: type)), "\(library.title) \(type.rawValue)")
            }
        }

        // A second sync is incremental and changes nothing.
        var second: SyncReport?
        let incrementalTime = try await clock.measure { second = try await sync.sync(backend) }
        #expect(try #require(second).entries.allSatisfy { $0.mode == .incremental && $0.deleted == 0 })

        // Search and the HDR filter work on real data.
        var hdr = LibraryFilter()
        hdr.dynamicRanges = DynamicRangeKind.allHDR
        let hdrCount = try await store.count(matching: hdr)
        let total = try await store.count(matching: LibraryFilter())
        let searchTime = try await clock.measure { _ = try await store.search("the") }
        print("""
            Live sync: \(full.entries.reduce(0) { $0 + $1.upserted }) items in \(fullTime) (full), \
            incremental \(incrementalTime); \(total) items cached, \(hdrCount) HDR; search \(searchTime)
            """)
        #expect(total > 0)
    }
}

enum LiveSync {
    static let session: DeveloperSession? = {
        #if os(macOS)
        guard let directory = DeveloperSession.defaultDirectory,
              let data = try? Data(contentsOf: directory.appendingPathComponent(DeveloperSession.fileName)) else { return nil }
        return try? JSONDecoder().decode(DeveloperSession.self, from: data)
        #else
        return nil
        #endif
    }()

    /// Streaming real movies from the server (on-screen windows, minutes, the network) is
    /// opt-in: `PLEX_TEST_PLAYBACK=1`. The suite instead plays half-second clips cut from the same
    /// files, offline and offscreen (PlaybackKit's `ServerClipTests`; `ServerClipRecorder` makes them).
    static var playback: Bool { session != nil && ProcessInfo.processInfo.environment["PLEX_TEST_PLAYBACK"] == "1" }
}
