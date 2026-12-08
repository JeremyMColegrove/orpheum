import Foundation
import LibraryStore
import MediaCore

extension LibraryModel {
    /// Gives the library its downloads (the app does, where downloads are supported).
    func attachDownloads(_ manager: DownloadManager) {
        downloads = manager
        manager.onFinishedChange = { [weak self] in self?.downloadsChanged() }
    }

    private func collectDownloadedIDs() -> Set<ItemID> {
        guard let downloads else { return [] }
        var ids = Set<ItemID>()
        for record in downloads.completed {
            ids.insert(record.itemID)
            if let parent = record.item.parentID { ids.insert(parent) }
            if let grandparent = record.item.grandparentID { ids.insert(grandparent) }
        }
        return ids
    }

    private func downloadsChanged() {
        let ids = collectDownloadedIDs()
        guard ids != downloadedIDs else { return }
        downloadedIDs = ids
        for model in browseModels.values { model.downloadedItems = ids }
    }

    /// Whether `item` can play now: something of it is downloaded, or its server isn't known to be
    /// unreachable (while it connects, it may still answer).
    public func canPlay(_ item: MediaItem) -> Bool {
        downloadedIDs.contains(item.id) || !isUnreachable(item.id.serverID)
    }

    /// The server's connection failed (offline, asleep, away).
    public func isUnreachable(_ serverID: String) -> Bool {
        guard let server = servers.first(where: { $0.id == serverID }) else { return false }
        if case .unavailable = server.status { return true }
        return false
    }

    /// The backend to play a title of `serverID` with: downloaded parts play from their files, and
    /// a downloaded title starts without waiting for its server. Otherwise the server's own backend.
    public func playbackBackend(for serverID: String) async throws -> any MediaServerBackend {
        let local = localCopies(serverID)
        guard !local.isEmpty else { return try await backend(for: serverID) }
        return LocalFirstBackend(serverID: serverID, local: local, connected: connectedBackend(for: serverID),
                                 remote: { [weak self] in
                                     guard let self else { throw MediaError.serverUnreachable }
                                     return try await self.backend(for: serverID)
                                 })
    }

    func localCopies(_ serverID: String) -> LocalCopies {
        guard let downloads else { return LocalCopies() }
        var copies = LocalCopies()
        for record in downloads.completed where record.itemID.serverID == serverID {
            guard let part = record.part, let file = downloads.localFile(forPart: part, serverID: serverID) else { continue }
            copies.details[record.itemID] = record.detail
            copies.subtitles.merge(downloads.subtitleFiles(of: record)) { kept, _ in kept }
            if record.item.type != .track, let quality = record.quality.streamQuality, let version = record.detail.item.media.first {
                copies.videos[record.itemID] = LocalCopy(quality: quality, version: version, file: file, originalPartID: part.id)
            }
            // An original is the server's file itself; music has no quality list.
            if record.quality.isOriginal || record.item.type == .track { copies.files[part.id] = file }
        }
        return copies
    }

    /// The quality `item` (a movie, episode or song) is downloaded at; nil when it isn't.
    public func downloadedQuality(of item: ItemID) -> DownloadQuality? {
        downloads?.records.last { $0.itemID == item && $0.status == .completed }?.quality
    }

    /// `item` is downloaded (a movie, episode or song).
    public func isDownloaded(_ item: ItemID) -> Bool {
        downloads?.localFile(for: item) != nil
    }

    /// Downloads `item`: a playable title itself, or every episode of a show or season, every song
    /// of an album or artist. Music follows the Space Saver setting; video takes the quality
    /// chosen for it (nil: the original).
    public func download(_ item: MediaItem, quality: DownloadQuality? = nil) async {
        guard let downloads else { return }
        let quality = quality ?? (Self.isMusic(item) ? settings.musicDownloads.downloadQuality : .original)
        do {
            downloads.download(try await downloadableItems(in: item), quality: quality)
        } catch {
            showAlert(UserMessage.alert(for: error, serverName: serverName(item.id.serverID))) { [weak self] in
                Task { await self?.download(item, quality: quality) }
            }
        }
    }

    static func isMusic(_ item: MediaItem) -> Bool {
        [.track, .album, .artist].contains(item.type)
    }

    /// The qualities a video can be downloaded at, with their likely sizes: the original, then the
    /// steps below its bitrate. A show or season (no single file) offers every step, sized per hour.
    public func downloadChoices(for item: MediaItem) -> [DownloadChoice] {
        let media = item.media.first
        let isSingle = item.type == .movie || item.type == .episode
        let duration = isSingle ? (item.duration ?? media?.duration ?? 0) : 3600
        return StreamQuality.choices(forFileBitrate: isSingle ? media?.bitrate : nil).map { step in
            let quality: DownloadQuality = step.isOriginal ? .original : .video(step)
            var size = quality.estimatedSize(duration: duration)
            if step.isOriginal, isSingle {
                let parts = media?.parts.compactMap(\.size) ?? []
                size = parts.isEmpty ? media?.bitrate.map { Int64(Double($0) * 125 * duration) } : parts.reduce(0, +)
            }
            return DownloadChoice(quality: quality, estimatedSize: size, perHour: !isSingle)
        }
    }

    /// Removes the downloads of `item` (or of everything in it).
    public func removeDownloads(of item: MediaItem) async {
        guard let downloads else { return }
        let leaves = (try? await downloadableItems(in: item)) ?? [item]
        downloads.remove(items: leaves.map(\.id) + [item.id])
    }

    /// The movies, episodes or songs `item` stands for, from the cache where it has them.
    func downloadableItems(in item: MediaItem) async throws -> [MediaItem] {
        switch item.type {
        case .movie, .episode, .track:
            return [item]
        case .album, .artist:
            return try await music.tracks(of: item)
        case .season:
            return try await childItems(of: item.id).filter { $0.type == .episode }
        case .show:
            var episodes: [MediaItem] = []
            for season in try await childItems(of: item.id) where season.type == .season {
                episodes += try await childItems(of: season.id).filter { $0.type == .episode }
            }
            return episodes
        default:
            return []
        }
    }

    private func childItems(of id: ItemID) async throws -> [MediaItem] {
        let cached = try await store.children(of: id)
        if !cached.isEmpty { return cached }
        return try await backend(for: id.serverID).children(of: id)
    }

    /// How much of `item` is downloaded: the title itself, or what was downloaded from a show,
    /// season, album or artist (the episodes and songs whose parent or grandparent it is).
    public func downloadSummary(for item: MediaItem) -> DownloadSummary {
        guard let downloads else { return DownloadSummary() }
        var summary = DownloadSummary()
        // The latest download of each title decides; a failure counts only while it is the latest,
        // so the page says it failed instead of looking as if nothing happened.
        var latest: [ItemID: DownloadRecord] = [:]
        for record in downloads.records where record.status != .removed {
            let leaf = record.item
            guard leaf.id == item.id || leaf.parentID == item.id || leaf.grandparentID == item.id else { continue }
            if record.status.isFailed, let live = latest[leaf.id], !live.status.isFailed { continue }
            latest[leaf.id] = record
        }
        for record in downloads.records where latest[record.itemID]?.id == record.id {
            if case let .failed(failure) = record.status {
                summary.failedIDs.append(record.id)
                summary.failure = failure
                continue
            }
            summary.total += 1
            summary.ids.append(record.id)
            switch record.status {
            case .completed:
                summary.completed += 1
                summary.fraction += 1
            case .paused:
                summary.paused += 1
                summary.fraction += record.fractionDownloaded ?? 0
            case let .converting(progress):
                summary.inProgress += 1
                summary.converting += 1
                summary.conversion += progress
            default:
                summary.inProgress += 1
                summary.fraction += Double(downloads.bytesKept(record)) / Double(max(1, record.bytesExpected ?? .max))
            }
        }
        if summary.total > 0 { summary.fraction /= Double(summary.total) }
        if summary.converting > 0 { summary.conversion /= Double(summary.converting) }
        return summary
    }
}

/// One way to download a video, for the quality dialog.
public struct DownloadChoice: Sendable, Equatable, Identifiable {
    public let quality: DownloadQuality
    /// Bytes, when they can be told; for a show or season, per hour.
    public let estimatedSize: Int64?
    public let perHour: Bool

    public var id: String {
        if case let .video(step) = quality { return step.id }
        return "original"
    }
}

/// The downloads of a title, or of the titles in a show, season, album or artist.
public struct DownloadSummary: Sendable, Equatable {
    public var total = 0
    public var completed = 0
    public var inProgress = 0
    public var paused = 0
    /// Being converted by the server, before they download.
    public var converting = 0
    /// 0…1 over the conversions.
    public var conversion = 0.0
    /// 0…1 over all of them.
    public var fraction = 0.0
    /// The downloads, for pausing or resuming them together.
    public var ids: [String] = []
    /// Downloads that failed and weren't started again, for trying them again.
    public var failedIDs: [String] = []
    /// Why the last of them failed.
    public var failure: DownloadFailure?

    public var isEmpty: Bool { total == 0 }
    /// Nothing under way or kept, but a download failed.
    public var hasOnlyFailures: Bool { total == 0 && !failedIDs.isEmpty }
    public var isComplete: Bool { total > 0 && completed == total }
    public var isPaused: Bool { paused > 0 && inProgress == 0 }
    /// Everything under way is still being converted: the first of the two stages.
    public var isConverting: Bool { converting > 0 && converting == inProgress }
}
