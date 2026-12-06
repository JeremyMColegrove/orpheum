import Foundation
import MediaCore

/// Persists the client identifier and the signed-in session in a `SecureStore`.
public struct AccountStore: Sendable {
    let store: any SecureStore

    enum Key {
        static let clientIdentifier = "clientIdentifier"
        /// The `AccountSession` as JSON, so the app opens signed in while offline.
        static let session = "account.session"
        /// Before MediaCore. Read once (identifier) or deleted (Plex-only session format).
        static let legacyClientIdentifier = "plex.clientIdentifier"
        static let legacySession = ["plex.accountToken", "plex.user"]
    }

    public init(store: any SecureStore) {
        self.store = store
    }

    /// Generated on first use and kept forever: servers tie sign-in codes and devices to it.
    public func clientIdentifier() throws -> String {
        if let existing = try store.string(for: Key.clientIdentifier) { return existing }
        // Keep the identifier from before the rename, so the server doesn't see a new device.
        let identifier = try store.string(for: Key.legacyClientIdentifier) ?? UUID().uuidString
        try store.set(identifier, for: Key.clientIdentifier)
        try store.set(nil, for: Key.legacyClientIdentifier)
        return identifier
    }

    /// The saved session, or nil if there is none or it can't be read.
    public func load() throws -> AccountSession? {
        guard let json = try store.string(for: Key.session) else { return nil }
        do {
            return try JSONDecoder().decode(AccountSession.self, from: Data(json.utf8))
        } catch {
            // Damaged or from another version: signed out, so the user signs in again. Recorded,
            // as an unexpected sign-out is otherwise a mystery.
            ErrorReporter.shared.record(error, context: "Account.load")
            return nil
        }
    }

    public func save(_ session: AccountSession) throws {
        try store.set(String(decoding: try JSONEncoder().encode(session), as: UTF8.self), for: Key.session)
    }

    /// Signs out. Keeps the client identifier.
    public func clear() throws {
        try store.set(nil, for: Key.session)
        for key in Key.legacySession { try store.set(nil, for: key) }
    }
}
