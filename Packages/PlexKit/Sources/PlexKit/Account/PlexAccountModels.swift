import Foundation
import MediaCore

/// A sign-in PIN from `POST /api/v2/pins`. Show `code` to the user until `expiresAt`.
struct PlexPin: Sendable, Equatable, Decodable {
    let id: Int
    let code: String
    let expiresAt: Date
    /// Set once the user has entered the code at plex.tv/link.
    let authToken: String?

    var linkCode: LinkCode {
        LinkCode(code: code, expiresAt: expiresAt, url: PlexAccountAPI.linkURL, displayText: PlexAccountAPI.linkDisplayText,
                 prefilledURL: PlexAccountAPI.prefilledLinkURL(code: code))
    }
}

/// The signed-in Plex account, from `GET /api/v2/user` (verified against `user.json`).
/// Only fields we need are decoded.
struct PlexUser: Sendable, Equatable, Decodable {
    let id: Int
    let uuid: String
    let username: String
    let title: String?
    let thumb: URL?

    var account: Account {
        Account(backend: .plex, id: String(id), username: username, displayName: title, avatar: thumb)
    }
}

/// `GET /api/v2/home/users` (UNVERIFIED: shape from community documentation; the test account
/// hasn't been recorded yet). Only the fields we need; unknown members are skipped.
struct PlexHomeUsersDTO: Decodable {
    let users: [Failable<PlexHomeUserDTO>]?
}

struct PlexHomeUserDTO: Decodable {
    let id: Int?
    let uuid: String
    let title: String?
    let username: String?
    let friendlyName: String?
    let thumb: URL?
    let admin: Bool?
    let restricted: Bool?
    /// A PIN is needed to switch to this user.
    let `protected`: Bool?

    var homeUser: HomeUser {
        let name = [friendlyName, title, username].compactMap { $0 }.first { !$0.isEmpty } ?? "User"
        return HomeUser(id: uuid, accountID: id.map(String.init), name: name, avatar: thumb, isAdmin: admin ?? false, isProtected: `protected` ?? false,
                        isRestricted: restricted ?? false)
    }
}

/// `POST /api/v2/home/users/{uuid}/switch` (UNVERIFIED): the user we became, with their token.
struct PlexSwitchedUserDTO: Decodable {
    let id: Int
    let uuid: String
    let username: String?
    let title: String?
    let thumb: URL?
    let authToken: String

    var session: AccountSession {
        let name = [title, username].compactMap { $0 }.first { !$0.isEmpty } ?? "User"
        return AccountSession(account: Account(backend: .plex, id: String(id), username: username ?? name, displayName: name,
                                               avatar: thumb),
                              token: authToken)
    }
}
