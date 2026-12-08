import Foundation
import MediaCore
import PlexKitTestSupport
import Testing
@testable import PlexKit

/// The real Plex account the live tests use. Nil unless live tests were asked for
/// (`PlexLiveTests.requested`: `PLEX_TEST_LIVE=1` and the like), so a plain run never needs a
/// server or a signed-in account.
///
/// Comes from, in order:
/// 1. `PLEX_TEST_TOKEN` (and optional `PLEX_TEST_URL`, `PLEX_CLIENT_ID`) in the environment;
/// 2. the session the Debug Mac app writes after you sign in:
///    `~/Library/Application Support/OrpheumDev/session.json` (see AppCore/DeveloperSession.swift).
struct LiveSession: Sendable {
    let token: String
    let clientIdentifier: String
    /// Optional override for the server under test; otherwise tests pick one from the account.
    let serverURL: URL?

    static let current: LiveSession? = PlexLiveTests.requested ? load() : nil

    /// Only the Debug Mac app writes this file, so it is only looked for on macOS.
    static var sessionFile: URL? {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/OrpheumDev/session.json")
        #else
        nil
        #endif
    }

    private static func load() -> LiveSession? {
        let environment = ProcessInfo.processInfo.environment
        let serverURL = environment["PLEX_TEST_URL"].flatMap { $0.isEmpty ? nil : URL(string: $0) }
        if let token = environment["PLEX_TEST_TOKEN"], !token.isEmpty {
            return LiveSession(token: token, clientIdentifier: environment["PLEX_CLIENT_ID"] ?? "orpheum-integration-tests", serverURL: serverURL)
        }
        guard let sessionFile, let data = try? Data(contentsOf: sessionFile),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["token"] as? String,
              let clientIdentifier = json["clientIdentifier"] as? String
        else { return nil }
        return LiveSession(token: token, clientIdentifier: clientIdentifier, serverURL: serverURL)
    }

    var client: ClientInfo {
        ClientInfo(version: "0.1.0-tests", clientIdentifier: clientIdentifier, platform: "macOS",
                       platformVersion: "15.0", device: "Mac", deviceName: "Orpheum Integration Tests")
    }

    /// `RECORD=1` saves scrubbed responses into Fixtures/plex.
    static var recording: Bool { ProcessInfo.processInfo.environment["RECORD"] == "1" }

    static func record(_ data: Data, as path: String) throws {
        guard recording else { return }
        let url = PlexFixtures.directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FixtureScrubber().scrub(data).write(to: url)
    }
}

extension Tag {
    @Tag static var integration: Self
}

/// The Plex account a test talks to: a `FakePlexServer` (every run) or the real one (`LiveSession`,
/// when asked for). Suites take a `Mode` argument so the same checks run against both.
struct PlexTestAccount: Sendable {
    enum Mode: String, Sendable, CustomTestStringConvertible {
        case fake, live
        var testDescription: String { rawValue }
    }

    let token: String
    let client: ClientInfo
    let session: URLSession
    /// Only for live runs: `PLEX_TEST_URL`.
    let serverURL: URL?
    /// Kept for the test's duration: it stops answering once released.
    let fake: FakePlexServer?

    var isLive: Bool { fake == nil }

    /// The fake always; the real account too when it is available and `live` allows it.
    static func modes(live: Bool = true) -> [Mode] {
        live && LiveSession.current != nil ? [.fake, .live] : [.fake]
    }

    static func make(_ mode: Mode) throws -> PlexTestAccount {
        switch mode {
        case .fake:
            let fake = try FakePlexServer()
            return PlexTestAccount(token: fake.accountToken, client: PlexFixtures.client, session: fake.session, serverURL: nil, fake: fake)
        case .live:
            let live = try #require(LiveSession.current, "no live Plex session")
            return PlexTestAccount(token: live.token, client: live.client, session: .shared, serverURL: live.serverURL, fake: nil)
        }
    }

    var accountAPI: PlexAccountAPI { PlexAccountAPI(client: client, session: session) }

    /// The account's own server (else the first it can use), connected as the app connects.
    func backend(pageSize: Int = 200) async throws -> PlexServerAPI {
        let servers = try await accountAPI.servers(token: token)
        let server = try #require(servers.first(where: \.owned) ?? servers.first, "account has no servers")
        let connection: ServerConnection
        if let serverURL {
            connection = ServerConnection(server: server, baseURL: serverURL, kind: .remote, latency: .zero)
        } else {
            connection = try await ServerConnector(client: client, session: session).connect(to: server)
        }
        return PlexServerAPI(connection: connection, accountToken: token, client: client, session: session, pageSize: pageSize)
    }

    /// Saves a live response as a fixture under `RECORD=1`; never the fake's.
    func record(_ api: PlexServerAPI, _ request: PlexRequest, as path: String) async throws {
        guard isLive, LiveSession.recording else { return }
        try LiveSession.record(try await api.http.data(for: request), as: path)
    }
}
