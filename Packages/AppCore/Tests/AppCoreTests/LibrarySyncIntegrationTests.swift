import Foundation
import LibraryStore
import MediaCore
import PlexKit
import PlexKitTestSupport
import Testing
@testable import AppCore

/// A full sync of a Plex server into the cache, through the real Plex backend: against PlexKit's
/// `FakePlexServer` every run, and against the real test server too with PLEX_TEST_LIVE=1 and the
/// Debug Mac app signed in. Read-only.
struct LibrarySyncIntegrationTests {
    enum Server: String, CaseIterable, Sendable { case fake, live }

    static var servers: [Server] { LiveSync.session == nil ? [.fake] : [.fake, .live] }

    @Test(arguments: Self.servers)
    func fullSyncOfTheTestServer(_ kind: Server) async throws {
        let provider: PlexAccountProvider
        let account: AccountSession
        switch kind {
        case .fake:
            let server = try FakePlexServer()
            let client = ClientIdentity.make(clientIdentifier: "orpheum-tests", deviceName: "Orpheum Tests", version: "0.1.0-tests")
            provider = PlexAccountProvider(client: client, session: server.session)
            account = AccountSession(account: Account(backend: .plex, id: "tests", username: "fake"), token: server.accountToken)
        case .live:
            let session = try #require(LiveSync.session)
            let client = ClientIdentity.make(clientIdentifier: session.clientIdentifier, deviceName: "Orpheum Integration Tests", version: "0.1.0-tests")
            provider = PlexAccountProvider(client: client)
            account = AccountSession(account: Account(backend: .plex, id: "tests", username: session.username), token: session.token)
        }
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
            \(kind.rawValue.capitalized) sync: \(full.entries.reduce(0) { $0 + $1.upserted }) items in \(fullTime) (full), \
            incremental \(incrementalTime); \(total) items cached, \(hdrCount) HDR; search \(searchTime)
            """)
        #expect(total > 0)
        if kind == .fake { #expect(hdrCount > 0, "the fake has HDR movies") }
    }
}

enum LiveSync {
    /// Nil unless live tests were asked for (`PlexLiveTests.requested`, e.g. PLEX_TEST_LIVE=1): being
    /// signed in to the Debug app is not a request to test against the real server.
    static let session: DeveloperSession? = {
        guard PlexLiveTests.requested else { return nil }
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
