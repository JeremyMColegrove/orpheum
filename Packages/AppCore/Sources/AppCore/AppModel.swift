import DesignSystem
import Foundation
import LibraryStore
import MediaCore
import Observation
import os

/// Root state shared by the macOS and tvOS apps.
@MainActor
@Observable
public final class AppModel {
    public enum Phase: Equatable {
        case launching
        case signedOut
        case signedIn(Account)
    }

    public private(set) var phase: Phase = .launching
    /// Present while the sign-in screen is showing.
    public private(set) var signIn: SignInModel?
    /// An error to show as an alert; set to nil to dismiss.
    public var alert: AlertContent?
    @ObservationIgnored private var alertRetry: (alertID: UUID, action: @MainActor () -> Void)?

    /// Shows `content`; with `retry`, its retry button (`AlertContent.retryTitle`) runs it.
    public func showAlert(_ content: AlertContent, retry: (@MainActor () -> Void)? = nil) {
        alert = content
        alertRetry = retry.map { (content.id, $0) }
    }

    /// The retry for the alert showing now; nil when it has none.
    public var alertRetryAction: (@MainActor () -> Void)? {
        guard let alertRetry, let alert, alertRetry.alertID == alert.id else { return nil }
        return alertRetry.action
    }
    /// The household-user picker is showing (Account → Switch User…).
    public var showsUserSwitcher = false
    /// Set to open the Settings page (Mac: Orpheum → Settings…, ⌘,); the shell pushes it and clears this.
    public var showsSettings = false
    /// Set to go to Search with its field focused (Mac: View → Search, ⌘F); the shell clears this.
    public var showsSearch = false
    /// A link to act on (a Top Shelf tile: play a title or open its page). The shell takes it once
    /// it is showing and sets this back to nil; until then (signing in, first sync) it waits.
    public var pendingLink: AppLink?

    /// Handles a `orpheum://` URL; false for anything else.
    @discardableResult
    public func open(_ url: URL) -> Bool {
        guard let link = AppLink(url: url) else {
            Self.logger.info("Ignored a link the app doesn't know")
            return false
        }
        pendingLink = link
        return true
    }

    /// The signed-in account's servers and library; nil while signed out.
    public private(set) var library: LibraryModel?
    public let settings: AppSettings

    /// The signed-in session. Work that awaits (e.g. re-checking the token on launch) compares
    /// against it afterwards, so a sign-out in the meantime is never undone.
    private var session: AccountSession?

    private let provider: any AccountProvider
    private let accounts: AccountStore
    /// Where to share the session with integration tests (Debug macOS builds only); nil disables it.
    private let developerSessionDirectory: URL?
    private let makeStore: @Sendable () -> LibraryStore?
    /// Gives a new library its downloads; nil where they aren't offered.
    private let makeDownloads: @MainActor (LibraryModel) -> DownloadManager?
    /// The last account's downloads being erased; the next library waits for it.
    private var downloadsErasing: Task<Void, Never>?
    private let playback: PlaybackFactory
    private var store: LibraryStore?
    private var storeOpening: Task<LibraryStore?, Never>?
    /// The last account's cache being erased; the next library waits for it.
    private var storeErasing: Task<Void, Never>?

    nonisolated static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore")

    /// - Parameters:
    ///   - makeStore: opens the library cache (on first sign-in); nil or a failure uses one in memory.
    public init(provider: any AccountProvider, accounts: AccountStore, developerSessionDirectory: URL? = nil,
                settings: AppSettings? = nil, makeStore: @escaping @Sendable () -> LibraryStore? = { nil },
                makeDownloads: @escaping @MainActor (LibraryModel) -> DownloadManager? = { _ in nil },
                playback: PlaybackFactory = .live) {
        self.provider = provider
        self.accounts = accounts
        self.developerSessionDirectory = developerSessionDirectory
        self.settings = settings ?? AppSettings(store: InMemorySettingsStore())
        self.makeStore = makeStore
        self.makeDownloads = makeDownloads
        self.playback = playback
    }

    /// Creates the library for `session` (replacing any other) and starts it in the background.
    /// The cache is opened off the main thread (SQLite, migrations, maybe a rebuild), so the
    /// launch logo keeps animating meanwhile.
    private func openLibrary(_ session: AccountSession) async {
        if let library, library.session == session { return }
        library?.shutDown()
        library = nil
        guard let store = await openStore() else {
            // Neither the disk cache nor an in-memory one opened: without a cache nothing can show.
            // Never a blank app: say so, with a retry that tries again from scratch.
            ErrorReporter.shared.record(StoreUnavailable(), context: "App.openLibrary", shown: true)
            showAlert(AlertContent(title: "Couldn't Open Your Library",
                                   message: "Orpheum couldn't set up its library on this device. Free some storage, then try again.",
                                   retryTitle: "Try Again", code: "DB-OPEN")) { [weak self] in
                Task { await self?.openLibrary(session) }
            }
            return
        }
        await storeErasing?.value
        await downloadsErasing?.value
        // Signed out, or in as someone else, while the cache opened (a refreshed account keeps its token).
        guard self.session?.token == session.token, library == nil else { return }
        let library = LibraryModel(session: session, provider: provider, store: store, settings: settings, playback: playback)
        if let downloads = makeDownloads(library) { library.attachDownloads(downloads) }
        library.onUnauthorized = { [weak self] in self?.signOut() }
        ImagePipeline.shared.setResolver(forScheme: ArtworkAddress.scheme) { [weak library] url in
            guard let address = ArtworkAddress(url) else { return nil }
            return await library?.imageSource(for: address)
        }
        self.library = library
        Task { await library.start() }
    }

    /// The cache, opened once; concurrent callers share the one open.
    private func openStore() async -> LibraryStore? {
        if let store { return store }
        if let opening = storeOpening { return await opening.value }
        let makeStore = makeStore
        let task = Task.detached(priority: .userInitiated) { makeStore() ?? (try? LibraryStore.inMemory()) }
        storeOpening = task
        let opened = await task.value
        storeOpening = nil
        if store == nil { store = opened }
        return store
    }

    private func closeLibrary() {
        eraseDownloads()
        library?.shutDown()
        library = nil
        settings.clearAccountData()
        // The next account must not see this one's titles.
        eraseStore()
    }

    /// Deletes the signed-in user's downloads: another account or household user may not see what
    /// they kept (and may not have access to it).
    @discardableResult
    private func eraseDownloads() -> Task<Void, Never>? {
        guard let downloads = library?.downloads else { return nil }
        let previous = downloadsErasing
        let task = Task {
            await previous?.value
            await downloads.eraseAll()
        }
        downloadsErasing = task
        return task
    }

    /// Erases the cache once it's open: also one still opening (signed out during the open),
    /// which would otherwise land afterwards with this account's data. Nothing when it was never
    /// opened.
    @discardableResult
    private func eraseStore() -> Task<Void, Never>? {
        guard store != nil || storeOpening != nil else { return nil }
        let previous = storeErasing
        let task = Task { [weak self] in
            await previous?.value
            guard let store = await self?.openStore() else { return }
            // The previous account's titles and watch history must not outlive it: try twice,
            // then tell the user (the next account's sync would otherwise land on top of them).
            do {
                try await store.erase()
            } catch {
                ErrorReporter.shared.record(error, context: "App.eraseStore")
                do {
                    try await store.erase()
                } catch {
                    ErrorReporter.shared.record(error, context: "App.eraseStore.retry", shown: true)
                    self?.showAlert(AlertContent(title: "Couldn't Remove Saved Data",
                                                 message: "Orpheum couldn't clear the previous account's saved library from this device. Try again, or delete and reinstall Orpheum.",
                                                 retryTitle: "Try Again", code: UserMessage.code(for: error))) { [weak self] in
                        self?.eraseStore()
                    }
                }
            }
        }
        storeErasing = task
        return task
    }

    /// Restores the saved account, then re-checks it with the service in the background.
    public func start() async {
        guard phase == .launching else { return }  // one restore, even with several windows
        let saved: AccountSession?
        do {
            // Keychain reads can take a while on Apple TV: off the main thread.
            let accounts = accounts
            saved = try await Task.detached(priority: .userInitiated) { try accounts.load() }.value
        } catch {
            // Signed out below; recorded, as an unexpected sign-out is otherwise a mystery.
            ErrorReporter.shared.record(error, context: "Account.restore")
            saved = nil
        }
        guard let saved else {
            phase = .signedOut
            return
        }
        session = saved
        phase = .signedIn(saved.account)
        // The library opens alongside the account check (which may take a while, or time out offline).
        Task { await openLibrary(saved) }
        do {
            let account = try await provider.refresh(saved)
            // The user may have signed out, or in as someone else, while we waited.
            guard session == saved else { return }
            let refreshed = AccountSession(account: account, token: saved.token)
            session = refreshed
            do {
                try accounts.save(refreshed)
            } catch {
                // The saved copy keeps the older account details; the token is unchanged.
                ErrorReporter.shared.record(error, context: "Account.saveRefreshed")
            }
            exportDeveloperSession(refreshed)
            phase = .signedIn(account)
        } catch MediaError.unauthorized {
            guard session == saved else { return }
            Self.logger.info("Saved sign-in was rejected; signing out")
            signOut()
        } catch {
            // Offline or the service is unavailable: keep the saved account and carry on.
            Self.logger.info("Couldn't verify the saved account: \(String(describing: error), privacy: .public)")
        }
    }

    public func beginSignIn() {
        let model = SignInModel(provider: provider) { [weak self] session in
            self?.completeSignIn(session)
        }
        signIn = model
        model.start()
    }

    public func signOut() {
        session = nil
        closeLibrary()
        // Another account may sign in on this device next.
        Task { await ImagePipeline.shared.removeAll() }
        signIn?.cancel()
        signIn = nil
        if let developerSessionDirectory { DeveloperSession.remove(from: developerSessionDirectory) }
        do {
            try accounts.clear()
        } catch {
            ErrorReporter.shared.record(error, context: "Account.signOut", shown: true)
            alert = AlertContent(title: "Keychain Problem", message: "Couldn't remove your sign-in from the Keychain.",
                                 code: UserMessage.code(for: error))
        }
        phase = .signedOut
    }

    // MARK: Household users (Plex Home)

    /// The account's household members; empty without a household. Errors are the backend's.
    public func homeUsers() async throws -> [HomeUser] {
        guard let session else { return [] }
        return try await provider.homeUsers(for: session)
    }

    /// The signed-in user is this household member: by account ID, or by name when the backend
    /// gave no account ID (the switch ID is a different key).
    public func isCurrentUser(_ user: HomeUser) -> Bool {
        guard case let .signedIn(account) = phase else { return false }
        if let accountID = user.accountID { return accountID == account.id }
        return account.displayName == user.name || account.username == user.name
    }

    /// Becomes `user` (their PIN when `user.isProtected`). Their watch history and libraries differ,
    /// so the cache is erased and rebuilt for them. Throws `MediaError.wrongPIN` for a wrong PIN;
    /// on any failure the current user stays signed in.
    public func switchUser(to user: HomeUser, pin: String?) async throws {
        guard let current = session else { return }
        let switched = try await provider.switchUser(to: user, pin: pin, from: current)
        guard session == current else { return }  // signed out meanwhile
        eraseDownloads()
        library?.shutDown()
        library = nil
        settings.clearAccountData()
        await eraseStore()?.value
        session = switched
        do {
            try accounts.save(switched)
        } catch {
            ErrorReporter.shared.record(error, context: "Account.switchUser.save", shown: true)
            alert = AlertContent(title: "Keychain Problem",
                                 message: "Switched user, but couldn't save it to the Keychain. Orpheum will open as the previous user next time.",
                                 code: UserMessage.code(for: error))
        }
        exportDeveloperSession(switched)
        phase = .signedIn(switched.account)
        await openLibrary(switched)
    }

    private func completeSignIn(_ session: AccountSession) {
        self.session = session
        do {
            try accounts.save(session)
        } catch {
            // Still signed in for this session; it just won't survive a relaunch.
            ErrorReporter.shared.record(error, context: "Account.signIn.save", shown: true)
            alert = AlertContent(title: "Keychain Problem",
                                 message: "Signed in, but couldn't save your sign-in to the Keychain. You'll need to sign in again next time.",
                                 code: UserMessage.code(for: error))
        }
        exportDeveloperSession(session)
        signIn = nil
        phase = .signedIn(session.account)
        Task { await openLibrary(session) }
    }

    private func exportDeveloperSession(_ session: AccountSession) {
        guard let developerSessionDirectory, let identifier = try? accounts.clientIdentifier() else { return }
        DeveloperSession.export(
            DeveloperSession(token: session.token, clientIdentifier: identifier, username: session.account.username),
            to: developerSessionDirectory
        )
    }
}

/// Neither the disk cache nor an in-memory one could be opened.
struct StoreUnavailable: Error, DiagnosticCoded {
    var diagnosticCode: String { "DB-OPEN" }
}
