import Foundation
import MediaCore

/// Runs the plex.tv/link flow: create a PIN, show its code, poll until the user links it,
/// replace the code when it expires, then fetch the account.
struct PinSignIn: Sendable {
    let api: PlexAccountAPI
    let pollInterval: Duration
    let now: @Sendable () -> Date

    init(api: PlexAccountAPI, pollInterval: Duration = .seconds(2), now: @escaping @Sendable () -> Date = Date.init) {
        self.api = api
        self.pollInterval = pollInterval
        self.now = now
    }

    /// Cancel by dropping the stream (or cancelling the task iterating it).
    func events() -> AsyncThrowingStream<SignInEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let session = try await run { continuation.yield(.code($0.linkCode)) }
                    continuation.yield(.signedIn(session))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(showCode: (PlexPin) -> Void) async throws -> AccountSession {
        while true {
            var pin = try await api.createPin()
            showCode(pin)
            while pin.authToken == nil, pin.expiresAt > now() {
                try await Task.sleep(for: pollInterval)
                do {
                    pin = try await api.pin(id: pin.id)
                } catch MediaError.notFound {
                    break // expired early: get a new code
                } catch let error as MediaError where error.isConnectivity {
                    continue // brief network loss: keep polling until the code expires
                }
            }
            if let token = pin.authToken {
                return AccountSession(account: try await api.user(token: token).account, token: token)
            }
        }
    }
}
