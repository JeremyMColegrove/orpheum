import Foundation
import LibraryStore
import MediaCore

/// How downloads read in the Downloads list and on download buttons.
public enum DownloadText {
    /// The title as a row shows it: a movie's title, "Show · S1 E2 · Title", "Song · Artist".
    public static func title(_ record: DownloadRecord) -> String {
        let item = record.item
        switch item.type {
        case .episode:
            return [item.grandparentTitle, ItemText.episodeLabel(item, includeTitle: true)].compactMap(\.self)
                .filter { !$0.isEmpty }.joined(separator: " · ")
        case .track:
            return [item.title, item.grandparentTitle].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · ")
        default:
            return item.title
        }
    }

    /// Where the download is: "Downloading 61% · 1.2 of 2 GB", "Waiting for Wi-Fi", "Downloaded · 2 GB".
    public static func status(_ record: DownloadRecord, bytesKept: Int64) -> String {
        switch record.status {
        case .queued:
            return "Waiting to download"
        case let .converting(progress):
            return "Converting \(percent(progress))"
        case .downloading:
            guard let expected = record.bytesExpected, expected > 0 else { return "Downloading · \(size(bytesKept))" }
            let fraction = min(1, Double(bytesKept) / Double(expected))
            return "Downloading \(percent(fraction)) · \(size(bytesKept)) of \(size(expected))"
        case let .waiting(reason):
            return waiting(reason)
        case .paused:
            return record.fractionDownloaded.map { "Paused at \(percent($0))" } ?? "Paused"
        case .completed:
            return ["Downloaded", record.bytesExpected.map(size)].compactMap(\.self).joined(separator: " · ")
        case let .failed(failure):
            return failure.message
        case .removed:
            return "Removed"
        }
    }

    /// A choice in the quality dialog: "Original · 4.2 GB", "8 Mbps · 1080p · about 2.1 GB",
    /// "4 Mbps · 720p · about 1.8 GB per hour".
    public static func choice(_ choice: DownloadChoice) -> String {
        let name: String
        switch choice.quality {
        case let .video(step): name = PlayerModel.qualityTitle(step)
        case .original: name = "Original"
        case let .audio(bitrate): name = "\(bitrate) kbps"
        }
        guard let bytes = choice.estimatedSize else { return name }
        let approximate = choice.quality.isOriginal && !choice.perHour ? "" : "about "
        return "\(name) · \(approximate)\(size(bytes))\(choice.perHour ? " per hour" : "")"
    }

    /// What a title page's Download button says once something is under way.
    public static func summary(_ summary: DownloadSummary) -> String {
        if summary.hasOnlyFailures { return "Download Failed" }
        if summary.isComplete { return "Downloaded" }
        if summary.isPaused { return "Paused" }
        if summary.isConverting { return "Converting \(percent(summary.conversion))" }
        return "Downloading \(percent(summary.fraction))"
    }

    /// The button's text where the row is narrow (iPhone): the percentage while converting or
    /// downloading, else nothing (the icon says Downloaded, Paused or Failed).
    public static func shortSummary(_ summary: DownloadSummary) -> String? {
        if summary.hasOnlyFailures || summary.isComplete || summary.isPaused { return nil }
        return percent(summary.isConverting ? summary.conversion : summary.fraction)
    }

    public static func waiting(_ reason: DownloadWaitReason) -> String {
        switch reason {
        case .network: "Waiting for a network connection"
        case .wifi: "Waiting for Wi-Fi"
        case .storage: "Waiting for free space"
        case .server: "Waiting for the server"
        case .retry: "Trying again shortly"
        }
    }

    /// 0…1 as "43%".
    public static func percent(_ fraction: Double) -> String {
        "\(Int((min(1, max(0, fraction)) * 100).rounded(.down)))%"
    }

    /// Bytes as the system writes file sizes ("1.2 GB").
    public static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
