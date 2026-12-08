import Foundation
import MediaCore

/// One title kept, or being kept, on this device: what it is, where it got to, and where its file is.
/// Rows outlive the file: a removed or failed download stays as history until cleared.
public struct DownloadRecord: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    /// The title as it was when the download was asked for; what the player opens offline.
    public var detail: MediaItemDetail
    /// The part being kept (`MediaPart.id`): the first part of the chosen version. Nil until the
    /// title's full details have been read (a download asked for from a listing).
    public var partID: String?
    /// Asked for; becomes `.original` once the title turns out not to need a conversion.
    public var quality: DownloadQuality
    /// The server's conversion (`MediaServerBackend.startConversion`), while one is wanted.
    public var conversionID: String?
    public var status: DownloadStatus
    /// Bytes safely in the partial file (or the whole file, once complete).
    public var bytesWritten: Int64
    /// The file's length, once the server said; nil before.
    public var bytesExpected: Int64?
    /// The finished file's name inside the downloads folder; nil until complete.
    public var fileName: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var completedAt: Date?
    /// Failed attempts since the last progress, for the back-off.
    public var attempts: Int

    public init(id: String = UUID().uuidString, detail: MediaItemDetail, partID: String? = nil, quality: DownloadQuality = .original,
                conversionID: String? = nil, status: DownloadStatus = .queued, bytesWritten: Int64 = 0, bytesExpected: Int64? = nil, fileName: String? = nil,
                createdAt: Date, updatedAt: Date? = nil, completedAt: Date? = nil, attempts: Int = 0) {
        self.id = id
        self.detail = detail
        self.partID = partID
        self.quality = quality
        self.conversionID = conversionID
        self.status = status
        self.bytesWritten = bytesWritten
        self.bytesExpected = bytesExpected
        self.fileName = fileName
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.completedAt = completedAt
        self.attempts = attempts
    }

    public var item: MediaItem { detail.item }
    public var itemID: ItemID { detail.item.id }

    /// The part being kept, from the saved detail.
    public var part: MediaPart? {
        guard let partID else { return nil }
        return detail.item.media.lazy.flatMap(\.parts).first { $0.id == partID }
    }

    /// 0…1 of the bytes, when the length is known.
    public var fractionDownloaded: Double? {
        guard let bytesExpected, bytesExpected > 0 else { return nil }
        return min(1, Double(bytesWritten) / Double(bytesExpected))
    }
}

/// Where a download is. `queued`, `converting`, `downloading` and `waiting` are in progress (the
/// manager moves them on by itself); `paused` waits for the user; the rest are history.
public enum DownloadStatus: Sendable, Equatable, Codable {
    case queued
    /// The server is converting the file (0…1).
    case converting(progress: Double)
    case downloading
    /// Held until something outside changes; resumes by itself.
    case waiting(DownloadWaitReason)
    case paused
    case completed
    case failed(DownloadFailure)
    /// Deleted by the user; kept as history.
    case removed

    public var isActive: Bool {
        switch self {
        case .queued, .converting, .downloading, .waiting, .paused: true
        case .completed, .failed, .removed: false
        }
    }

    /// The column queries filter on.
    var kind: String {
        switch self {
        case .queued: "queued"
        case .converting: "converting"
        case .downloading: "downloading"
        case .waiting: "waiting"
        case .paused: "paused"
        case .completed: "completed"
        case .failed: "failed"
        case .removed: "removed"
        }
    }
}

public enum DownloadWaitReason: String, Sendable, Equatable, Codable {
    /// No network at all.
    case network
    /// Only cellular, and downloads over cellular are off.
    case wifi
    /// Not enough free space on the device.
    case storage
    /// The item's server isn't reachable (offline, asleep).
    case server
    /// A back-off after a failed attempt.
    case retry
}

/// Why a download stopped for good (until the user retries).
public struct DownloadFailure: Sendable, Equatable, Codable {
    /// Short and stable, shown under the message (`docs/diagnostics.md`).
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}
