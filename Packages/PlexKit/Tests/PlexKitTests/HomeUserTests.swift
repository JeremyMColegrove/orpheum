import Foundation
import MediaCore
import Testing
@testable import PlexKit

/// Plex Home (UNVERIFIED shapes: community documentation until recorded from the test account).
@Suite struct HomeUserTests {
    static let usersBody = Data("""
    {"id":1,"name":"Home","users":[
      {"id":11,"uuid":"admin-uuid","title":"Owner","username":"owner","thumb":"https://plex.tv/users/a/avatar","admin":true,"protected":true,"restricted":false},
      {"id":12,"uuid":"kid-uuid","title":"Kid","username":"","admin":false,"protected":false,"restricted":true},
      {"broken":true}
    ]}
    """.utf8)
    static let switchedBody = Data(#"{"id":12,"uuid":"kid-uuid","title":"Kid","username":"","authToken":"kid-token"}"#.utf8)

    static func api(_ reply: @escaping @Sendable (URLRequest) -> StubURLProtocol.Reply) -> (PlexAccountAPI, StubServer) {
        let server = StubServer(reply)
        return (PlexAccountAPI(client: PlexFixtures.client, session: server.session, baseURL: server.baseURL), server)
    }

    @Test func listsMembersSkippingBrokenOnes() async throws {
        let (api, _) = Self.api { _ in .json(status: 200, body: Self.usersBody) }
        let users = try await api.homeUsers(token: "t")
        #expect(users.map(\.id) == ["admin-uuid", "kid-uuid"])
        #expect(users[0].isAdmin && users[0].isProtected)
        #expect(users[1].isRestricted && !users[1].isProtected)
        #expect(users[1].name == "Kid")
    }

    @Test func switchRequest() {
        let request = PlexAccountAPI.Endpoint.switchUser(URL(string: "https://plex.test")!, uuid: "kid-uuid", pin: "1234", token: "t")
        #expect(request.method == .post)
        #expect(request.url.absoluteString == "https://plex.test/api/v2/home/users/kid-uuid/switch?pin=1234")
    }

    @Test func switchingReturnsTheNewSession() async throws {
        let (api, _) = Self.api { _ in .json(status: 201, body: Self.switchedBody) }
        let session = try await api.switchUser(uuid: "kid-uuid", pin: nil, token: "t")
        #expect(session.token == "kid-token")
        #expect(session.account.displayName == "Kid")
    }

    @Test(arguments: [401, 403])
    func wrongPIN(status: Int) async throws {
        let (api, _) = Self.api { _ in .json(status: status, body: Data()) }
        await #expect(throws: MediaError.wrongPIN) { try await api.switchUser(uuid: "admin-uuid", pin: "0000", token: "t") }
    }
}
