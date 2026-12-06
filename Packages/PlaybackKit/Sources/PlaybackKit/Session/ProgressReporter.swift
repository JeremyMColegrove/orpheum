import Foundation
import MediaCore
import os

/// Tells the server where playback is (`MediaServerBackend.reportProgress`): on every state change,
/// after seeks, and every `interval` while playing. Best effort: a failed report never interrupts
/// playback.
@MainActor
final class ProgressReporter {
    private let backend: any MediaServerBackend
    private let now: @MainActor () -> TimeInterval
    /// Seconds between reports while playing (the brief: every 10 s).
    let interval: TimeInterval
    private var lastReport: TimeInterval?
    /// Reports that failed in a row (a success resets it).
    private(set) var consecutiveFailures = 0
    /// The latest failure, while failures continue.
    private(set) var lastError: Error?
    /// The server refused our credential: further reports would only fail too, so none are sent.
    private(set) var gaveUp = false
    /// Failures in a row after which watch progress is reported as not being saved.
    static let failuresWorthTelling = 3
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "PlaybackKit.Session")

    /// Why watch progress isn't reaching the server, once it's worth telling the user: the server
    /// refused us, or several reports in a row failed. Nil while reports get through.
    var problem: Error? {
        gaveUp || consecutiveFailures >= Self.failuresWorthTelling ? lastError : nil
    }

    init(backend: any MediaServerBackend, interval: TimeInterval, now: @escaping @MainActor () -> TimeInterval) {
        self.backend = backend
        self.interval = interval
        self.now = now
    }

    /// A timeline report is due while playing (after the first report).
    var isDue: Bool {
        guard let lastReport else { return false }
        return now() - lastReport >= interval
    }

    func report(_ state: PlaybackProgress.State, item: MediaItem, position: TimeInterval, duration: TimeInterval,
                playSessionID: String?) async {
        lastReport = now()
        guard !gaveUp else { return }
        do {
            try await backend.reportProgress(PlaybackProgress(item: item.id, state: state, position: position,
                                                              duration: duration, playSessionID: playSessionID))
            consecutiveFailures = 0
            lastError = nil
        } catch is CancellationError {
        } catch {
            consecutiveFailures += 1
            lastError = error
            if let media = error as? MediaError, media == .unauthorized || media == .serverAccessDenied { gaveUp = true }
            Self.logger.error("Progress report failed (\(self.consecutiveFailures) in a row\(self.gaveUp ? ", giving up" : "", privacy: .public)): \(String(describing: error), privacy: .public)")
        }
    }
}
