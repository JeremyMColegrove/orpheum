import Foundation
import MediaCore
import Testing
@testable import PlexKit

/// HDR, Dolby Vision, Atmos and marker data from real files on the test server.
@Suite struct MediaFormatFixtureTests {
    func detail(_ name: String) throws -> MediaItemDetail {
        let response = try JSONDecoder().decode(ContainerResponse<MetadataContainer>.self,
                                                from: PlexFixtures.data("server/detail-\(name).json"))
        let dto = try #require(response.MediaContainer.Metadata?.first?.value)
        return dto.detail(serverID: "machine-1")
    }

    func streams(_ detail: MediaItemDetail) -> [MediaStream] {
        detail.item.media.first?.parts.first?.streams ?? []
    }

    @Test func dolbyVisionProfile8WithHDR10PlusInMP4() throws {
        let detail = try detail("dv-p8-hdr10plus-mp4")
        let video = try #require(streams(detail).first { $0.kind == .video })
        #expect(video.dynamicRange == .dolbyVision(profile: 8))
        #expect(video.dolbyVision?.baseLayerCompatibility == 1)
        #expect(video.dolbyVision?.hasEnhancementLayer == false)
        #expect(video.hdr10Plus)
        #expect(video.codecTag == "hev1", "hev1 in MP4: AVPlayer can't take this; the selector must choose MPV")
        #expect(detail.item.media.first?.container == "mp4")
        let audio = streams(detail).filter { $0.kind == .audio }
        #expect(audio.first?.isAtmos == true)
        #expect(audio.dropFirst().first?.isAtmos == false)
    }

    @Test func dolbyVisionProfile5HasNoHDR10Fallback() throws {
        let video = try #require(streams(try detail("dv-p5-mkv")).first { $0.kind == .video })
        #expect(video.dynamicRange == .dolbyVision(profile: 5))
        #expect(video.dolbyVision?.baseLayerCompatibility == 0)
        #expect(video.colorTransfer == nil)
    }

    @Test func dolbyVisionProfile7WithTrueHDAtmos() throws {
        let detail = try detail("dv-p7-truehd-atmos")
        let video = try #require(streams(detail).first { $0.kind == .video })
        #expect(video.dynamicRange == .dolbyVision(profile: 7))
        #expect(video.dolbyVision?.hasEnhancementLayer == true)
        #expect(video.frameRate == 60)
        let truehd = try #require(streams(detail).first { $0.kind == .audio })
        #expect(truehd.codec == "truehd")
        #expect(truehd.isAtmos)
        #expect(detail.item.media.first?.isAtmos == true, "versions carry Atmos too, for filtering")
        #expect(detail.item.media.first?.dynamicRange == .dolbyVision(profile: 7))
        #expect(truehd.title?.isEmpty == false, "audio streams can carry a title (\"Surround 7.1\"; scrubbed in the fixture)")
        #expect(truehd.samplingRate == 48000)
    }

    @Test func plainHDR10() throws {
        let video = try #require(streams(try detail("hdr10")).first { $0.kind == .video })
        #expect(video.dynamicRange == .hdr10)
        #expect(video.dolbyVision == nil)
    }

    @Test func sdrWhenNoTransferFunction() throws {
        let json = #"{"MediaContainer":{"Metadata":[{"ratingKey":"1","type":"movie","Media":[{"id":1,"Part":[{"id":1,"key":"/k","Stream":[{"id":1,"streamType":1,"codec":"h264"},{"id":2,"streamType":2,"codec":"aac","profile":"lc"}]}]}]}]}}"#
        let response = try JSONDecoder().decode(ContainerResponse<MetadataContainer>.self, from: Data(json.utf8))
        let streams = streams(try #require(response.MediaContainer.Metadata?.first?.value).detail(serverID: "s"))
        #expect(streams.first?.dynamicRange == .sdr)
        #expect(streams.last?.isAtmos == false)
    }

    @Test func introAndCreditsMarkers() throws {
        let markers = try detail("episode-intro").markers
        let intro = try #require(markers.first { $0.kind == .intro })
        #expect(intro.start == 202.289)
        #expect(intro.end == 262.298)
        #expect(!intro.isFinal)
        #expect(markers.contains { $0.kind == .credits && $0.isFinal })
    }

    /// No named chapters exist on the test server; this pins the mapping from Plex's `tag`.
    @Test func chapterNameComesFromTag() throws {
        let json = #"{"MediaContainer":{"Metadata":[{"ratingKey":"1","type":"movie","Chapter":[{"index":1,"tag":"Opening","startTimeOffset":0,"endTimeOffset":700},{"index":2,"tag":"","startTimeOffset":700,"endTimeOffset":1400}]}]}}"#
        let response = try JSONDecoder().decode(ContainerResponse<MetadataContainer>.self, from: Data(json.utf8))
        let dto = try #require(response.MediaContainer.Metadata?.first?.value)
        #expect(dto.detail(serverID: "s").chapters.map(\.title) == ["Opening", nil])
    }
}

@Suite struct RemoteStreamingRefusalTests {
    @Test func forbiddenOverRemoteIsTheSubscriptionPaywall() {
        #expect(PlexServerAPI.playbackError(.http(status: 403), over: .remote) == .remoteStreamingNotAllowed)
        #expect(PlexServerAPI.playbackError(.http(status: 403), over: .relay) == .remoteStreamingNotAllowed)
    }

    @Test func forbiddenOnTheLANIsJustForbidden() {
        #expect(PlexServerAPI.playbackError(.http(status: 403), over: .local) == .http(status: 403))
        #expect(PlexServerAPI.playbackError(.unauthorized, over: .remote) == .unauthorized)
    }

    @Test func preflightAsksForOneByte() {
        let part = MediaPart(id: "1", key: "/library/parts/1/2/file.mkv")
        let request = PlexServerAPI.Endpoint.directPlayProbe(.stub(), part: part).urlRequest(client: PlexFixtures.client)
        #expect(request.url?.absoluteString == "https://pms.test:32400/library/parts/1/2/file.mkv")
        #expect(request.value(forHTTPHeaderField: "Range") == "bytes=0-0")
        #expect(request.value(forHTTPHeaderField: "X-Plex-Token") == "server-token")
    }

    @Test func preflightRefusalOverRemote() async {
        let server = StubServer { _ in .json(status: 403, body: Data()) }
        let connection = ServerConnection(server: .stub(), baseURL: server.baseURL, kind: .remote, latency: .zero)
        let api = PlexServerAPI(connection: connection, token: "t", client: PlexFixtures.client, session: server.session)
        await #expect(throws: MediaError.remoteStreamingNotAllowed) {
            try await api.playbackSource(for: MediaPart(id: "1", key: "/library/parts/1/2/file.mkv"))
        }
    }

    @Test func playbackSourceIsTheTokenisedFileURL() async throws {
        // A server that ignores Range and answers 200 with a body must still work (we read only the status).
        let server = StubServer { _ in .json(status: 200, body: Data(repeating: 0, count: 64 * 1024)) }
        let api = PlexServerAPI.stub(baseURL: server.baseURL, session: server.session)
        let source = try await api.playbackSource(for: MediaPart(id: "1", key: "/library/parts/1/2/file.mkv"))
        #expect(source.url.absoluteString == "\(server.baseURL.absoluteString)/library/parts/1/2/file.mkv?X-Plex-Token=server-token")
        #expect(source.headers.isEmpty)
        #expect(server.requests.first?.value(forHTTPHeaderField: "Range") == "bytes=0-0")
    }

    @Test func downloadSourceCarriesTheTokenInAHeaderOnly() async throws {
        let source = try await PlexServerAPI.stub().downloadSource(for: MediaPart(id: "1", key: "/library/parts/1/2/file.mkv"))
        #expect(source.url.absoluteString == "https://pms.test:32400/library/parts/1/2/file.mkv")
        #expect(source.headers["X-Plex-Token"] == "server-token")
        #expect(source.headers["X-Plex-Client-Identifier"] == PlexFixtures.client.clientIdentifier)
    }

    @Test func onlineExtrasAreNotDownloaded() async {
        await #expect(throws: MediaError.unsupported) {
            try await PlexServerAPI.stub().downloadSource(for: MediaPart(id: "1", key: "https://cdn.test/trailer.mp4"))
        }
    }
}
