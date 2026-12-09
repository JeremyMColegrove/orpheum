import Foundation
import LibraryStore
import MediaCore
import Synchronization
@testable import AppCore

/// An AccountProvider whose sign-in events the test pushes by hand. With `holdRefresh`,
/// `refresh` waits until the test calls `releaseRefresh()`.
final class FakeAccountProvider: AccountProvider, @unchecked Sendable {
    var backend: BackendKind { .fake }
    var displayName: String { "Fake" }

    let stream: AsyncThrowingStream<SignInEvent, Error>
    let continuation: AsyncThrowingStream<SignInEvent, Error>.Continuation
    let refreshResult: Mutex<Result<Account, MediaError>>
    /// The account's servers and how connecting to each goes (missing: unreachable).
    let serverList = Mutex<Result<[MediaServer], MediaError>>(.success([]))
    let backends = Mutex<[String: any MediaServerBackend]>([:])
    let connectCount = Mutex(0)
    /// How many of the next server listings, and connects, fail with a timeout first.
    let listingFailures = Mutex(0)
    let connectFailures = Mutex(0)
    private let gate: AsyncStream<Void>?
    private let gateContinuation: AsyncStream<Void>.Continuation?

    init(refresh: Result<Account, MediaError> = .success(.sample), holdRefresh: Bool = false) {
        (stream, continuation) = AsyncThrowingStream.makeStream()
        refreshResult = Mutex(refresh)
        if holdRefresh {
            let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
            self.gate = gate
            self.gateContinuation = gateContinuation
        } else {
            gate = nil
            gateContinuation = nil
        }
    }

    func releaseRefresh() { gateContinuation?.yield() }

    func signIn() -> AsyncThrowingStream<SignInEvent, Error> { stream }

    /// Household members, and the PIN each protected one needs.
    let household = Mutex<[HomeUser]>([])
    let pins = Mutex<[String: String]>([:])
    func homeUsers(for session: AccountSession) async throws -> [HomeUser] { household.withLock { $0 } }
    func switchUser(to user: HomeUser, pin: String?, from session: AccountSession) async throws -> AccountSession {
        if let needed = pins.withLock({ $0[user.id] }), needed != pin { throw MediaError.wrongPIN }
        return AccountSession(account: Account(backend: .fake, id: user.id, username: user.name), token: "token-\(user.id)")
    }

    func refresh(_ session: AccountSession) async throws -> Account {
        if let gate { for await _ in gate { break } }
        return try refreshResult.withLock { $0 }.get()
    }

    func servers(for session: AccountSession) async throws -> [MediaServer] {
        if listingFailures.withLock({ count in defer { count = max(0, count - 1) }; return count > 0 }) {
            throw MediaError.timedOut
        }
        return try serverList.withLock { $0 }.get()
    }

    func connect(to server: MediaServer, session: AccountSession) async throws -> any MediaServerBackend {
        connectCount.withLock { $0 += 1 }
        if connectFailures.withLock({ count in defer { count = max(0, count - 1) }; return count > 0 }) {
            throw MediaError.timedOut
        }
        guard let backend = backends.withLock({ $0[server.id] }) else { throw MediaError.serverUnreachable }
        return backend
    }
}

extension BackendKind {
    static let fake = BackendKind(rawValue: "fake")
}

extension Account {
    static let sample = Account(backend: .fake, id: "1", username: "tester", displayName: "Tester")
    static let renamed = Account(backend: .fake, id: "1", username: "tester", displayName: "New Name")
    static let other = Account(backend: .fake, id: "2", username: "someone", displayName: "Someone")
}

extension LinkCode {
    static func sample(code: String = "ABCD") -> LinkCode {
        LinkCode(code: code, expiresAt: Date(timeIntervalSince1970: 4_000_000_000),
                 url: URL(string: "https://example.test/link")!, displayText: "example.test/link")
    }
}

/// Polls a main-actor condition; the models update from tasks we don't await directly.
@MainActor
func eventually(_ condition: @MainActor () -> Bool, timeout: Duration = .seconds(2)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

extension LibraryModel {
    /// A signed-in library over fake servers, an in-memory cache and fake players.
    static func test(servers: [MediaServer], backends: [FakeLibraryServer], settings: AppSettings? = nil,
                     players: PlayerBox = PlayerBox(), speed: Double? = nil, speedDelay: Duration = .zero,
                     music: MusicBox = MusicBox()) throws -> (LibraryModel, FakeAccountProvider) {
        let provider = FakeAccountProvider()
        provider.serverList.withLock { $0 = .success(servers) }
        provider.backends.withLock { map in for backend in backends { map[backend.serverID] = backend } }
        let library = LibraryModel(session: AccountSession(account: .sample, token: "t"), provider: provider,
                                   store: try LibraryStore.inMemory(), settings: settings ?? AppSettings(store: InMemorySettingsStore()),
                                   playback: .fake(players, speed: speed, speedDelay: speedDelay, music: music))
        // A failure shows at once; tests of the retries set their own delays.
        library.networkRetryDelays = []
        return (library, provider)
    }
}
