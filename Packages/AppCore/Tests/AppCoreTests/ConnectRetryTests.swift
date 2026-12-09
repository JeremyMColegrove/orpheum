import Foundation
import MediaCore
import Synchronization
import Testing
@testable import AppCore

/// The first attempts after sign-in often fail for a moment (Local Network prompt, cold DNS, a
/// server waking): network failures are tried again before a server shows as unavailable.
@MainActor
@Suite struct ConnectRetryTests {
    let server = FakeLibraryServer(id: "s1", movies: ["Alien"])

    func library(retries: Int) throws -> (LibraryModel, FakeAccountProvider) {
        let (library, provider) = try LibraryModel.test(servers: [.fake("s1")], backends: [server])
        library.networkRetryDelays = Array(repeating: .milliseconds(10), count: retries)
        return (library, provider)
    }

    func isOnline(_ library: LibraryModel) -> Bool {
        if case .online = library.servers.first?.status { true } else { false }
    }

    @Test func aConnectionThatFailsAtFirstConnectsWithoutShowingAProblem() async throws {
        let (library, provider) = try library(retries: 2)
        provider.connectFailures.withLock { $0 = 2 }
        await library.start()
        #expect(await eventually { isOnline(library) })
        #expect(library.problems["s1"] == nil)
        #expect(provider.connectCount.withLock { $0 } == 3)
    }

    @Test func theServerStaysConnectingWhileRetrying() async throws {
        let (library, provider) = try library(retries: 1)
        library.networkRetryDelays = [.seconds(30)]
        provider.connectFailures.withLock { $0 = 1 }
        Task { await library.start() }
        #expect(await eventually { provider.connectCount.withLock { $0 } == 1 })
        #expect(library.servers.first?.status == .connecting)
        #expect(!library.hasSettled, "setup keeps showing progress, not \u{201C}Can't Reach\u{201D}")
        library.shutDown()
    }

    @Test func aServerThatNeverAnswersIsUnavailableAfterTheRetries() async throws {
        let (library, provider) = try library(retries: 2)
        provider.backends.withLock { $0["s1"] = nil }
        await library.start()
        #expect(await eventually { library.isUnreachable("s1") })
        #expect(provider.connectCount.withLock { $0 } == 3)
        #expect(library.problems["s1"] == .unreachable)
    }

    @Test func aFailureThatIsNotTheNetworkIsNotRetried() async throws {
        let attempts = Attempts()
        await #expect(throws: MediaError.remoteStreamingNotAllowed) {
            try await LibraryModel.retryingNetworkFailures(delays: [.zero, .zero]) { () async throws -> Int in
                attempts.count.withLock { $0 += 1 }
                throw MediaError.remoteStreamingNotAllowed
            }
        }
        #expect(attempts.count.withLock { $0 } == 1)
    }

    @Test func aServerListThatFailsAtFirstIsFetchedAgain() async throws {
        let (library, provider) = try library(retries: 1)
        provider.listingFailures.withLock { $0 = 1 }
        await library.start()
        #expect(library.serverListing == .listed)
        #expect(await eventually { isOnline(library) })
    }

    @Test func aServerListThatKeepsFailingSaysSo() async throws {
        let (library, provider) = try library(retries: 1)
        provider.listingFailures.withLock { $0 = 2 }
        await library.start()
        if case .failed = library.serverListing {} else { Issue.record("expected the listing to fail") }
    }
}

private final class Attempts: Sendable {
    let count = Mutex(0)
}
