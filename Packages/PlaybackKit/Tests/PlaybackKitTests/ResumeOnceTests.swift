import Foundation
import Testing
@testable import PlaybackKit

/// Waiting on an engine: with a deadline it times out; without one it waits for the answer however
/// long it takes. Cancelling ends either at once.
@MainActor
@Suite struct ResumeOnceTests {
    @Test func withADeadlineItTimesOut() async {
        await #expect(throws: PlaybackError.openTimedOut) {
            try await ResumeOnce<Void>.wait(timeout: .milliseconds(50), timeoutError: .openTimedOut) { _ in }
        }
    }

    @Test func withoutADeadlineItWaitsForTheAnswer() async throws {
        let value = try await ResumeOnce<Int>.wait(timeout: nil, timeoutError: .openTimedOut) { once in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                once.resume(returning: 7)
            }
        }
        #expect(value == 7)
    }

    @Test func withoutADeadlineAnErrorStillFailsIt() async {
        await #expect(throws: PlaybackError.cannotOpen("refused")) {
            try await ResumeOnce<Void>.wait(timeout: nil, timeoutError: .openTimedOut) { once in
                Task { @MainActor in once.resume(throwing: PlaybackError.cannotOpen("refused")) }
            }
        }
    }

    @Test func withoutADeadlineCancellingEndsIt() async {
        let task = Task { @MainActor in
            try await ResumeOnce<Void>.wait(timeout: nil, timeoutError: .openTimedOut) { _ in }
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func withADeadlineCancellingEndsItAtOnce() async {
        // Back during a slow conversion: the wait must not run on to its deadline.
        let task = Task { @MainActor in
            try await ResumeOnce<Void>.wait(timeout: .seconds(60), timeoutError: .openTimedOut) { _ in }
        }
        try? await Task.sleep(for: .milliseconds(50))
        let cancelled = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - cancelled < .seconds(2))
    }

    @Test func anAnswerBeforeTheDeadlineWins() async throws {
        let value = try await ResumeOnce<Int>.wait(timeout: .milliseconds(200), timeoutError: .openTimedOut) { once in
            Task { @MainActor in once.resume(returning: 3) }
        }
        #expect(value == 3)
        // The deadline passing later changes nothing (and doesn't crash on a used continuation).
        try await Task.sleep(for: .milliseconds(300))
    }
}
