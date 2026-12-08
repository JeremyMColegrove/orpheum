import Foundation
import MediaCore
import Testing
@testable import AppCore

/// A downloaded video is a quality step the session chooses, not a replacement of the original.
@Suite struct LocalFirstBackendTests {
    let server = FakeLibraryServer(id: "s1", movies: ["Alien"])
    var alien: MediaItem { server.state.withLock { $0.items["1"]![0] } }
    static let hd = StreamQuality(maxBitrate: 4000, maxHeight: 720)
    static let file = URL(fileURLWithPath: "/tmp/alien.mp4")

    /// Alien downloaded at 4 Mbps: its saved details describe the converted file.
    var copies: LocalCopies {
        var converted = MediaVersion(id: "converted")
        converted.container = "mp4"
        converted.bitrate = 3500
        converted.parts = [MediaPart(id: "p1", key: "/parts/1")]
        var saved = MediaItemDetail(item: alien)
        saved.item.media = [converted]
        var copies = LocalCopies()
        copies.details[alien.id] = saved
        copies.videos[alien.id] = LocalCopy(quality: Self.hd, version: converted, file: Self.file, originalPartID: "p1")
        return copies
    }

    func backend(connected: Bool) -> LocalFirstBackend {
        let server = server
        return LocalFirstBackend(serverID: "s1", local: copies, connected: connected ? server : nil,
                                 remote: { if connected { return server } else { throw MediaError.serverUnreachable } })
    }

    @Test func connectedTheTitleIsTheServersAndTheCopyAStep() async throws {
        let backend = backend(connected: true)
        #expect(backend.canStream)
        let detail = try await backend.item(alien.id)
        #expect(detail.item.media.first?.id == "m1", "the original, not the converted copy")
        #expect(backend.localCopy(of: alien.id)?.quality == Self.hd)
        // The original part streams from the server: the copy is played only as its own step.
        let source = try await backend.playbackSource(for: try #require(detail.item.media.first?.parts.first))
        #expect(source.url.host == "s1.test")
    }

    @Test func withoutTheServerTheSavedCopy() async throws {
        let backend = backend(connected: false)
        #expect(!backend.canStream)
        let detail = try await backend.item(alien.id)
        #expect(detail.item.media.first?.id == "converted")
        #expect(backend.localCopy(of: alien.id)?.file == Self.file)
    }
}
