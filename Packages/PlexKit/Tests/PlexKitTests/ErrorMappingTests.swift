import Foundation
import MediaCore
import Testing
@testable import PlexKit

@Suite struct ErrorMappingTests {
    @Test(arguments: [(401, MediaError.unauthorized), (404, .notFound), (500, .http(status: 500)), (403, .http(status: 403))])
    func statusCodes(status: Int, expected: MediaError) {
        #expect(MediaError.from(status: status) == expected)
    }

    @Test func successIsNotAnError() {
        #expect(MediaError.from(status: 200) == nil)
        #expect(MediaError.from(status: 201) == nil)
    }

    @Test func expiredPinIsNotFound() async {
        let server = StubServer { _ in PlexFixtures.reply("plextv/pin-not-found.json", status: 404) }
        let api = PlexAccountAPI(client: PlexFixtures.client, session: server.session, baseURL: server.baseURL)
        await #expect(throws: MediaError.notFound) { try await api.pin(id: 1) }
    }

    @Test func badTokenIsUnauthorized() async {
        let server = StubServer { _ in PlexFixtures.reply("plextv/user-unauthorized.json", status: 401) }
        let api = PlexAccountAPI(client: PlexFixtures.client, session: server.session, baseURL: server.baseURL)
        await #expect(throws: MediaError.unauthorized) { try await api.user(token: "invalid") }
    }

    /// Network failures say which kind they are, so the alert can say "You're offline" rather than
    /// "Server Unavailable"; the rest are the server being unreachable.
    @Test(arguments: [
        (URLError.Code.cannotConnectToHost, MediaError.serverUnreachable),
        (.cannotFindHost, .serverUnreachable),
        (.timedOut, .timedOut),
        (.notConnectedToInternet, .offline),
        (.networkConnectionLost, .offline),
        (.secureConnectionFailed, .secureConnectionFailed),
        (.serverCertificateUntrusted, .secureConnectionFailed),
    ])
    func networkFailuresSayWhichKind(code: URLError.Code, expected: MediaError) async {
        let server = StubServer { _ in .failure(code) }
        let api = PlexAccountAPI(client: PlexFixtures.client, session: server.session, baseURL: server.baseURL)
        await #expect(throws: expected) { try await api.createPin() }
        #expect(expected.isConnectivity)
    }

    @Test func malformedBodyIsDecodingError() async {
        let server = StubServer { _ in .json(status: 200, body: Data(#"{"id":"not a number"}"#.utf8)) }
        let api = PlexAccountAPI(client: PlexFixtures.client, session: server.session, baseURL: server.baseURL)
        await #expect {
            try await api.createPin()
        } throws: { error in
            if case .decoding = error as? MediaError { return true }
            return false
        }
    }
}
