import Foundation
import MediaCore
import Testing
@testable import PlexKit

@Suite struct TranscodeRequestTests {
    func query(_ request: TranscodeRequest, local: Bool = false) -> [String: String] {
        Dictionary(uniqueKeysWithValues: PlexServerAPI.transcodeQuery(request, session: "S", client: PlexFixtures.client, local: local)
            .map { ($0.name, $0.value ?? "") })
    }

    @Test func serverRootSaysWhetherItConverts() throws {
        func decode(_ json: String) throws -> Bool? {
            try JSONDecoder().decode(ContainerResponse<ServerRootDTO>.self, from: Data(json.utf8)).MediaContainer.transcoderVideo?.value
        }
        #expect(try decode(#"{"MediaContainer":{"transcoderVideo":true}}"#) == true)
        #expect(try decode(#"{"MediaContainer":{"transcoderVideo":false}}"#) == false)
        #expect(try decode(#"{"MediaContainer":{"transcoderVideo":0}}"#) == false)
        #expect(try decode(#"{"MediaContainer":{}}"#) == nil, "not said: unknown")
    }

    @Test func eightMegabits1080p() {
        let request = TranscodeRequest(item: ItemID(serverID: "m", key: "3688"), versionIndex: 1,
                                       quality: StreamQuality(maxBitrate: 8_000, maxHeight: 1080), audioStreamID: "77", subtitleStreamID: nil)
        let q = query(request)
        #expect(q["path"] == "/library/metadata/3688")
        #expect(q["mediaIndex"] == "1")
        #expect(q["maxVideoBitrate"] == "8000")
        #expect(q["videoResolution"] == "1920x1080")
        #expect(q["protocol"] == "hls")
        #expect(q["audioStreamID"] == "77")
        #expect(q["subtitles"] == "none")
        #expect(q["subtitleStreamID"] == nil)
        #expect(q["location"] == "wan")
        #expect(q["offset"] == nil, "from the start")
        #expect(q["session"] == "S" && q["X-Plex-Session-Identifier"] == "S")
        #expect(q["X-Plex-Client-Identifier"] == "test-client-id")
        #expect(q["X-Plex-Client-Profile-Name"] == "Generic", "the server refuses with 400 without a known profile")
    }

    @Test func selectedSubtitleIsBurnedIn() {
        let request = TranscodeRequest(item: ItemID(serverID: "m", key: "1"), versionIndex: 0,
                                       quality: StreamQuality(maxBitrate: 2_000, maxHeight: 720), audioStreamID: nil, subtitleStreamID: "9",
                                       offset: 612.8)
        let q = query(request, local: true)
        #expect(q["offset"] == "612", "rounded down, so the position is inside what's converted")
        #expect(q["subtitles"] == "burn")
        #expect(q["subtitleStreamID"] == "9")
        #expect(q["videoResolution"] == "1280x720")
        #expect(q["location"] == "lan")
    }

    @Test func ladderChoicesStayBelowTheFile() {
        #expect(StreamQuality.choices(forFileBitrate: 10_000).compactMap(\.maxBitrate) == [8_000, 4_000, 2_000, 1_000])
        #expect(StreamQuality.choices(forFileBitrate: 10_000).first == .original)
        #expect(StreamQuality.choices(forFileBitrate: nil).count == StreamQuality.ladder.count)
    }

    @Test func theChosenStreamsAreSelectedOnThePartFirst() throws {
        let request = TranscodeRequest(item: ItemID(serverID: "m", key: "1"), versionIndex: 0, partID: "55",
                                       quality: StreamQuality(maxBitrate: 2_000, maxHeight: 720), audioStreamID: "77", subtitleStreamID: "9")
        let items = try #require(PlexServerAPI.streamSelectionQuery(request))
        let q = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        #expect(q == ["audioStreamID": "77", "subtitleStreamID": "9", "allParts": "1"])
        let none = TranscodeRequest(item: ItemID(serverID: "m", key: "1"), versionIndex: 0, partID: "55",
                                    quality: StreamQuality(maxBitrate: 2_000, maxHeight: 720), audioStreamID: nil, subtitleStreamID: nil)
        #expect(PlexServerAPI.streamSelectionQuery(none) == nil, "nothing to select: the part is left alone")
    }

    @Test func audioIsConvertedToDolbyDigitalPlusOnly() {
        // Plex picks AAC whenever it is listed, whatever the order (verified).
        #expect(PlexServerAPI.profileExtra.contains("audioCodec=eac3)"))
        #expect(!PlexServerAPI.profileExtra.contains("aac"))
    }

    @Test func aPlusInTheQueryIsSentEncoded() throws {
        let url = URL(string: "https://plex.test")!.plexURL(path: "/x", query: [URLQueryItem(name: "e", value: "a(b=1)+c(d=2)")])
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(query.contains("%2B") && !query.contains("+"))
        #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "a(b=1)+c(d=2)")
    }

    @Test func theDecisionsAudioIsReadForTheLog() {
        let json = #"{"MediaContainer":{"Metadata":[{"Media":[{"Part":[{"Stream":[{"streamType":1,"codec":"h264"},{"streamType":2,"id":77,"codec":"eac3","channels":6,"decision":"copy"}]}]}]}]}}"#
        #expect(PlexServerAPI.decidedAudio(in: Data(json.utf8)) == "stream 77 eac3 6ch copy")
    }
}
