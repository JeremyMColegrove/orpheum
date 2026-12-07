import Foundation
import MediaCore
import Testing
@testable import PlexKit

@Suite struct ServerConnectorTests {
    static func candidate(_ kind: ServerConnection.Kind, ms: Int, host: String = "h") -> ServerConnection {
        ServerConnection(server: .stub(), baseURL: URL(string: "https://\(host)-\(kind)-\(ms).test")!, kind: kind, latency: .milliseconds(ms))
    }

    @Test func prefersLocalThenFastestRemoteThenRelay() {
        let slowLocal = Self.candidate(.local, ms: 300)
        let fastRemote = Self.candidate(.remote, ms: 10)
        let slowRemote = Self.candidate(.remote, ms: 90)
        let relay = Self.candidate(.relay, ms: 1)
        #expect(ServerConnector.best(of: [fastRemote, relay, slowLocal, slowRemote]) == slowLocal)
        #expect(ServerConnector.best(of: [slowRemote, relay, fastRemote]) == fastRemote)
        #expect(ServerConnector.best(of: [relay]) == relay)
        #expect(ServerConnector.best(of: []) == nil)
    }

    static func identity(_ machineID: String) -> StubURLProtocol.Reply {
        .json(status: 200, body: Data(#"{"MediaContainer":{"machineIdentifier":"\#(machineID)","version":"1.43.6"}}"#.utf8))
    }

    @Test func connectsOnlyToTheRightServer() async throws {
        let wrongServer = StubServer { _ in Self.identity("someone-else") }   // e.g. a reused LAN address
        let unreachable = StubServer { _ in .failure(.timedOut) }
        let remote = StubServer { _ in Self.identity("machine-1") }
        let server = MediaServer.stub(connections: [
            .init(uri: wrongServer.baseURL, local: true, relay: false),
            .init(uri: unreachable.baseURL, local: true, relay: false),
            .init(uri: remote.baseURL, local: false, relay: false),
        ])
        let connection = try await ServerConnector(client: PlexFixtures.client, session: remote.session).connect(to: server)
        #expect(connection.baseURL == remote.baseURL)
        #expect(connection.kind == .remote)
    }

    @Test func workingLocalWins() async throws {
        let local = StubServer { _ in Self.identity("machine-1") }
        let remote = StubServer { _ in Self.identity("machine-1") }
        let relay = StubServer { _ in Self.identity("machine-1") }
        let server = MediaServer.stub(connections: [
            .init(uri: relay.baseURL, local: false, relay: true),
            .init(uri: remote.baseURL, local: false, relay: false),
            .init(uri: local.baseURL, local: true, relay: false),
        ])
        let connection = try await ServerConnector(client: PlexFixtures.client, session: local.session).connect(to: server)
        #expect(connection.kind == .local)
        #expect(connection.baseURL == local.baseURL)
    }

    @Test func relayIsUsedWhenNothingElseWorks() async throws {
        let down = StubServer { _ in .failure(.cannotConnectToHost) }
        let relay = StubServer { _ in Self.identity("machine-1") }
        let server = MediaServer.stub(connections: [
            .init(uri: down.baseURL, local: true, relay: false),
            .init(uri: relay.baseURL, local: false, relay: true),
        ])
        let connection = try await ServerConnector(client: PlexFixtures.client, session: relay.session).connect(to: server)
        #expect(connection.kind == .relay)
    }

    @Test func noWorkingConnectionIsUnreachable() async {
        let down = StubServer { _ in .failure(.cannotConnectToHost) }
        let server = MediaServer.stub(connections: [.init(uri: down.baseURL, local: true, relay: false)])
        await #expect(throws: MediaError.serverUnreachable) {
            try await ServerConnector(client: PlexFixtures.client, session: down.session).connect(to: server)
        }
    }
}

@Suite struct ServerConnectorSecurityAndSpeedTests {
    static func identity() -> StubURLProtocol.Reply { ServerConnectorTests.identity("machine-1") }

    static func http(_ server: StubServer) -> URL {
        URL(string: server.baseURL.absoluteString.replacingOccurrences(of: "https://", with: "http://"))!
    }

    /// `/identity` is unauthenticated, so over plain HTTP anything at that address could claim to be
    /// the server and then receive its token.
    @Test func plainHTTPIsNotTriedByDefault() async throws {
        let local = StubServer { _ in Self.identity() }
        let remote = StubServer { _ in Self.identity() }
        let server = MediaServer.stub(connections: [
            .init(uri: Self.http(local), local: true, relay: false),
            .init(uri: remote.baseURL, local: false, relay: false),
        ])
        let connection = try await ServerConnector(client: PlexFixtures.client, session: local.session).connect(to: server)
        #expect(connection.baseURL == remote.baseURL)
        #expect(local.requests.isEmpty, "the HTTP address must not even be probed")
    }

    @Test func plainHTTPCanBeAllowed() async throws {
        let local = StubServer { _ in Self.identity() }
        let server = MediaServer.stub(connections: [.init(uri: Self.http(local), local: true, relay: false)])
        let connection = try await ServerConnector(client: PlexFixtures.client, session: local.session, allowInsecure: true)
            .connect(to: server)
        #expect(connection.kind == .local)
    }

    @Test func onlyInsecureConnectionsMeansUnreachable() async {
        let local = StubServer { _ in Self.identity() }
        let server = MediaServer.stub(connections: [.init(uri: Self.http(local), local: true, relay: false)])
        await #expect(throws: MediaError.serverUnreachable) {
            try await ServerConnector(client: PlexFixtures.client, session: local.session).connect(to: server)
        }
    }

    /// The test server advertises a dead local address; connecting must not wait out its timeout.
    @Test func deadLocalAddressDoesNotCostTheFullTimeout() async throws {
        let deadLocal = StubServer { _ in .hang }
        let remote = StubServer { _ in Self.identity() }
        let server = MediaServer.stub(connections: [
            .init(uri: deadLocal.baseURL, local: true, relay: false),
            .init(uri: remote.baseURL, local: false, relay: false),
        ])
        let connector = ServerConnector(client: PlexFixtures.client, session: remote.session, timeout: 10, grace: .milliseconds(50))
        let started = ContinuousClock.now
        let connection = try await connector.connect(to: server)
        #expect(connection.kind == .remote)
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func cancellingIsCancellationNotUnreachable() async {
        let hanging = StubServer { _ in .hang }
        let server = MediaServer.stub(connections: [.init(uri: hanging.baseURL, local: true, relay: false)])
        let connector = ServerConnector(client: PlexFixtures.client, session: hanging.session, timeout: 10)
        let task = Task { try await connector.connect(to: server) }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
