import Foundation
import MediaCore
import Testing
@testable import AppCore

/// The background watch on a server's connection: measured while wanted, within the data rules,
/// at once when the network changes; the server tried again when wanted and missing.
@MainActor
@Suite struct ConnectionWatchTests {
    let estimates = NetworkEstimates(watchesNetwork: false)
    static let source = PlaybackSource(url: URL(string: "https://s1.test/parts/1")!)

    func watch(first: TimeInterval = 100, cellular: Bool = false) -> ConnectionWatch {
        ConnectionWatch(serverID: "s1", estimates: estimates, schedule: .init(first: first, longest: first * 4),
                        allowsCellular: { cellular }, measure: { _ in 20_000_000 })
    }

    static func needs(server: Bool = false, speed: Bool = true) -> ConnectionWatch.Needs {
        ConnectionWatch.Needs(server: { server }, speed: { speed })
    }

    @Test func measuresWhileASpeedIsWanted() async {
        let watch = watch()
        await watch.round(needs: Self.needs(), reconnect: { true }, source: { Self.source })
        #expect(watch.probes == 1)
        #expect(estimates.estimate(for: "s1") == 20_000_000)
        await watch.round(needs: Self.needs(speed: false), reconnect: { true }, source: { Self.source })
        #expect(watch.probes == 1, "nothing wanted: nothing downloaded")
    }

    @Test func respectsLowDataModeAndCellular() async {
        estimates.pathChanged(to: "cell", expensive: true)
        let refused = watch(cellular: false)
        await refused.round(needs: Self.needs(), reconnect: { true }, source: { Self.source })
        #expect(refused.probes == 0, "cellular, not allowed")
        let allowed = watch(cellular: true)
        await allowed.round(needs: Self.needs(), reconnect: { true }, source: { Self.source })
        #expect(allowed.probes == 1)

        estimates.pathChanged(to: "cell", expensive: true, constrained: true)
        await allowed.round(needs: Self.needs(), reconnect: { true }, source: { Self.source })
        #expect(allowed.probes == 1, "Low Data Mode: never")
    }

    @Test func triesTheServerAgainBeforeMeasuring() async {
        let watch = watch()
        var reachable = false
        await watch.round(needs: Self.needs(server: true), reconnect: { reachable }, source: { Self.source })
        #expect(watch.probes == 0, "not reached: nothing to measure")
        reachable = true
        await watch.round(needs: Self.needs(server: true), reconnect: { reachable }, source: { Self.source })
        #expect(watch.probes == 1)
    }

    @Test func aNetworkChangeMeasuresAtOnce() async {
        estimates.pathChanged(to: "wifi")
        let watch = watch(first: 100)
        watch.start(needs: Self.needs(), reconnect: { true }, source: { Self.source })
        defer { watch.stop() }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(watch.probes == 0, "the first probe is 100 s away")
        estimates.pathChanged(to: "wired")
        #expect(await eventually { watch.probes == 1 })
    }

    @Test func probesRepeatWhileWanted() async {
        let watch = watch(first: 0.01)
        watch.start(needs: Self.needs(), reconnect: { true }, source: { Self.source })
        defer { watch.stop() }
        #expect(await eventually { watch.probes >= 2 })
    }
}

/// A play that started without the server picks it up once it can be reached.
@Suite struct LocalFirstBackendReconnectTests {
    @Test func connectingLaterServesTheServer() async throws {
        let server = FakeLibraryServer(id: "s1", movies: ["Alien"])
        let alien = server.state.withLock { $0.items["1"]![0] }
        var saved = MediaItemDetail(item: alien)
        saved.item.media = [MediaVersion(id: "converted")]
        var copies = LocalCopies()
        copies.details[alien.id] = saved
        let backend = LocalFirstBackend(serverID: "s1", local: copies, connected: nil,
                                        remote: { throw MediaError.serverUnreachable })
        #expect(!backend.canStream)
        #expect(await backend.convertsVideo() == nil, "unknown while it can't be reached")
        #expect(try await backend.item(alien.id).item.media.first?.id == "converted")

        backend.connect(server)
        #expect(backend.canStream)
        #expect(try await backend.item(alien.id).item.media.first?.id == "m1")
    }
}
