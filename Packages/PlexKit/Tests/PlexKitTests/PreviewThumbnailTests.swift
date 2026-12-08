import Foundation
import MediaCore
import PlexKitTestSupport
import Testing
@testable import PlexKit

@Suite struct PreviewThumbnailTests {
    static let images = (0..<5).map { Data("jpeg-\($0)".utf8) }

    @Test func parsesTimesAndPictures() throws {
        let thumbnails = try BIFParser.parse(BIFParser.make(images: Self.images, intervalMilliseconds: 2000))
        #expect(thumbnails.frames.map(\.time) == [0, 2, 4, 6, 8])
        #expect(thumbnails.imageData(at: 3) == Data("jpeg-3".utf8))
        #expect(thumbnails.imageData(at: 5) == nil)
    }

    @Test func zeroMultiplierMeansOneSecond() throws {
        let thumbnails = try BIFParser.parse(BIFParser.make(images: Self.images, intervalMilliseconds: 0))
        #expect(thumbnails.frames.last?.time == 4)
    }

    @Test(arguments: [(-1.0, 0), (0, 0), (3.9, 1), (4, 2), (100, 4)])
    func frameAtTime(time: TimeInterval, expected: Int) throws {
        let thumbnails = try BIFParser.parse(BIFParser.make(images: Self.images, intervalMilliseconds: 2000))
        #expect(thumbnails.frameIndex(at: time) == expected)
    }

    @Test func rejectsOtherDataAndTruncation() throws {
        #expect(throws: BIFParser.ParseError.notBIF) { try BIFParser.parse(Data("<html>".utf8)) }
        let bif = BIFParser.make(images: Self.images)
        #expect(throws: BIFParser.ParseError.badIndex) { try BIFParser.parse(bif.prefix(bif.count - 3)) }
        #expect(throws: BIFParser.ParseError.truncated) { try BIFParser.parse(bif.prefix(70)) }
    }

    @Test func request() {
        let request = PlexServerAPI.Endpoint.previewIndex(PlexServerAPI.stub(), partID: "4242")
        #expect(request.urlRequest(client: PlexFixtures.client).url?.absoluteString == "https://pms.test:32400/library/parts/4242/indexes/sd")
    }

    @Test(arguments: [("sd", true), ("sd,hd", true), ("", false), (nil, false)] as [(String?, Bool)])
    func indexesFlag(value: String?, expected: Bool) throws {
        var json: [String: Any] = ["id": 1, "key": "/library/parts/1/file.mkv"]
        json["indexes"] = value
        let dto = try JSONDecoder().decode(PartDTO.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(dto.part.hasPreviewThumbnails == expected)
    }

    @Test func noRequestWithoutThumbnails() async throws {
        let part = MediaPart(id: "1", key: "/library/parts/1/file.mkv")
        #expect(try await PlexServerAPI.stub().previewThumbnails(for: part) == nil)
    }
}

/// Preview thumbnails through the server: `FakePlexServer` every run; the real server too with
/// PLEX_TEST_LIVE=1 and PLEX_PREVIEW_ITEM=<ratingKey of a file with preview thumbnails>. Read-only.
@Suite(.tags(.integration))
struct PreviewThumbnailIntegrationTests {
    @Test func downloadsAndParsesFromTheFake() async throws {
        var library = try FakePlexLibrary.recorded()
        let part: [String: Any] = ["id": 77, "key": "/library/parts/77/1/file.mkv", "indexes": "sd"]
        library.add(["ratingKey": "7777", "key": "/library/metadata/7777", "type": "movie", "title": "With Previews",
                     "Media": [["id": 7, "videoCodec": "h264", "Part": [part]]]], section: "2")
        let fake = try FakePlexServer(library: library)
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        fake.setPreviewIndex(BIFParser.make(images: Array(repeating: jpeg, count: 12), intervalMilliseconds: 2000), partID: "77")
        let account = PlexTestAccount(token: fake.accountToken, client: PlexFixtures.client, session: fake.session, serverURL: nil, fake: fake)
        try await check(try await account.backend(), key: "7777")
    }

    @Test(.enabled(if: LiveSession.current != nil && ProcessInfo.processInfo.environment["PLEX_PREVIEW_ITEM"] != nil,
                   "Set PLEX_TEST_LIVE=1 and PLEX_PREVIEW_ITEM to a ratingKey whose file has preview thumbnails"))
    func downloadsAndParsesFromTheServer() async throws {
        let key = try #require(ProcessInfo.processInfo.environment["PLEX_PREVIEW_ITEM"])
        try await check(try await PlexTestAccount.make(.live).backend(), key: key)
    }

    func check(_ api: PlexServerAPI, key: String) async throws {
        let detail = try await api.item(ItemID(serverID: api.serverID, key: key))
        let part = try #require(detail.item.media.first?.parts.first)
        #expect(part.hasPreviewThumbnails, "the server reports no preview thumbnails for \(key)")
        let thumbnails = try #require(try await api.previewThumbnails(for: part))
        #expect(thumbnails.frames.count > 10)
        let first = try #require(thumbnails.imageData(at: 0))
        #expect(first.starts(with: [0xFF, 0xD8]), "a JPEG")
    }
}
