import Foundation

/// Downloads and parses sidecar subtitle files (SRT, WebVTT), for engines that draw subtitles
/// through the app. Caches one timeline per track.
@MainActor
final class SidecarLoader {
    private let session: URLSession
    private var timelines: [TrackID: SubtitleTimeline] = [:]

    init(session: URLSession) {
        self.session = session
    }

    func removeAll() { timelines = [:] }

    /// Throws `PlaybackError.cannotOpen` when the download or parse fails.
    func timeline(for sidecar: SidecarSubtitle) async throws -> SubtitleTimeline {
        if let cached = timelines[sidecar.trackID] { return cached }
        do {
            let data = try await self.data(for: sidecar)
            // Off the main actor: a full film's SRT takes tens of milliseconds, frames would drop.
            let format = sidecar.format
            let timeline = try await Task.detached(priority: .userInitiated) {
                SubtitleTimeline(try SubtitleParser.parse(data, format: format))
            }.value
            timelines[sidecar.trackID] = timeline
            return timeline
        } catch let error as PlaybackError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PlaybackError.cannotOpen("subtitle: \(error.localizedDescription)")
        }
    }

    /// The file itself (ASS sidecars go to libass whole). Throws `PlaybackError.cannotOpen`.
    func data(for sidecar: SidecarSubtitle) async throws -> Data {
        try await Self.download(sidecar.url, session: session)
    }

    /// The longest a subtitle download may take in all. `URLRequest.timeoutInterval` only limits
    /// the gap between packets: a server trickling bytes (or one busy with a conversion) kept the
    /// selection waiting with no end.
    nonisolated static let downloadDeadline: Duration = .seconds(20)

    /// Downloads a subtitle file within `downloadDeadline`. Throws `PlaybackError.cannotOpen`
    /// (or `CancellationError` when the caller is cancelled).
    nonisolated static func download(_ url: URL, session: URLSession, deadline: Duration = downloadDeadline) async throws -> Data {
        do {
            return try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    var request = URLRequest(url: url, timeoutInterval: 15)
                    request.cachePolicy = .reloadIgnoringLocalCacheData
                    let (data, response) = try await session.data(for: request)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        throw PlaybackError.cannotOpen("subtitle download failed (HTTP \(http.statusCode))")
                    }
                    guard !data.isEmpty else { throw PlaybackError.cannotOpen("subtitle file is empty") }
                    return data
                }
                group.addTask {
                    try await Task.sleep(for: deadline)
                    throw PlaybackError.cannotOpen("subtitle download timed out")
                }
                defer { group.cancelAll() }
                guard let data = try await group.next() else { throw PlaybackError.cannotOpen("subtitle download failed") }
                return data
            }
        } catch let error as PlaybackError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
            throw CancellationError()
        } catch {
            throw PlaybackError.cannotOpen("subtitle: \(error.localizedDescription)")
        }
    }
}
