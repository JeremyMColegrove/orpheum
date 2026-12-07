import Foundation
import MediaCore

/// Account-level Plex endpoints on plex.tv: sign-in PINs, the user, and the server list.
/// Per-server endpoints (libraries, items, playback) are in `PlexServerAPI`.
struct PlexAccountAPI: Sendable {
    static let defaultBaseURL = URL(validLiteral: "https://plex.tv")

    /// Where the user enters a link code, and how to write it in instructions.
    static let linkURL = URL(validLiteral: "https://plex.tv/link")
    static let linkDisplayText = "plex.tv/link"

    /// What Plex's own QR code for a PIN opens (decoded from `/api/v2/pins/qr/{code}`):
    /// plex.tv/link with the code filled in.
    static func prefilledLinkURL(code: String) -> URL? {
        var components = URLComponents(string: "https://www.plex.tv/link/")
        components?.queryItems = [URLQueryItem(name: "pin", value: code)]
        return components?.url
    }

    let http: PlexHTTPClient
    let baseURL: URL

    init(client: ClientInfo, session: URLSession = .shared, baseURL: URL = Self.defaultBaseURL) {
        self.http = PlexHTTPClient(session: session, client: client)
        self.baseURL = baseURL
    }

    /// Creates a short link code (e.g. "V8XB") for plex.tv/link. Expires after about 15 minutes.
    ///
    /// Uses `strong=false`: `strong=true` returns a 25-character code that plex.tv/link does not accept.
    func createPin() async throws -> PlexPin {
        try await http.decode(PlexPin.self, from: Endpoint.createPin(baseURL), using: Self.decoder)
    }

    /// Re-reads a PIN. `authToken` is set once the user has linked it. Throws `.notFound` once expired.
    func pin(id: Int) async throws -> PlexPin {
        try await http.decode(PlexPin.self, from: Endpoint.pin(baseURL, id: id), using: Self.decoder)
    }

    /// The account the token belongs to. Throws `.unauthorized` if the token is invalid.
    func user(token: String) async throws -> PlexUser {
        try await http.decode(PlexUser.self, from: Endpoint.user(baseURL, token: token), using: Self.decoder)
    }

    /// Every server the account can use, owned and shared, with their connections and tokens.
    func servers(token: String) async throws -> [MediaServer] {
        let resources = try await http.decode([Failable<ResourceDTO>].self, from: Endpoint.resources(baseURL, token: token),
                                              using: Self.decoder)
        return resources.compactValues().compactMap(\.server)
    }

    /// The Plex Home members, including the current one. Empty for an account without a Home.
    func homeUsers(token: String) async throws -> [HomeUser] {
        let dto = try await http.decode(PlexHomeUsersDTO.self, from: Endpoint.homeUsers(baseURL, token: token), using: Self.decoder)
        return (dto.users ?? []).compactValues().map(\.homeUser)
    }

    /// Becomes another member of the Home. A wrong PIN is refused (UNVERIFIED: assumed HTTP 401/403).
    func switchUser(uuid: String, pin: String?, token: String) async throws -> AccountSession {
        do {
            return try await http.decode(PlexSwitchedUserDTO.self, from: Endpoint.switchUser(baseURL, uuid: uuid, pin: pin, token: token),
                                         using: Self.decoder).session
        } catch let error as MediaError where pin != nil && (error == .unauthorized || error == .http(status: 403)) {
            throw MediaError.wrongPIN
        }
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// Request builders, separate so tests can check them without a network.
    enum Endpoint {
        static func createPin(_ base: URL) -> PlexRequest {
            PlexRequest(method: .post, baseURL: base, path: "api/v2/pins", query: [URLQueryItem(name: "strong", value: "false")])
        }

        static func pin(_ base: URL, id: Int) -> PlexRequest {
            PlexRequest(baseURL: base, path: "api/v2/pins/\(id)")
        }

        static func user(_ base: URL, token: String) -> PlexRequest {
            PlexRequest(baseURL: base, path: "api/v2/user", token: token)
        }

        static func homeUsers(_ base: URL, token: String) -> PlexRequest {
            PlexRequest(baseURL: base, path: "api/v2/home/users", token: token)
        }

        /// The PIN goes in the query, as Plex's own web app sends it (UNVERIFIED). Never logged:
        /// the client logs paths only.
        static func switchUser(_ base: URL, uuid: String, pin: String?, token: String) -> PlexRequest {
            PlexRequest(method: .post, baseURL: base, path: "api/v2/home/users/\(uuid)/switch",
                        query: pin.map { [URLQueryItem(name: "pin", value: $0)] } ?? [], token: token)
        }

        static func resources(_ base: URL, token: String) -> PlexRequest {
            PlexRequest(baseURL: base, path: "api/v2/resources", query: [
                URLQueryItem(name: "includeHttps", value: "1"),
                URLQueryItem(name: "includeRelay", value: "1"),
            ], token: token)
        }
    }
}
