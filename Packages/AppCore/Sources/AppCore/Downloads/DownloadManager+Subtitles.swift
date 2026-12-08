import Foundation
import LibraryStore
import MediaCore

/// A video's sidecar subtitles (files next to the media on the server), kept beside its download
/// so they work offline. Subtitles inside the file stay in an original download; a converted copy
/// doesn't carry them (the server doesn't hand them out on their own, `docs/plex-api-notes.md`).
extension DownloadManager {
    /// The sidecar subtitles of `record`'s part. Music keeps none.
    static func keptSubtitles(of record: DownloadRecord) -> [MediaStream] {
        guard record.item.type != .track else { return [] }
        return (record.part?.streams ?? []).filter { $0.kind == .subtitle && $0.isExternal }
    }

    func subtitleFile(for stream: MediaStream, of record: DownloadRecord) -> URL {
        files.subtitleURL(record.id, stream: stream.id, format: stream.format ?? stream.codec ?? "srt")
    }

    /// The kept subtitle files of `record`, by stream ID.
    func subtitleFiles(of record: DownloadRecord) -> [String: URL] {
        var kept: [String: URL] = [:]
        for stream in Self.keptSubtitles(of: record) {
            let file = subtitleFile(for: stream, of: record)
            if FileManager.default.fileExists(atPath: file.path) { kept[stream.id] = file }
        }
        return kept
    }

    /// Fetches the sidecar subtitles of `record` that aren't kept yet. Best effort, like the
    /// artwork: the title still plays without them, and its completion tries again.
    func keepSubtitles(of record: DownloadRecord, from backend: any MediaServerBackend) {
        var wanted: [(source: URL, file: URL)] = []
        for stream in Self.keptSubtitles(of: record) {
            let file = subtitleFile(for: stream, of: record)
            guard !fetchingSubtitles.contains(file.path), !FileManager.default.fileExists(atPath: file.path),
                  let source = backend.subtitleURL(for: stream) else { continue }
            fetchingSubtitles.insert(file.path)
            wanted.append((source, file))
        }
        guard !wanted.isEmpty else { return }
        let files = files, fetch = fetchFile, id = record.id
        Task { [weak self] in
            for (source, file) in wanted {
                if let data = await fetch(source), !data.isEmpty {
                    do {
                        try await files.saveSubtitle(data, to: file)
                    } catch {
                        Self.logger.info("Couldn't keep a download's subtitle: \(String(describing: error), privacy: .public)")
                    }
                }
                self?.fetchingSubtitles.remove(file.path)
            }
            // The download may have been removed while they were on their way.
            let status = self?[id]?.status
            if status.map({ !$0.isActive && $0 != .completed }) ?? true { await files.removeSubtitles(id) }
        }
    }
}
