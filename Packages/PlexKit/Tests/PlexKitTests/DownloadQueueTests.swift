import Foundation
import MediaCore
import Testing
@testable import PlexKit

/// The download queue's answers, shaped as PMS 1.43.6 sent them (`docs/plex-api-notes.md`, Downloads).
struct DownloadQueueTests {
    func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    @Test func readsTheQueueAndTheAddedItem() throws {
        let queue = try decode(ContainerResponse<DownloadQueueContainer>.self, """
        {"MediaContainer":{"size":1,"DownloadQueue":[{"id":2,"owner":1,"clientIdentifier":"x","itemCount":0,"status":"done"}]}}
        """)
        #expect(queue.MediaContainer.DownloadQueue?.first?.id == 2)
        let added = try decode(ContainerResponse<AddedQueueItemsContainer>.self, """
        {"MediaContainer":{"size":1,"AddedQueueItems":[{"key":"/library/metadata/10","id":8}]}}
        """)
        #expect(added.MediaContainer.AddedQueueItems?.first?.id == 8)
    }

    @Test func readsWhereAConversionIs() throws {
        func state(_ item: String) throws -> ConversionState? {
            try decode(ContainerResponse<DownloadQueueItemsContainer>.self, """
            {"MediaContainer":{"size":1,"DownloadQueueItem":[\(item)]}}
            """).MediaContainer.DownloadQueueItem?.compactValues().first?.state
        }
        #expect(try state("""
        {"id":8,"queueId":2,"key":"/library/metadata/10","status":"processing",
         "TranscodeSession":{"progress":43.5,"size":1000,"speed":3.2,"remaining":20}}
        """) == .converting(progress: 0.435))
        #expect(try state("""
        {"id":8,"queueId":2,"key":"/library/metadata/10","status":"available",
         "DecisionResult":{"generalDecisionCode":1001,"generalDecisionText":"Direct play not available; Conversion OK."}}
        """) == .ready)
        #expect(try state("""
        {"id":8,"queueId":2,"key":"/library/metadata/10","status":"error","error":"decisionError",
         "DecisionResult":{"generalDecisionCode":2004,"generalDecisionText":"Could not construct decision request"}}
        """) == .failed("Could not construct decision request"))
    }

    /// The decision's media, part and stream IDs are strings, unlike the library's numbers.
    @Test func readsTheConvertedFilesDescription() throws {
        let json = """
        {"MediaContainer":{"size":1,"Metadata":[{"ratingKey":"10","key":"/library/metadata/10","type":"track","title":"Song",
          "Media":[{"id":"6773","audioChannels":2,"audioCodec":"aac","bitrate":243,"container":"mp4","duration":42976,
            "Part":[{"id":"6773","bitrate":243,"container":"mp4","duration":42976,"decision":"transcode",
              "Stream":[{"id":"28171","streamType":2,"codec":"aac","channels":2,"bitrate":243,"decision":"transcode"}]}]}]}]}}
        """
        let version = try PlexServerAPI.convertedMedia(from: Data(json.utf8), fileKey: "/downloadQueue/2/item/8/media", fallbackID: "x")
        #expect(version.id == "6773")
        #expect(version.container == "mp4" && version.audioCodec == "aac" && version.bitrate == 243)
        #expect(version.parts.first?.streams.map(\.id) == ["28171"])
        #expect(version.parts.first?.key == "/downloadQueue/2/item/8/media")
        #expect(version.duration == 42.976)
    }

    /// A movie's decision carries the title's fields in other shapes than the library's
    /// (`UltraBlurColors` a list, `librarySectionID` a string): they mustn't stop its media being read.
    @Test func readsAMoviesConvertedDescription() throws {
        let json = """
        {"MediaContainer":{"size":1,"Metadata":[{"ratingKey":"20","key":"/library/metadata/20","type":"movie","title":"Film",
          "librarySectionID":"1","UltraBlurColors":[{"topLeft":"112233","topRight":"445566","bottomLeft":"778899","bottomRight":"aabbcc"}],
          "Media":[{"id":"9001","videoProfile":"high","audioChannels":2,"audioCodec":"aac","bitrate":3500,"container":"mp4",
            "duration":889093,"height":720,"width":1280,"videoCodec":"h264","videoFrameRate":"24p","videoResolution":"720",
            "Part":[{"id":"9001","bitrate":3500,"container":"mp4","duration":889093,"decision":"transcode",
              "Stream":[{"id":"1","streamType":1,"codec":"h264","bitrate":3300,"frameRate":24,"height":720,"width":1280,"decision":"transcode"},
                        {"id":"2","streamType":2,"codec":"aac","channels":2,"bitrate":192,"decision":"transcode"}]}]}]}]}}
        """
        let version = try PlexServerAPI.convertedMedia(from: Data(json.utf8), fileKey: "/downloadQueue/2/item/9/media", fallbackID: "x")
        #expect(version.container == "mp4" && version.videoCodec == "h264" && version.bitrate == 3500)
        #expect(version.parts.first?.streams.map(\.codec) == ["h264", "aac"])
    }

    @Test func asksForAWholeFileAtTheChosenQuality() {
        let item = ItemID(serverID: "s", key: "10")
        func query(_ quality: DownloadQuality) -> [String: String] {
            Dictionary(uniqueKeysWithValues: PlexServerAPI.conversionQuery(ConversionRequest(item: item, quality: quality))
                .map { ($0.name, $0.value ?? "") })
        }
        let video = query(.video(StreamQuality(maxBitrate: 4000, maxHeight: 720)))
        #expect(video["keys"] == "/library/metadata/10")
        #expect(video["protocol"] == "http")
        #expect(video["maxVideoBitrate"] == "4000" && video["videoResolution"] == "1280x720")
        #expect(video["X-Plex-Client-Profile-Extra"]?.contains("container=mp4&videoCodec=h264") == true)
        #expect(video["musicBitrate"] == nil)
        let music = query(.spaceSaver)
        #expect(music["musicBitrate"] == "256" && music["directStream"] == "0")
        #expect(music["X-Plex-Client-Profile-Extra"]?.contains("musicProfile") == true)
        #expect(music["maxVideoBitrate"] == nil)
    }

    @Test func aConversionIsAddressedByQueueAndItem() throws {
        let address = try PlexServerAPI.conversionAddress("2/8")
        #expect(address.queue == "2" && address.item == "8")
        #expect(throws: MediaError.notFound) { try PlexServerAPI.conversionAddress("8") }
    }
}
