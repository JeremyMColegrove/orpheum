import Foundation
import MediaCore
import Testing
@testable import AppCore

/// A network change checks every server again: offline only downloads play, and servers that
/// answer again come back on their own.
@MainActor
@Suite struct NetworkChangeTests {
    let server = FakeLibraryServer(id: "s1", movies: ["Alien"])

    func library() async throws -> (LibraryModel, FakeAccountProvider) {
        let (library, provider) = try LibraryModel.test(servers: [.fake("s1")], backends: [server])
        library.networkSettleDelay = .zero
        await library.start()
        #expect(await eventually { isOnline(library) })
        return (library, provider)
    }

    func isOnline(_ library: LibraryModel) -> Bool {
        if case .online = library.servers.first?.status { true } else { false }
    }

    func connects(_ provider: FakeAccountProvider) -> Int { provider.connectCount.withLock { $0 } }

    @Test func losingTheNetworkMakesEveryServerUnavailableAtOnce() async throws {
        let (library, provider) = try await library()
        let before = connects(provider)
        library.networkChanged(reachable: false)
        #expect(library.isUnreachable("s1"))
        #expect(library.connectedBackend(for: "s1") == nil)
        #expect(connects(provider) == before, "nothing to ask without a network")
    }

    @Test func whenTheNetworkComesBackTheServerIsOnlineAgain() async throws {
        let (library, _) = try await library()
        library.networkChanged(reachable: false)
        library.networkChanged(reachable: true)
        #expect(await eventually { isOnline(library) })
        #expect(library.connectedBackend(for: "s1") != nil)
    }

    @Test func aServerThatStopsAnsweringAfterAChangeIsUnavailable() async throws {
        let (library, provider) = try await library()
        provider.backends.withLock { $0["s1"] = nil }
        library.networkChanged(reachable: true)
        // Still in use, and online, until the answer comes: nothing dims and lights up again.
        #expect(isOnline(library))
        #expect(await eventually { library.isUnreachable("s1") })
        #expect(library.connectedBackend(for: "s1") == nil)
    }

    @Test func aServerStillAnsweringStaysOnlineThroughTheCheck() async throws {
        let (library, provider) = try await library()
        let before = connects(provider)
        library.networkChanged(reachable: true)
        #expect(await eventually { connects(provider) == before + 1 })
        #expect(isOnline(library))
    }

    @Test func burstsOfChangesAreCheckedOnce() async throws {
        let (library, provider) = try await library()
        library.networkSettleDelay = .milliseconds(100)
        let before = connects(provider)
        for _ in 0..<5 { library.networkChanged(reachable: true) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(connects(provider) == before + 1)
    }

    @Test func comingBackToTheAppRetriesOnlyServersThatWereUnavailable() async throws {
        let (library, provider) = try await library()
        let before = connects(provider)
        library.appBecameActive()
        try await Task.sleep(for: .milliseconds(50))
        #expect(connects(provider) == before, "a connected server isn't asked again")

        provider.backends.withLock { $0["s1"] = nil }
        library.networkChanged(reachable: true)
        #expect(await eventually { library.isUnreachable("s1") })
        provider.backends.withLock { $0["s1"] = server }
        library.appBecameActive()
        #expect(await eventually { isOnline(library) })
    }

    @Test func theNetworkMonitorReportsChangesButNotItsFirstReading() {
        let estimates = NetworkEstimates(watchesNetwork: false)
        var reported: [Bool] = []
        estimates.onChange = { reported.append($0) }
        estimates.pathChanged(to: "wifi", reachable: true)
        estimates.pathChanged(to: "wifi", reachable: true)
        estimates.pathChanged(to: "none", reachable: false)
        estimates.pathChanged(to: "cellular", reachable: true)
        #expect(reported == [false, true])
    }
}
