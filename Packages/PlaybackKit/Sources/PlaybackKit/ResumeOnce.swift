import Foundation

/// A continuation that is resumed exactly once, by whichever comes first: the engine's answer or
/// a deadline. Engines never wait forever on a player that stopped talking.
@MainActor
final class ResumeOnce<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Error>?
    /// The deadline's timer, cancelled once answered (it would otherwise sleep on to its end).
    private var deadline: Task<Void, Never>?

    var isPending: Bool { continuation != nil }

    /// Suspends until `resume` is called, or throws `timeoutError` after `timeout` (nil: no
    /// deadline). Cancelling the waiting task always ends it at once with `CancellationError`: a
    /// closed player, a dropped switch or a newer choice never waits out a deadline (Back during a
    /// slow conversion used to wait as long as the server took).
    static func wait(timeout: Duration?, timeoutError: PlaybackError,
                     _ start: (ResumeOnce<Value>) -> Void) async throws -> Value {
        let once = ResumeOnce<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                once.continuation = continuation
                if let timeout {
                    once.deadline = Task { @MainActor in
                        try? await Task.sleep(for: timeout)
                        guard !Task.isCancelled else { return }
                        once.resume(throwing: timeoutError)
                    }
                }
                start(once)
            }
        } onCancel: {
            Task { @MainActor in once.resume(throwing: CancellationError()) }
        }
    }

    func resume(returning value: Value) {
        continuation?.resume(returning: value)
        finish()
    }

    func resume(throwing error: Error) {
        continuation?.resume(throwing: error)
        finish()
    }

    private func finish() {
        continuation = nil
        deadline?.cancel()
        deadline = nil
    }
}

extension ResumeOnce where Value == Void {
    func resume() { resume(returning: ()) }
}

enum Timeouts {
    /// Opening a file: covers a slow server answering the first request.
    static let load: Duration = .seconds(30)

    /// Opening a server conversion: the server may take a while to start converting (5.8 s on the
    /// owner's server; longer for a 4K file with a subtitle burned in), but not forever. Without a
    /// deadline a server that never answered left the spinner up for good.
    static let conversionLoad: Duration = .seconds(90)

    /// The deadline for opening `source`: a long one for a server conversion.
    static func load(for source: PlayerSource) -> Duration {
        source.isServerConversion ? conversionLoad : load
    }
    static let seek: Duration = .seconds(10)
    static let command: Duration = .seconds(30)
}
