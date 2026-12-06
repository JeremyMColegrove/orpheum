import Foundation
import MediaCore
import Testing
@testable import PlexKit

/// Hits the real plex.tv with the account from `LiveSession`. Skipped when there is none:
/// sign in once with the Debug Mac app, then run the tests. RECORD=1 re-records fixtures.
@Suite(.tags(.integration), .enabled(if: LiveSession.current != nil, "No Plex session: sign in with the Debug Mac app, or set PLEX_TEST_TOKEN"))
struct PlexIntegrationTests {
    let session = LiveSession.current!
    var api: PlexAccountAPI { PlexAccountAPI(client: session.client) }

    @Test func tokenIdentifiesTheAccount() async throws {
        let user = try await api.user(token: session.token)
        #expect(!user.username.isEmpty)
        try LiveSession.record(try await api.http.data(for: PlexAccountAPI.Endpoint.user(api.baseURL, token: session.token)),
                               as: "plextv/user.json")
    }

    @Test func accountListsAtLeastOneServer() async throws {
        let data = try await api.http.data(for: PlexAccountAPI.Endpoint.resources(api.baseURL, token: session.token))
        try LiveSession.record(data, as: "plextv/resources.json")
        // Loose check until the typed decoder lands: any device that provides "server".
        let devices = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        let servers = devices.filter { ($0["provides"] as? String ?? "").contains("server") }
        #expect(!servers.isEmpty, "this account has no servers")
    }

    @Test func freshPinCanBeCreatedAndPolled() async throws {
        let pin = try await api.createPin()
        #expect(pin.code.count == 4)
        #expect(try await api.pin(id: pin.id).authToken == nil)
    }
}
