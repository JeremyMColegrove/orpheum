import Foundation
import MediaCore
import Testing

/// The steps a title plays at: a downloaded copy is one of them, the lowest offered.
@Suite struct PlayChoicesTests {
    static let file = 120_000   // a 120 Mbps original
    static let q20 = StreamQuality(maxBitrate: 20_000, maxHeight: 1080)
    static let q12 = StreamQuality(maxBitrate: 12_000, maxHeight: 1080)
    static let q8 = StreamQuality(maxBitrate: 8_000, maxHeight: 1080)
    static let q4 = StreamQuality(maxBitrate: 4_000, maxHeight: 720)

    func choices(downloaded: StreamQuality?, canStream: Bool = true, converts: Bool = true) -> [StreamQuality] {
        StreamQuality.playChoices(fileBitrate: Self.file, serverConverts: converts, canStream: canStream, downloaded: downloaded)
    }

    @Test func withoutADownloadTheServersSteps() {
        #expect(choices(downloaded: nil) == StreamQuality.choices(forFileBitrate: Self.file))
        #expect(choices(downloaded: nil, converts: false) == [.original])
    }

    @Test func aDownloadedOriginalIsTheOnlyStep() {
        #expect(choices(downloaded: .original) == [.original])
        #expect(choices(downloaded: .original, canStream: false) == [.original])
    }

    @Test func nothingBelowTheDownloadedStepIsOffered() {
        #expect(choices(downloaded: Self.q20) == [.original, Self.q20])
        #expect(choices(downloaded: Self.q4) == [.original, Self.q20, Self.q12, Self.q8, Self.q4])
    }

    @Test func withoutTheServerOnlyTheDownload() {
        #expect(choices(downloaded: Self.q4, canStream: false) == [Self.q4])
    }

    @Test func aServerThatDoesntConvertStillOffersItsOriginal() {
        #expect(choices(downloaded: Self.q4, converts: false) == [.original, Self.q4])
    }
}
