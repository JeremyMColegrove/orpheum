import Foundation
import MediaCore
import Testing
@testable import PlexKit

/// A live conversion through the download queue, end to end: a short lossless song to Space Saver,
/// read back, a piece of its file fetched, then deleted from the server. Writes no watch history.
/// Live only: `FakePlexServer` doesn't convert. Offline, `DownloadQueueTests` covers the requests and states.
@Suite(.tags(.integration), .serialized, .enabled(if: LiveSession.current != nil, "Live: set PLEX_TEST_TRANSCODE=1 with the Debug Mac app signed in"))
struct PlexDownloadQueueIntegrationTests {
    /// `PLEX_TEST_TRANSCODE=1`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLEX_TEST_TRANSCODE"] == "1"))
    func convertsASongServesItAndDeletesIt() async throws {
        let api = try await PlexTestAccount.make(.live).backend()
        let music = try #require(try await api.libraries().first { $0.type == .artist }, "no music library")
        var song: MediaItem?
        for try await page in api.pages(in: music, type: .track, filters: []) {
            song = page.filter { ["flac", "alac"].contains($0.media.first?.audioCodec ?? "") }
                .min { ($0.duration ?? .infinity) < ($1.duration ?? .infinity) }
            if song != nil { break }
        }
        let item = try #require(song, "no lossless song")

        let id = try await api.startConversion(ConversionRequest(item: item.id, quality: .spaceSaver))
        var removed = false
        defer { if !removed { Task { await api.removeConversion(id) } } }
        var state = try await api.conversionState(id)
        for _ in 0..<120 where state != .ready {
            if case .failed = state { break }
            try await Task.sleep(for: .seconds(1))
            state = try await api.conversionState(id)
        }
        #expect(state == .ready)

        let media = try await api.convertedMedia(id)
        #expect(media.container == "mp4")
        #expect(media.audioCodec == "aac")
        #expect((media.bitrate ?? 0) > 200 && (media.bitrate ?? 0) < 300)
        #expect(media.parts.first?.streams.contains { $0.kind == .audio && $0.codec == "aac" } == true)

        let source = try await api.convertedSource(id)
        #expect(source.url.query?.contains("X-Plex-Token") != true, "the credential belongs in headers")
        var request = URLRequest(url: source.url)
        for (name, value) in source.headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        let (bytes, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 206)
        #expect(bytes.count == 1024)

        await api.removeConversion(id)
        removed = true
        await #expect(throws: MediaError.notFound) { try await api.conversionState(id) }
    }

    /// `PLEX_TEST_TRANSCODE=1`; `PLEX_TEST_ITEM` picks the title (default: a movie above 6 Mbps). Starts a video
    /// conversion, follows it for a while, then deletes it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLEX_TEST_TRANSCODE"] == "1"))
    func convertsAVideo() async throws {
        let api = try await PlexTestAccount.make(.live).backend()
        let item: ItemID
        if let key = ProcessInfo.processInfo.environment["PLEX_TEST_ITEM"] {
            item = ItemID(serverID: api.serverID, key: key)
        } else {
            let movies = try #require(try await api.libraries().first { $0.type == .movie }, "no movie library")
            var first: MediaItem?
            for try await page in api.pages(in: movies, type: .movie, filters: []) {
                first = page.first { ($0.media.first?.bitrate ?? 0) > 6000 }
                if first != nil { break }
            }
            item = try #require(first, "no movie above 6 Mbps").id
        }
        let id = try await api.startConversion(ConversionRequest(item: item, quality: .video(StreamQuality(maxBitrate: 4000, maxHeight: 720))))
        defer { Task { await api.removeConversion(id) } }
        var states: [ConversionState] = []
        for _ in 0..<8 {
            let state = try await api.conversionState(id)
            states.append(state)
            if case .failed = state { break }
            try await Task.sleep(for: .seconds(1))
        }
        print("VIDEO CONVERSION STATES: \(states)")
        #expect(states.allSatisfy { if case .failed = $0 { false } else { true } })
        #expect(states.contains { if case let .converting(progress) = $0 { progress > 0 } else { $0 == .ready } })
        await api.removeConversion(id)
    }
}
