import DesignSystem
import Foundation
@_exported import LibraryStore
import MediaCore
import Observation
import os

/// The signed-in account's servers and the library cache, for the UI.
///
/// Every server the account can use is connected at once (multi-server decision); browsing reads
/// the merged cache, which shows immediately (even offline) while servers connect and sync in the
/// background (`SyncCoordinator`). Screens re-read the cache when `revision` changes.
@MainActor
@Observable
public final class LibraryModel {
    public struct Server: Identifiable, Equatable, Sendable {
        public let id: String
        public var name: String
        public var owned: Bool
        public var status: Status
    }

    public enum Status: Equatable, Sendable {
        case connecting
        case online(ServerConnection.Kind?)
        /// Couldn't connect; the message says why. Its cached libraries still browse.
        case unavailable(String)
    }

    /// Why a server couldn't connect, for screens that explain it (setup, settings).
    public enum ConnectionProblem: Equatable, Sendable {
        /// None of its addresses answered.
        case unreachable
        /// The server only streams on its own network to this account (needs Plex Pass or a
        /// Remote Watch Pass, in Plex's case).
        case remoteStreamingNotAllowed
        case other
    }

    public private(set) var servers: [Server] = []
    /// Servers that failed to connect, by server ID. Cleared when a server connects.
    public private(set) var problems: [String: ConnectionProblem] = [:]
    /// Whether the account's servers have been listed, or why they couldn't be. Until then
    /// `servers` holds only those cached from the last launch (none the first time).
    public enum ServerListing: Equatable, Sendable {
        case pending
        case listed
        case failed(String)
    }
    public private(set) var serverListing: ServerListing = .pending
    /// True once every known server has either connected or failed (the first time). With no
    /// servers, once the list came back (empty: the account has none) or failed.
    public var hasSettled: Bool {
        if servers.isEmpty { return serverListing != .pending }
        return servers.allSatisfy { if case .connecting = $0.status { false } else { true } }
    }
    /// Every cached library, in server order.
    public private(set) var libraries: [Library] = []
    /// Watch (movies and shows) or Listen (music): one at a time, the last one used at launch.
    public private(set) var mode: AppMode
    /// A switch is under way: the logo covers the app while the old mode closes and the new one loads.
    public private(set) var isSwitchingMode = false
    /// Bumped whenever the cache changes (a sync, a watch-state change): screens re-read on it.
    public private(set) var revision = 0
    /// The title being played, if any; the app shows the player over everything while it is set.
    public private(set) var nowPlaying: PlayerModel?
    /// Music: its queue and player, alongside browsing; paused while a video plays.
    public private(set) var music: MusicPlayer!
    /// Every server's playlists and their edits.
    public private(set) var playlists: PlaylistsModel!
    /// Titles kept on this device; nil where downloads aren't offered (Apple TV) or couldn't be set up.
    public internal(set) var downloads: DownloadManager?
    /// The downloaded titles, with every show, season, album and artist holding one (badges, the
    /// Downloaded filter, what plays without a server).
    public internal(set) var downloadedIDs: Set<ItemID> = []
    /// An error for the UI to show as an alert.
    public var alert: AlertContent?
    /// What the alert's retry button does, for the alert it was shown with (`showAlert`).
    private var alertRetry: (alertID: UUID, action: @MainActor () -> Void)?

    /// Shows `content`; with `retry`, its retry button (`AlertContent.retryTitle`) runs it.
    public func showAlert(_ content: AlertContent, retry: (@MainActor () -> Void)? = nil) {
        alert = content
        alertRetry = retry.map { (content.id, $0) }
    }

    /// The retry for the alert showing now; nil when it has none (no retry button then).
    public var alertRetryAction: (@MainActor () -> Void)? {
        guard let alertRetry, let alert, alertRetry.alertID == alert.id else { return nil }
        return alertRetry.action
    }

    public let sync: SyncCoordinator
    public let store: LibraryStore
    /// Home's rows: loaded from the cache in `start()` (while the launch logo shows) and again on
    /// every cache change, so Home has its content the moment it appears, and keeps it across tabs.
    public let home: HomeModel
    /// The Music tab's home. Read when the tab shows (and on cache changes while it does), and its
    /// listening rows again whenever a song finishes.
    public let musicHome: MusicHomeModel
    public let settings: AppSettings
    /// Connection speed per server, shared by every title played (Auto quality).
    let network: NetworkEstimates
    /// Apple TV: Home's first rows on the Home Screen's top row.
    let topShelf: TopShelfPublisher

    let session: AccountSession
    private let provider: any AccountProvider
    let playback: PlaybackFactory
    private var mediaServers: [String: MediaServer] = [:]
    private var backends: [String: any MediaServerBackend] = [:]
    private var connecting: [String: Task<any MediaServerBackend, Error>] = [:]
    /// How long the network must stay put before servers are checked again: one change arrives
    /// as several path updates (Wi-Fi going, cellular coming, a VPN reconnecting).
    var networkSettleDelay: Duration = .seconds(1)
    /// Waits before asking again after a network failure (server list or a connection), one per
    /// retry. The first attempts after sign-in or launch often fail and then succeed a moment
    /// later: the Local Network permission prompt is still up, DNS for the server's address is
    /// cold, or the server is waking from sleep.
    var networkRetryDelays: [Duration] = [.seconds(1), .seconds(3)]
    private var networkCheck: Task<Void, Never>?
    /// Called when the account's sign-in is rejected (the app signs out).
    var onUnauthorized: @MainActor () -> Void = {}
    private var started = false
    /// Browse grids by scope, so a tab shows its last contents (and sort/filter) at once on return.
    @ObservationIgnored var browseModels: [String: BrowseModel] = [:]
    /// Full details (versions with their streams) fetched lately, by title pages and plays: a play
    /// asks the TV for the video's mode from these at once, before its own request returns.
    @ObservationIgnored private var recentDetails: [ItemID: MediaItemDetail] = [:]
    nonisolated static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Library")

    init(session: AccountSession, provider: any AccountProvider, store: LibraryStore, settings: AppSettings,
         playback: PlaybackFactory, syncPolicy: SyncCoordinator.Policy = .init(),
         topShelf: TopShelfPublisher = .shared) {
        self.session = session
        self.provider = provider
        self.store = store
        self.settings = settings
        self.playback = playback
        network = NetworkEstimates(watchesNetwork: playback.watchesNetwork)
        sync = SyncCoordinator(store: store, policy: syncPolicy)
        home = HomeModel(store: store)
        musicHome = MusicHomeModel(store: store)
        mode = settings.mode
        self.topShelf = topShelf
        sync.didChange = { [weak self] _ in self?.cacheChanged() }
        music = MusicPlayer(library: self, makeOutput: playback.makeMusicOutput)
        playlists = PlaylistsModel(
            store: store,
            backend: { [weak self] serverID in
                guard let self else { throw MediaError.serverUnreachable }
                guard let playlists = try await backend(for: serverID).playlists else { throw MediaError.unsupported }
                return playlists
            },
            leaves: { [weak self] item in
                switch item.type {
                case .track, .movie, .episode: [item]
                // Only for showing what an add will hold; the server is sent the album or artist
                // itself, so a failure here costs only the preview.
                case .album, .artist: (try? await self?.music.tracks(of: item)) ?? []
                default: []
                }
            },
            play: { [weak self] songs, index, shuffled in self?.music.play(songs, startingAt: index, shuffled: shuffled) }
        )
    }

    /// Shows the cache, then fetches the server list and connects to every server (each syncs as it
    /// connects). Safe to call more than once.
    public func start() async {
        guard !started else { return }
        started = true
        let warmUp = playback.warmUp
        Task.detached(priority: .utility) { await warmUp() }
        // First, so downloaded titles play at once, with or without a network.
        await downloads?.start()
        servers = settings.knownServers.map { Server(id: $0.id, name: $0.name, owned: $0.owned, status: .connecting) }
        async let homeLoaded: Void = reloadHome(for: mode)
        async let playlistsLoaded: Void = playlists.reload()
        await reloadLibraries()
        await homeLoaded
        await playlistsLoaded
        publishTopShelf()
        network.onChange = { [weak self] reachable in self?.networkChanged(reachable: reachable) }
        await refreshServers()
        sync.startPeriodic { [weak self] in self?.connectedBackends ?? [] }
    }

    /// Stops background work (sign-out).
    func shutDown() {
        sync.cancelAll()
        connecting.values.forEach { $0.cancel() }
        connecting = [:]
        backends = [:]
        nowPlaying?.closeWithoutReporting()
        nowPlaying = nil
        music.stop()
        let topShelf = topShelf
        Task { await topShelf.clear() }
    }

    /// Fetches the account's servers again and connects to any not yet connected.
    public func refreshServers() async {
        let list: [MediaServer]
        do {
            let provider = provider, session = session
            list = try await Self.retryingNetworkFailures(delays: networkRetryDelays) {
                try await provider.servers(for: session)
            }
        } catch is CancellationError {
            return
        } catch MediaError.unauthorized {
            onUnauthorized()
            return
        } catch {
            Self.logger.error("Couldn't list servers: \(String(describing: error), privacy: .public)")
            let message = UserMessage.for(error, service: provider.displayName)
            serverListing = .failed(message)
            for index in servers.indices where backends[servers[index].id] == nil {
                servers[index].status = .unavailable(message)
            }
            return
        }
        serverListing = .listed

        // Servers no longer shared with the account leave the cache.
        let ids = Set(list.map(\.id))
        let cached = Set(libraries.map(\.serverID)).union(servers.map(\.id))
        for gone in cached.subtracting(ids) {
            sync.forget(gone)
            backends[gone] = nil
            do {
                try await store.removeServer(gone)
            } catch {
                // Its titles stay in the cache until the next launch tries again.
                ErrorReporter.shared.record(error, context: "Library.removeServer")
            }
        }

        mediaServers = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        settings.knownServers = list.map { KnownServer(id: $0.id, name: $0.name, owned: $0.owned) }
        servers = list.map { server in
            let status: Status = backends[server.id].map { .online($0.connectionKind) } ?? .connecting
            return Server(id: server.id, name: server.name, owned: server.owned, status: status)
        }
        await reloadLibraries()
        for server in list where backends[server.id] == nil && connecting[server.id] == nil {
            _ = connect(server)
        }
    }

    /// The client for a server, connecting first if needed. Throws `MediaError` when it can't.
    public func backend(for serverID: String) async throws -> any MediaServerBackend {
        if let backend = backends[serverID] { return backend }
        if let task = connecting[serverID] { return try await task.value }
        guard let server = mediaServers[serverID] else { throw MediaError.serverUnreachable }
        return try await connect(server).value
    }

    /// Already-connected servers only (for images, which must not wait).
    public func connectedBackend(for serverID: String) -> (any MediaServerBackend)? { backends[serverID] }

    /// Keeps `detail` for `recentDetail` (the last 50 titles).
    func remember(_ detail: MediaItemDetail) {
        if recentDetails.count >= 50, recentDetails[detail.item.id] == nil { recentDetails.removeAll(keepingCapacity: true) }
        recentDetails[detail.item.id] = detail
    }

    /// The title's full detail if a title page or a play fetched it lately.
    func recentDetail(_ id: ItemID) -> MediaItemDetail? { recentDetails[id] }

    var connectedBackends: [any MediaServerBackend] { Array(backends.values) }

    public func serverName(_ serverID: String) -> String? {
        servers.first { $0.id == serverID }?.name
    }

    /// A resized image from the item's server, as a stable address (`ArtworkAddress`) that
    /// `ImagePipeline` resolves with `imageSource(for:)`.
    public func imageURL(_ image: ImageRef?, serverID: String, width: Int, height: Int) -> URL? {
        guard let image else { return nil }
        return ArtworkAddress(serverID: serverID, image: image, width: width, height: height).url
    }

    /// Where to fetch an image the caches don't hold: the copy kept with a download, else its
    /// server once connected. Never starts a connection (a grid of posters would start one
    /// each); images that fail meanwhile load again when the server connects (`ImageSources`).
    func imageSource(for address: ArtworkAddress) async -> URL? {
        if let file = downloads?.artworkFile(for: address.image, serverID: address.serverID) { return file }
        let backend: (any MediaServerBackend)?
        if let connected = backends[address.serverID] {
            backend = connected
        } else {
            backend = try? await connecting[address.serverID]?.value
        }
        return backend?.imageURL(for: address.image, width: address.width, height: address.height)
    }

    /// "Sync Now": re-lists every connected server, and retries the ones that are unavailable.
    public func syncNow() {
        for backend in backends.values { sync.sync(backend, force: true) }
        for server in mediaServers.values where backends[server.id] == nil && connecting[server.id] == nil {
            _ = connect(server)
        }
        if mediaServers.isEmpty { Task { await refreshServers() } }
    }

    /// The app came back to the foreground: servers that couldn't be reached are tried again
    /// (one may have woken, or the network changed while the app was away).
    public func appBecameActive() {
        sync.syncStale(connectedBackends)
        recheckServers(includingConnected: false)
    }

    /// The device's network changed. With none left every server is unavailable at once (only
    /// downloads play); otherwise, once it settles, every server is checked again: one may answer
    /// at another address (home Wi-Fi to cellular), stop answering, or come back.
    func networkChanged(reachable: Bool) {
        networkCheck?.cancel()
        guard reachable else {
            Self.logger.info("No network: servers are unavailable until it's back")
            for server in servers {
                backends[server.id] = nil
                setStatus(.unavailable(Self.noNetworkMessage), for: server.id)
            }
            return
        }
        let delay = networkSettleDelay
        networkCheck = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, started else { return }
            Self.logger.info("Network changed: checking servers again")
            recheckServers(includingConnected: true)
        }
    }

    static let noNetworkMessage = "This device isn't connected to a network."

    /// Connects again to servers that are unavailable and, with `includingConnected`, those that
    /// are connected. A connected one stays in use, and shown online, until the new answer comes.
    private func recheckServers(includingConnected: Bool) {
        guard started else { return }
        if mediaServers.isEmpty || serverListing != .listed {
            Task { await refreshServers() }
            return
        }
        for server in mediaServers.values where connecting[server.id] == nil {
            guard includingConnected || backends[server.id] == nil else { continue }
            _ = connect(server, quietly: true)
        }
    }

    /// The app is no longer showing: a playing video pauses (and reports where it stopped).
    public func appEnteredBackground() {
        nowPlaying?.pauseForBackground()
    }

    /// Deletes the cache and syncs everything again.
    public func rebuildCache() async {
        do {
            try await store.erase()
        } catch {
            ErrorReporter.shared.record(error, context: "Library.rebuildCache", shown: true)
            showAlert(AlertContent(title: "Couldn't Clear the Cache", message: "Please try again.", retryTitle: "Try Again",
                                   code: UserMessage.code(for: error))) { [weak self] in
                Task { await self?.rebuildCache() }
            }
            return
        }
        cacheChanged()
        for backend in backends.values { sync.sync(backend, force: true) }
    }

    // MARK: Playback

    /// Opens the player for `request`; `nowPlaying` is set until the player closes.
    public func play(_ request: PlayRequest) {
        AppLog.signposter.emitEvent("Play tapped")
        nowPlaying?.closeWithoutReporting()
        music.yieldToVideo()
        let player = PlayerModel(request: request, library: self)
        nowPlaying = player
        Task { await player.start() }
    }

    func playerDidClose(_ player: PlayerModel) {
        if nowPlaying === player {
            nowPlaying = nil
            music.videoDidClose()
        }
    }

    // MARK: Cache

    func cacheChanged() {
        revision += 1
        Task { await reloadLibraries() }
        Task {
            await home.reload()
            publishTopShelf()
        }
        if mode == .listen {
            Task { await musicHome.reload() }
        }
        Task { await playlists.reload() }
    }

    /// Continue Watching (with next episodes), as Home shows it, for the Top Shelf. Artwork needs the
    /// item's server connected; until then a tile has none, and the next cache change fills it in.
    func publishTopShelf() {
        guard topShelf.isAvailable else { return }
        let kinds: [HomeModel.Row.Kind] = [.continueWatching]
        let sections = home.rows.filter { kinds.contains($0.kind) }.map { row in
            TopShelfPublisher.Section(title: row.title, entries: row.items.prefix(TopShelfPublisher.itemsPerSection).map { item in
                // 16:9 art: an episode's still, a movie's backdrop.
                let art = item.type == .episode ? (item.primaryImage ?? item.backdrop) : (item.backdrop ?? item.primaryImage)
                let title = item.type == .episode
                    ? [item.grandparentTitle, ItemText.episodeLabel(item)].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · ")
                    : item.title
                return TopShelfPublisher.Entry(item: item, title: title.isEmpty ? item.title : title,
                                               imageURL: imageURL(art, serverID: item.id.serverID, width: 1280, height: 720))
            })
        }
        let topShelf = topShelf
        Task { await topShelf.publish(sections) }
    }

    /// The grid for a library scope, kept for the session (`key` names the scope).
    public func browseModel(_ key: String, scope: @autoclosure () -> LibraryFilter, perTypeLimit: Int? = nil,
                            needsSearchText: Bool = false) -> BrowseModel {
        if let model = browseModels[key] { return model }
        let model = BrowseModel(scope: scope(), store: store, perTypeLimit: perTypeLimit, needsSearchText: needsSearchText)
        model.downloadedItems = downloadedIDs
        browseModels[key] = model
        return model
    }

    // MARK: Watch and Listen

    /// The modes the account has libraries for (none until the libraries are read).
    public var availableModes: [AppMode] {
        let types = Set(libraries.map(\.type))
        return AppMode.allCases.filter { mode in
            switch mode {
            case .watch: types.contains(.movie) || types.contains(.show)
            case .listen: types.contains(.artist)
            }
        }
    }

    /// Switches between Watch and Listen (`target` nil: the other one). What's playing fades out
    /// and stops, the new mode's home is read, and the mode changes no sooner than
    /// `minimumDuration` after the start, the time the logo covering the switch is shown for.
    public func switchMode(to target: AppMode? = nil, minimumDuration: Duration = .zero) async {
        let target = target ?? mode.other
        guard target != mode, !isSwitchingMode else { return }
        isSwitchingMode = true
        let clock = ContinuousClock()
        let started = clock.now
        nowPlaying?.close()
        music.showsNowPlaying = false
        await music.fadeOutAndStop()
        await reloadHome(for: target)
        let remaining = minimumDuration - (clock.now - started)
        if remaining > .zero { try? await Task.sleep(for: remaining) }
        mode = target
        settings.mode = target
        isSwitchingMode = false
    }

    private func reloadHome(for mode: AppMode) async {
        switch mode {
        case .watch: await home.reload()
        case .listen: await musicHome.reload()
        }
    }

    /// The mode in use has no libraries (they were removed, or another user has none): use the
    /// other. Only once the libraries are known.
    private func keepModeAvailable() {
        let available = availableModes
        guard !available.isEmpty, !available.contains(mode), let other = available.first else { return }
        mode = other
        settings.mode = other
        Task { await reloadHome(for: other) }
    }

    private func reloadLibraries() async {
        do {
            let all = try await store.libraries()
            // Server order follows the account's list; unknown servers last.
            let order = Dictionary(servers.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            libraries = all.enumerated().sorted { lhs, rhs in
                (order[lhs.element.serverID] ?? .max, lhs.offset) < (order[rhs.element.serverID] ?? .max, rhs.offset)
            }.map(\.element)
            keepModeAvailable()
        } catch {
            Self.logger.error("Couldn't read libraries: \(String(describing: error), privacy: .public)")
        }
    }

    /// - Parameter quietly: a check again: the server keeps its status (no dimming lifted and put
    ///   back, no "Connecting…") until the answer.
    private func connect(_ server: MediaServer, quietly: Bool = false) -> Task<any MediaServerBackend, Error> {
        if let task = connecting[server.id] { return task }
        if !quietly { setStatus(.connecting, for: server.id) }
        let provider = provider, session = session, delays = networkRetryDelays
        // The server keeps its status ("Connecting…" on setup) through the retries.
        let task = Task {
            try await Self.retryingNetworkFailures(delays: delays) { try await provider.connect(to: server, session: session) }
        }
        connecting[server.id] = task
        Task {
            do {
                let backend = try await task.value
                guard connecting[server.id] == task else { return }
                connecting[server.id] = nil
                backends[server.id] = backend
                problems[server.id] = nil
                setStatus(.online(backend.connectionKind), for: server.id)
                ImageSources.shared.changed()
                sync.sync(backend)
            } catch {
                guard connecting[server.id] == task else { return }
                connecting[server.id] = nil
                if error is CancellationError { return }
                Self.logger.info("Couldn't connect to a server: \(String(describing: error), privacy: .public)")
                backends[server.id] = nil
                problems[server.id] = Self.problem(for: error)
                setStatus(.unavailable(UserMessage.alert(for: error, serverName: server.name).message), for: server.id)
            }
        }
        return task
    }

    /// Runs `operation`, and again after each delay while it fails for want of a network answer.
    /// Anything else (a refused sign-in, remote streaming not allowed) fails at once.
    nonisolated static func retryingNetworkFailures<T: Sendable>(
        delays: [Duration], _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        for delay in delays {
            do {
                return try await operation()
            } catch {
                guard problem(for: error) == .unreachable else { throw error }
                logger.info("Network failure, trying again: \(String(describing: error), privacy: .public)")
                try await Task.sleep(for: delay)
            }
        }
        return try await operation()
    }

    nonisolated static func problem(for error: Error) -> ConnectionProblem {
        if error is URLError { return .unreachable }
        guard let error = error as? MediaError else { return .other }
        if error == .remoteStreamingNotAllowed { return .remoteStreamingNotAllowed }
        return error.isConnectivity ? .unreachable : .other
    }

    private func setStatus(_ status: Status, for serverID: String) {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else { return }
        servers[index].status = status
    }
}

/// What to play: an item, optionally a version of it and a start position.
public struct PlayRequest: Sendable, Equatable {
    public var item: ItemID
    /// `MediaVersion.id`; nil: the first version.
    public var versionID: String?
    /// nil: resume from the saved position (`PlaybackSession.resumePosition`).
    public var startAt: TimeInterval?
    /// The item as already listed, played as is instead of being looked up again. For extras:
    /// Plex's online trailers come with their stream but aren't library items, so looking one up
    /// by its key answers 404.
    public var known: MediaItem?

    public init(item: ItemID, versionID: String? = nil, startAt: TimeInterval? = nil) {
        self.item = item
        self.versionID = versionID
        self.startAt = startAt
    }

    /// A trailer or other extra, from the title's detail.
    public init(extra: MediaItem) {
        self.init(item: extra.id)
        known = extra
    }
}
