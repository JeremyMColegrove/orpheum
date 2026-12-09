import Foundation
import MediaCore
import Synchronization
import Testing
@testable import PlexKit

@Suite struct PinSignInTests {
    /// Routes by method and path; `pinReplies` are served in order to successive PIN polls.
    static func server(pins: [Data], polls: [StubURLProtocol.Reply], user: StubURLProtocol.Reply = .json(status: 200, body: PlexFixtures.userBody)) -> StubServer {
        let created = Mutex(pins)
        let polled = Mutex(polls)
        return StubServer { request in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/api/v2/pins"):
                return .json(status: 201, body: created.withLock { $0.isEmpty ? Data() : $0.removeFirst() })
            case ("GET", "/api/v2/user"):
                return user
            case ("GET", let path?) where path.hasPrefix("/api/v2/pins/"):
                return polled.withLock { $0.isEmpty ? .json(status: 500, body: Data()) : $0.removeFirst() }
            default:
                return .json(status: 404, body: Data())
            }
        }
    }

    static func signIn(_ server: StubServer, now: @escaping @Sendable () -> Date = Date.init) -> PinSignIn {
        PinSignIn(api: PlexAccountAPI(client: PlexFixtures.client, session: server.session, baseURL: server.baseURL),
                  pollInterval: .milliseconds(1), now: now)
    }

    static func collect(_ signIn: PinSignIn) async throws -> [SignInEvent] {
        var events: [SignInEvent] = []
        for try await event in signIn.events() { events.append(event) }
        return events
    }

    @Test func showsCodeThenSignsInOnceLinked() async throws {
        let server = Self.server(
            pins: [PlexFixtures.pinBody(code: "V8XB")],
            polls: [.json(status: 200, body: PlexFixtures.pinBody(code: "V8XB")),
                    .json(status: 200, body: PlexFixtures.pinBody(code: "V8XB", token: "the-token"))]
        )
        let events = try await Self.collect(Self.signIn(server))

        #expect(events.count == 2)
        guard case let .code(code) = events.first, case let .signedIn(session) = events.last else {
            Issue.record("unexpected events: \(events)"); return
        }
        #expect(code.code == "V8XB")
        #expect(code.displayText == "plex.tv/link")
        #expect(session.token == "the-token")
        #expect(session.account.username == "tester")
        #expect(session.account.backend == .plex)
        // The user lookup used the new token.
        let userRequest = server.requests.first { $0.url?.path == "/api/v2/user" }
        #expect(userRequest?.value(forHTTPHeaderField: "X-Plex-Token") == "the-token")
    }

    @Test func expiredCodeIsReplaced() async throws {
        let server = Self.server(
            pins: [PlexFixtures.pinBody(id: 1, code: "OLD1", expiresAt: "2000-01-01T00:00:00Z"),
                   PlexFixtures.pinBody(id: 2, code: "NEW2")],
            polls: [.json(status: 200, body: PlexFixtures.pinBody(id: 2, code: "NEW2", token: "t"))]
        )
        let codes = try await Self.collect(Self.signIn(server)).compactMap { event -> String? in
            if case let .code(code) = event { return code.code } else { return nil }
        }
        #expect(codes == ["OLD1", "NEW2"])
    }

    @Test func pinThatDisappearsIsReplaced() async throws {
        let server = Self.server(
            pins: [PlexFixtures.pinBody(id: 1, code: "AAAA"), PlexFixtures.pinBody(id: 2, code: "BBBB")],
            polls: [PlexFixtures.reply("plextv/pin-not-found.json", status: 404),
                    .json(status: 200, body: PlexFixtures.pinBody(id: 2, code: "BBBB", token: "t"))]
        )
        let events = try await Self.collect(Self.signIn(server))
        #expect(events.count == 3)
    }

    @Test func briefNetworkLossKeepsPolling() async throws {
        let server = Self.server(
            pins: [PlexFixtures.pinBody(code: "WXYZ")],
            polls: [.failure(.notConnectedToInternet),
                    .json(status: 200, body: PlexFixtures.pinBody(code: "WXYZ", token: "t"))]
        )
        let events = try await Self.collect(Self.signIn(server))
        #expect(events.count == 2)
    }

    @Test func briefNetworkLossAfterLinkingStillSignsIn() async throws {
        let userReplies = Mutex<[StubURLProtocol.Reply]>([.failure(.timedOut),
                                                          .json(status: 200, body: PlexFixtures.userBody)])
        let server = StubServer { request in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/api/v2/pins"):
                return .json(status: 201, body: PlexFixtures.pinBody(code: "WXYZ"))
            case ("GET", "/api/v2/user"):
                return userReplies.withLock { $0.removeFirst() }
            default:
                return .json(status: 200, body: PlexFixtures.pinBody(code: "WXYZ", token: "t"))
            }
        }
        let events = try await Self.collect(Self.signIn(server))
        guard case let .signedIn(session) = events.last else { Issue.record("unexpected events: \(events)"); return }
        #expect(session.token == "t")
    }

    @Test func failureToCreateCodeEndsWithError() async {
        let server = StubServer { _ in .failure(.notConnectedToInternet) }
        await #expect(throws: MediaError.offline) { try await Self.collect(Self.signIn(server)) }
    }

    @Test func cancellingStopsPolling() async throws {
        let server = Self.server(pins: [PlexFixtures.pinBody()],
                                 polls: Array(repeating: .json(status: 200, body: PlexFixtures.pinBody()), count: 10_000))
        let task = Task {
            for try await event in Self.signIn(server).events() {
                if case .code = event { break }  // leaving the loop drops the stream
            }
        }
        try await task.value
        let countAfterCancel = server.requests.count
        try await Task.sleep(for: .milliseconds(50))
        #expect(server.requests.count <= countAfterCancel + 1)
    }
}
