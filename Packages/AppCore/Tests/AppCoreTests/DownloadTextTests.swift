import Foundation
import LibraryStore
import MediaCore
import Testing
@testable import AppCore

@Suite struct DownloadTextTests {
    func record(_ item: MediaItem, _ status: DownloadStatus, expected: Int64? = 2_000_000_000) -> DownloadRecord {
        DownloadRecord(detail: MediaItemDetail(item: item), status: status, bytesWritten: 500_000_000, bytesExpected: expected,
                       createdAt: Date(timeIntervalSince1970: 0))
    }

    let movie = MediaItem(id: ItemID(serverID: "s", key: "1"), type: .movie, title: "Alien")

    @Test func titlesSayWhatTheTitleIs() {
        var episode = MediaItem(id: ItemID(serverID: "s", key: "2"), type: .episode, title: "Pilot")
        episode.grandparentTitle = "Lost"
        episode.parentIndex = 1
        episode.index = 2
        #expect(DownloadText.title(record(episode, .queued)).hasPrefix("Lost · "))
        #expect(DownloadText.title(record(episode, .queued)).hasSuffix("Pilot"))
        var song = MediaItem(id: ItemID(serverID: "s", key: "3"), type: .track, title: "Song")
        song.grandparentTitle = "Artist"
        #expect(DownloadText.title(record(song, .queued)) == "Song · Artist")
        #expect(DownloadText.title(record(movie, .queued)) == "Alien")
    }

    @Test func progressReadsAsPercentAndSizes() {
        let text = DownloadText.status(record(movie, .downloading), bytesKept: 1_000_000_000)
        #expect(text.hasPrefix("Downloading 50% · "))
        #expect(DownloadText.status(record(movie, .downloading, expected: nil), bytesKept: 1_000_000_000).hasPrefix("Downloading · "))
        #expect(DownloadText.status(record(movie, .converting(progress: 0.437)), bytesKept: 0) == "Converting 43%")
        #expect(DownloadText.status(record(movie, .paused), bytesKept: 0) == "Paused at 25%")
    }

    @Test func waitingSaysWhatItWaitsFor() {
        #expect(DownloadText.status(record(movie, .waiting(.wifi)), bytesKept: 0) == "Waiting for Wi-Fi")
        #expect(DownloadText.status(record(movie, .waiting(.network)), bytesKept: 0) == "Waiting for a network connection")
        #expect(DownloadText.status(record(movie, .failed(DownloadFailure(code: "DL-404", message: "Gone."))), bytesKept: 0) == "Gone.")
    }

    @Test func percentStaysInRange() {
        #expect(DownloadText.percent(1.7) == "100%")
        #expect(DownloadText.percent(-1) == "0%")
        #expect(DownloadText.percent(0.999) == "99%")
    }

    @Test func qualityChoicesNameTheStepAndItsSize() {
        #expect(DownloadText.choice(DownloadChoice(quality: .original, estimatedSize: 4_200_000_000, perHour: false)) == "Original · 4.2 GB")
        let step = DownloadQuality.video(StreamQuality(maxBitrate: 8000, maxHeight: 1080))
        #expect(DownloadText.choice(DownloadChoice(quality: step, estimatedSize: 3_600_000_000, perHour: true))
                == "8 Mbps · 1080p · about 3.6 GB per hour")
        #expect(DownloadText.choice(DownloadChoice(quality: step, estimatedSize: nil, perHour: false)) == "8 Mbps · 1080p")
    }

    @Test func aDownloadButtonShowsTheConversionFirst() {
        var summary = DownloadSummary(total: 2, inProgress: 2, converting: 2, conversion: 0.4)
        #expect(DownloadText.summary(summary) == "Converting 40%")
        summary.converting = 1
        summary.fraction = 0.25
        #expect(DownloadText.summary(summary) == "Downloading 25%")
        #expect(DownloadText.summary(DownloadSummary(total: 1, completed: 1)) == "Downloaded")
    }

    @Test func aNarrowDownloadButtonShowsOnlyThePercentage() {
        var summary = DownloadSummary(total: 2, inProgress: 2, converting: 2, conversion: 0.4)
        #expect(DownloadText.shortSummary(summary) == "40%")
        summary.converting = 1
        summary.fraction = 0.25
        #expect(DownloadText.shortSummary(summary) == "25%")
        #expect(DownloadText.shortSummary(DownloadSummary(total: 1, completed: 1)) == nil)
        #expect(DownloadText.shortSummary(DownloadSummary(total: 1, paused: 1)) == nil)
        #expect(DownloadText.shortSummary(DownloadSummary(failedIDs: ["a"])) == nil)
    }
}
