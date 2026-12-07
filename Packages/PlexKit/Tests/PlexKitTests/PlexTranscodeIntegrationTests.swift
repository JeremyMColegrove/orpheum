import Foundation
import MediaCore
import Testing
@testable import PlexKit

/// Live checks of the transcode, Home-user and preview-thumbnail endpoints. Transcoding starts a temporary conversion on the server and
/// stops it; it writes no watch history. Home users is read-only.
@Suite(.tags(.integration), .serialized, .enabled(if: LiveSession.current != nil, "No Plex session"))
struct PlexTranscodeIntegrationTests {
    let session = LiveSession.current!

    /// `PLEX_TEST_TRANSCODE=1`; `PLEX_TEST_ITEM` picks the title (default Johnny English, 4100).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLEX_TEST_TRANSCODE"] == "1"))
    func transcodesStartsServesAndStops() async throws {
        let api = try await PlexServerIntegrationTests().backend()
        let key = ProcessInfo.processInfo.environment["PLEX_TEST_ITEM"] ?? "4100"
        let detail = try await api.item(ItemID(serverID: api.serverID, key: key))
        let audio = detail.item.media.first?.parts.first?.streams.first { $0.kind == .audio }
        let request = TranscodeRequest(item: detail.item.id, versionIndex: 0, quality: StreamQuality(maxBitrate: 4_000, maxHeight: 720),
                                       audioStreamID: audio?.id, subtitleStreamID: nil)
        let source = try await api.transcodedSource(request)
        defer { Task { await api.stopTranscode(source) } }
        let (playlist, response) = try await URLSession.shared.data(from: source.url)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let text = String(decoding: playlist, as: UTF8.self)
        #expect(text.hasPrefix("#EXTM3U"), "not a playlist: \(text.prefix(200))")
        // Follow a variant playlist if there is one, then fetch the first segment.
        var media = text
        var base = source.url
        if let variant = text.split(separator: "\n").first(where: { !$0.hasPrefix("#") && $0.contains(".m3u8") }),
           let url = URL(string: String(variant), relativeTo: source.url) {
            base = url
            media = String(decoding: try await URLSession.shared.data(from: url).0, as: UTF8.self)
        }
        let segment = try #require(media.split(separator: "\n").first { !$0.hasPrefix("#") && !$0.isEmpty }, "no segments")
        let segmentURL = try #require(URL(string: String(segment), relativeTo: base))
        let (bytes, segmentResponse) = try await URLSession.shared.data(from: segmentURL)
        #expect((segmentResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(bytes.count > 10_000)
        // The stop must succeed, or the conversion keeps running (and slows the next one).
        let stop = PlexServerAPI.Endpoint.request(api, "/video/:/transcode/universal/stop",
                                                  [URLQueryItem(name: "session", value: source.playSessionID)])
        do {
            _ = try await api.http.data(for: stop)
        } catch {
            Issue.record("stop failed: \(error)")
        }
        try await Task.sleep(for: .seconds(2))
        let sessions = String(decoding: try await api.http.data(for: PlexServerAPI.Endpoint.request(api, "/transcode/sessions")), as: UTF8.self)
        let ours = source.playSessionID.map { sessions.contains($0) } ?? false
        print("SESSIONS after stop: ours still listed = \(ours); total listed = \(sessions.components(separatedBy: "\"key\"").count - 1)")
        #expect(!ours, "the conversion is still running after stop")
    }

    @Test func listsHomeUsers() async throws {
        let api = PlexAccountAPI(client: session.client)
        let users = try await api.homeUsers(token: session.token)
        // An account without a Home answers with no users (or only itself): both fine.
        for user in users { #expect(!user.id.isEmpty && !user.name.isEmpty) }
    }

    @Test func partsSayWhetherThereArePreviewThumbnails() async throws {
        let api = try await PlexServerIntegrationTests().backend()
        let detail = try await api.item(ItemID(serverID: api.serverID, key: "4100"))
        let part = try #require(detail.item.media.first?.parts.first)
        if part.hasPreviewThumbnails {
            let thumbnails = try #require(try await api.previewThumbnails(for: part))
            #expect(thumbnails.frames.count > 10)
        }
    }
}
