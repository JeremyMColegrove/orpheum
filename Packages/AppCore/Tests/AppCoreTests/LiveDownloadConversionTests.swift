import Foundation
import LibraryStore
import MediaCore
import PlexKit
import Testing
@testable import AppCore

/// A lower-quality download of a real movie, through the real manager and server, up to the
/// conversion's progress (the transfer itself is faked). `PLEX_TEST_TRANSCODE=1`.
@MainActor
@Suite(.enabled(if: LiveSync.session != nil && ProcessInfo.processInfo.environment["PLEX_TEST_TRANSCODE"] == "1"))
struct LiveDownloadConversionTests {
    @Test func aMovieConvertsOnTheServer() async throws {
        let session = try #require(LiveSync.session)
        let client = ClientIdentity.make(clientIdentifier: session.clientIdentifier, deviceName: "Orpheum Integration Tests", version: "0.1.0-tests")
        let provider = PlexAccountProvider(client: client)
        let account = AccountSession(account: Account(backend: .plex, id: "tests", username: session.username), token: session.token)
        let server = try #require(try await provider.servers(for: account).first, "account has no servers")
        let backend = try await provider.connect(to: server, session: account)
        let movies = try #require(try await backend.libraries().first { $0.type == .movie })
        var movie: MediaItem?
        for try await page in backend.items(in: movies, type: .movie, updatedSince: nil) {
            movie = page.first { ($0.media.first?.bitrate ?? 0) > 6000 }
            if movie != nil { break }
        }
        let item = try #require(movie)

        var policy = DownloadManager.Policy()
        policy.storageMargin = 0
        policy.conversionPollInterval = 1
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live-conversion-\(UUID().uuidString)")
        let manager = DownloadManager(store: try DownloadStore.inMemory(), files: DownloadFiles(folder: folder),
                                      transport: FakeTransport(file: Data()), network: FakeNetwork(), policy: policy,
                                      allowsCellular: { false }, backend: { _ in backend })
        await manager.start()
        manager.download([item], quality: .video(StreamQuality(maxBitrate: 4000, maxHeight: 720)))
        var seen: [String] = []
        for _ in 0..<12 {
            let status = String(describing: manager.records.first?.status)
            if seen.last != status { seen.append(status) }
            try await Task.sleep(for: .seconds(1))
        }
        print("LIVE DOWNLOAD STATUSES: \(seen)")
        print("LIVE DOWNLOAD QUALITY: \(String(describing: manager.records.first?.quality))")
        if let id = manager.records.first?.id { manager.remove(id) }
        try await Task.sleep(for: .seconds(1))
        #expect(seen.contains { $0.contains("converting") })
    }
}
