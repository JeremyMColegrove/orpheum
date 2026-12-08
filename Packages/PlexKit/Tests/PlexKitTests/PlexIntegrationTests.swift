import Foundation
import MediaCore
import Testing
@testable import PlexKit

/// plex.tv end to end: against `FakePlexServer` on every run, and against the real account too with
/// `PLEX_TEST_LIVE=1` (see `LiveSession`). RECORD=1 re-records the account fixtures from the live run.
@Suite(.tags(.integration))
struct PlexIntegrationTests {
    @Test(arguments: PlexTestAccount.modes())
    func tokenIdentifiesTheAccount(_ mode: PlexTestAccount.Mode) async throws {
        let account = try PlexTestAccount.make(mode)
        let api = account.accountAPI
        let user = try await api.user(token: account.token)
        #expect(!user.username.isEmpty)
        if account.isLive {
            try LiveSession.record(try await api.http.data(for: PlexAccountAPI.Endpoint.user(api.baseURL, token: account.token)),
                                   as: "plextv/user.json")
        }
    }

    @Test(arguments: PlexTestAccount.modes())
    func accountListsAtLeastOneServer(_ mode: PlexTestAccount.Mode) async throws {
        let account = try PlexTestAccount.make(mode)
        let api = account.accountAPI
        let data = try await api.http.data(for: PlexAccountAPI.Endpoint.resources(api.baseURL, token: account.token))
        if account.isLive { try LiveSession.record(data, as: "plextv/resources.json") }
        let servers = try await api.servers(token: account.token)
        #expect(!servers.isEmpty, "this account has no servers")
        #expect(servers.allSatisfy { !$0.connections.isEmpty })
    }

    @Test(arguments: PlexTestAccount.modes())
    func freshPinCanBeCreatedAndPolled(_ mode: PlexTestAccount.Mode) async throws {
        let api = try PlexTestAccount.make(mode).accountAPI
        let pin = try await api.createPin()
        #expect(pin.code.count == 4)
        #expect(try await api.pin(id: pin.id).authToken == nil)
    }

    /// Someone else's (or an expired) token is refused as signed out.
    @Test func unknownTokenIsUnauthorized() async throws {
        let account = try PlexTestAccount.make(.fake)
        await #expect(throws: MediaError.unauthorized) { try await account.accountAPI.user(token: "not-a-token") }
    }

    /// An account without a Home answers with no users (or only itself): both fine.
    @Test(arguments: PlexTestAccount.modes())
    func listsHomeUsers(_ mode: PlexTestAccount.Mode) async throws {
        let account = try PlexTestAccount.make(mode)
        let users = try await account.accountAPI.homeUsers(token: account.token)
        for user in users { #expect(!user.id.isEmpty && !user.name.isEmpty) }
    }
}
