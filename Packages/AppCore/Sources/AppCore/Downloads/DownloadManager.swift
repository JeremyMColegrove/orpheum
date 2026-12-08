import Foundation
import LibraryStore
import MediaCore
import Observation
import os

/// Keeps titles on this device: the list (`DownloadStore`), the files (`DownloadFiles`) and the
/// transfers (`DownloadTransport`), moved on by one scheduler (`pump`).
///
/// A file comes down in pieces (`Policy.pieceSize`), each a `Range` request from the bytes kept so
/// far, appended to a partial file. A lost connection, a relaunch or a crash costs at most the
/// piece in flight (less when the system kept resume data). Failures are sorted: no network or
/// Wi-Fi only waits for the network; a server that doesn't answer and server errors retry with a
/// growing pause; a title that's gone fails for good (the user can retry).
@MainActor
@Observable
public final class DownloadManager {
    public struct Policy: Sendable {
        /// Bytes per request. Bounds what a dropped connection costs.
        var pieceSize: Int64 = 128 << 20
        var maxVideoTransfers = 2
        var maxAudioTransfers = 4
        /// Space left free on the device after a download.
        var storageMargin: Int64 = 1 << 30
        /// The first retry's pause; it doubles each time, up to `maxRetryDelay`.
        var retryDelay: TimeInterval = 2
        var maxRetryDelay: TimeInterval = 300
        /// Failed attempts in a row before a download stops for good.
        var maxAttempts = 10
        /// How often a conversion's progress is read (seconds).
        var conversionPollInterval: TimeInterval = 2

        public init() {}
    }

    /// Every download, oldest first: in progress, finished and history.
    public private(set) var records: [DownloadRecord] = []
    /// Bytes received by the request in flight, beyond the record's `bytesWritten`.
    public internal(set) var receivedBytes: [String: Int64] = [:]
    /// The list has been read (until then nothing is known to be downloaded).
    public private(set) var isLoaded = false

    let store: DownloadStore
    let files: DownloadFiles
    let transport: any DownloadTransport
    let network: any NetworkConditions
    let backend: @MainActor (String) async throws -> any MediaServerBackend
    let allowsCellular: @MainActor () -> Bool
    let policy: Policy
    let now: () -> Date
    /// Fetches an image or a subtitle to keep with a download; nil when it can't.
    let fetchFile: @Sendable (URL) async -> Data?

    /// Downloads with a request out (or being prepared).
    var inFlight: Set<String> = []
    /// Bumped by pause and remove, so work that was awaiting can tell it was overtaken.
    var generation: [String: Int] = [:]
    /// When each download waiting to retry may try again.
    var retryAt: [String: Date] = [:]
    /// The address of each file being downloaded, for its next piece.
    @ObservationIgnored var sources: [String: PlaybackSource] = [:]
    /// Told when a download finishes or a finished one goes (the library's Downloaded filter).
    @ObservationIgnored var onFinishedChange: (@MainActor () -> Void)?
    @ObservationIgnored var wake: Task<Void, Never>?
    @ObservationIgnored var listening: Task<Void, Never>?
    @ObservationIgnored var saving: Task<Void, Never>?
    /// Artwork files being fetched, so titles sharing a picture (an album's songs) fetch it once.
    @ObservationIgnored var fetchingArtwork: Set<String> = []
    /// Subtitle files being fetched, so a download asked for again doesn't fetch them twice.
    @ObservationIgnored var fetchingSubtitles: Set<String> = []
    private var started = false

    static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Downloads")

    init(store: DownloadStore, files: DownloadFiles, transport: any DownloadTransport, network: any NetworkConditions,
         policy: Policy = Policy(), now: @escaping () -> Date = Date.init,
         fetchFile: @escaping @Sendable (URL) async -> Data? = DownloadManager.fetchFile,
         allowsCellular: @escaping @MainActor () -> Bool,
         backend: @escaping @MainActor (String) async throws -> any MediaServerBackend) {
        self.store = store
        self.files = files
        self.transport = transport
        self.network = network
        self.policy = policy
        self.now = now
        self.fetchFile = fetchFile
        self.allowsCellular = allowsCellular
        self.backend = backend
    }

    /// Downloads are offered on iPhone and Mac. Apple TV keeps big files only in Caches, which the
    /// system empties when it likes.
    public nonisolated static var isSupported: Bool {
        #if os(tvOS)
        false
        #else
        true
        #endif
    }

    // MARK: Reading

    /// The latest download of `item` that isn't history (in progress or finished).
    public func record(for item: ItemID) -> DownloadRecord? {
        records.last { $0.itemID == item && $0.status != .removed && !$0.status.isFailed }
    }

    /// The finished file for `item`, if it is downloaded.
    public func localFile(for item: ItemID) -> URL? {
        guard let record = records.last(where: { $0.itemID == item && $0.status == .completed }),
              let name = record.fileName else { return nil }
        return files.fileURL(name)
    }

    /// The finished file for a part of a title on `serverID`.
    public func localFile(forPart part: MediaPart, serverID: String) -> URL? {
        guard let record = records.last(where: { $0.status == .completed && $0.partID == part.id && $0.itemID.serverID == serverID }),
              let name = record.fileName else { return nil }
        return files.fileURL(name)
    }

    /// The saved details of a downloaded title (for playing it without its server).
    public func downloadedDetail(_ item: ItemID) -> MediaItemDetail? {
        records.last { $0.itemID == item && $0.status == .completed }?.detail
    }

    public var active: [DownloadRecord] { records.filter(\.status.isActive) }
    public var completed: [DownloadRecord] { records.filter { $0.status == .completed } }
    /// Finished, failed and removed downloads, newest first.
    public var history: [DownloadRecord] {
        records.filter { !$0.status.isActive }.sorted { ($0.completedAt ?? $0.updatedAt) > ($1.completedAt ?? $1.updatedAt) }
    }

    /// Bytes of `record` on the device, counting the request in flight.
    public func bytesKept(_ record: DownloadRecord) -> Int64 {
        record.bytesWritten + (receivedBytes[record.id] ?? 0)
    }

    /// Space the finished downloads take.
    public func usedSpace() async -> Int64 {
        await files.usedSpace(completed.compactMap(\.fileName))
    }

    // MARK: Asking

    /// Downloads each playable item (movies, episodes, songs) not already downloaded or downloading
    /// at `quality`. A title has one copy: asked for at another quality, a download still under
    /// way stops, and a finished copy plays until the new one is complete, which then replaces it.
    public func download(_ items: [MediaItem], quality: DownloadQuality = .original) {
        let date = now()
        var seen = Set<ItemID>()
        let wanted = items.filter { item in
            guard [.movie, .episode, .track].contains(item.type), seen.insert(item.id).inserted else { return false }
            guard let existing = record(for: item.id) else { return true }
            return existing.quality != quality && existing.quality != quality.effective(for: item)
        }
        for item in wanted {
            if let existing = record(for: item.id), existing.status != .completed { remove(existing.id) }
        }
        let new = wanted.map { item in
            let part = item.media.first?.parts.first
            return DownloadRecord(detail: MediaItemDetail(item: item), partID: nil, quality: quality,
                                  bytesExpected: quality.isOriginal ? part?.size : nil, createdAt: date)
        }
        Self.logger.info("Asked to download \(new.count) of \(items.count) titles at \(quality.bitrate.map { "\($0) kbps" } ?? "original", privacy: .public)")
        guard !new.isEmpty else { return }
        records += new
        persist(new)
        pump()
    }

    public func pause(_ id: String) {
        guard let record = self[id], record.status.isActive, record.status != .paused else { return }
        stopTransfer(id)
        update(id) { $0.status = .paused }
    }

    /// Starts a paused or failed download again.
    public func resume(_ id: String) {
        guard let record = self[id], record.status == .paused || record.status.isFailed || record.status.isWaiting else { return }
        retryAt[id] = nil
        update(id) { record in
            record.status = .queued
            record.attempts = 0
        }
        pump()
    }

    /// Stops a download (or deletes a finished one) and deletes its files; it stays in the history.
    public func remove(_ id: String) {
        guard let record = self[id], record.status != .removed else { return }
        stopTransfer(id)
        dropConversion(id)
        let files = files, fileName = record.fileName
        Task { await files.delete(id, fileName: fileName) }
        update(id) { record in
            record.status = .removed
            record.fileName = nil
            record.bytesWritten = 0
        }
        removeUnusedArtwork()
        pump()
    }

    /// Removes every download of `items` (an album, a season).
    public func remove(items: [ItemID]) {
        let wanted = Set(items)
        for record in records where wanted.contains(record.itemID) && record.status != .removed { remove(record.id) }
    }

    /// Removes every download from this device (they stay in the history).
    public func removeAll() {
        for record in records where record.status != .removed && !record.status.isFailed { remove(record.id) }
    }

    /// Forgets failed and removed downloads.
    public func clearHistory() {
        let gone = records.filter { $0.status == .removed || $0.status.isFailed }.map(\.id)
        records.removeAll { gone.contains($0.id) }
        let store = store
        chain { try await store.delete(gone) }
    }

    /// Deletes every download and the list (sign-out, another household user).
    public func eraseAll() async {
        listening?.cancel()
        wake?.cancel()
        for id in inFlight { transport.cancel(downloadID: id) }
        inFlight = []
        // The server would keep their files otherwise (best effort: it may already be out of reach).
        for record in records {
            guard let conversion = record.conversionID else { continue }
            let serverID = record.itemID.serverID
            Task { if let backend = try? await backend(serverID) { await backend.removeConversion(conversion) } }
        }
        for record in records { generation[record.id, default: 0] += 1 }
        records = []
        receivedBytes = [:]
        onFinishedChange?()
        await saving?.value
        do {
            try await store.eraseAll()
        } catch {
            ErrorReporter.shared.record(error, context: "Downloads.erase")
        }
        await files.deleteAll()
    }

    // MARK: Internals

    subscript(id: String) -> DownloadRecord? {
        records.first { $0.id == id }
    }

    /// Changes a record in the list and saves it.
    @discardableResult
    func update(_ id: String, _ change: (inout DownloadRecord) -> Void) -> DownloadRecord? {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return nil }
        let wasFinished = records[index].status == .completed
        change(&records[index])
        if wasFinished != (records[index].status == .completed) { onFinishedChange?() }
        records[index].updatedAt = now()
        let record = records[index]
        persist([record])
        return record
    }

    /// Saves in the order changes were made (each write waits for the one before).
    func persist(_ records: [DownloadRecord]) {
        let store = store
        chain { try await store.save(records) }
    }

    private func chain(_ write: @escaping @Sendable () async throws -> Void) {
        let previous = saving
        saving = Task {
            await previous?.value
            do {
                try await write()
            } catch {
                ErrorReporter.shared.record(error, context: "Downloads.save")
            }
        }
    }

    /// Ends the request in flight for `id`, if any, and invalidates anything awaiting for it.
    func stopTransfer(_ id: String) {
        generation[id, default: 0] += 1
        retryAt[id] = nil
        receivedBytes[id] = nil
        sources[id] = nil
        if inFlight.remove(id) != nil { transport.cancel(downloadID: id) }
    }

    /// Reads the list, puts it in order after a relaunch or crash, and starts what's waiting.
    public func start() async {
        guard !started else { return }
        started = true
        let loaded: [DownloadRecord]
        do {
            loaded = try await store.all()
        } catch {
            ErrorReporter.shared.record(error, context: "Downloads.load")
            loaded = []
        }
        let running = await transport.running()
        var recovered: [DownloadRecord] = []
        for var record in loaded {
            let before = record
            if record.status.isActive {
                // The list is what counts: bytes past it (a piece appended as the app died) go.
                let kept = await files.partialSize(record.id)
                if kept < record.bytesWritten { record.bytesWritten = kept }
                if kept > record.bytesWritten { try? await files.truncatePartial(record.id, to: record.bytesWritten) }
                if record.status == .downloading || record.status.isConverting {
                    if running.contains(where: { $0.downloadID == record.id && $0.offset == record.bytesWritten }) {
                        inFlight.insert(record.id)
                    } else {
                        record.status = .queued
                    }
                }
            } else if record.status == .completed, let name = record.fileName, !(await files.fileExists(name)) {
                record.status = .failed(DownloadFailure(code: "DL-MISSING", message: "The downloaded file is missing. Download it again."))
                record.fileName = nil
            }
            if record != before { recovered.append(record) }
            records.append(record)
        }
        for task in running where !inFlight.contains(task.downloadID) { transport.cancel(downloadID: task.downloadID) }
        persist(recovered)
        await files.removeUnknownFiles(keeping: Set(records.filter { $0.status.isActive || $0.status == .completed }.map(\.id)))
        removeUnusedArtwork()
        isLoaded = true
        onFinishedChange?()
        network.onChange = { [weak self] state in self?.networkChanged(state) }
        let events = transport.events
        listening = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.handle(event)
            }
        }
        pump()
    }
}

extension DownloadStatus {
    var isFailed: Bool { if case .failed = self { true } else { false } }
    var isWaiting: Bool { if case .waiting = self { true } else { false } }
    var isConverting: Bool { if case .converting = self { true } else { false } }
}

extension DownloadManager {
    /// Downloads for each library the app opens, all sharing one list and one background session.
    /// Nil where downloads aren't offered, or when their folder can't be used.
    static func live(settings: AppSettings) -> @MainActor (LibraryModel) -> DownloadManager? {
        var store: DownloadStore?
        var network: LiveNetworkConditions?
        return { library in
            guard isSupported, let folder = DownloadFiles.defaultFolder, let transport = BackgroundTransport.shared else { return nil }
            if store == nil {
                do {
                    store = try DownloadStore.open(at: folder.appendingPathComponent("downloads.sqlite"))
                } catch {
                    ErrorReporter.shared.record(error, context: "Downloads.open")
                    return nil
                }
            }
            guard let store else { return nil }
            let conditions = network ?? LiveNetworkConditions()
            network = conditions
            return DownloadManager(store: store, files: DownloadFiles(folder: folder), transport: transport, network: conditions,
                                   allowsCellular: { settings.downloadsOverCellular },
                                   backend: { [weak library] serverID in
                                       guard let library else { throw MediaError.serverUnreachable }
                                       return try await library.backend(for: serverID)
                                   })
        }
    }
}
