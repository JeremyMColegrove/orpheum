import DesignSystem
import Foundation
import LibraryStore
import MediaCore
import Observation
import os

/// Every server's playlists, and every edit to them (decisions.md, "Playlists: the model").
///
/// Edits show at once: each playlist opened or edited keeps the entries the server last
/// confirmed (`base`) and the edits still on their way (`pending`); what's shown is the base
/// with the pending edits applied. One playlist's edits go to the server one at a time, in order.
/// A failed edit is dropped, which undoes it on screen without touching the ones after it, and
/// an alert says why. What's shown is also saved to the store (`saveEntries`), so membership,
/// rows and other screens see it, and an older sync can't overwrite it.
///
/// Songs added here have a stand-in entry ID until the server gives them theirs; later edits
/// naming the stand-in are sent with the real one.
@MainActor
@Observable
public final class PlaylistsModel {
    /// A short confirmation for a toast: "Added to “Road Trip”", "Removed from “Road Trip”".
    public struct Notice: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let message: String
        /// Songs went out of a playlist (the toast shows a minus rather than a tick).
        public let isRemoval: Bool
    }

    /// One playlist an "Add to Playlist" picker offers.
    public struct Choice: Identifiable, Equatable, Sendable {
        public var id: PlaylistID { playlist.id }
        public let playlist: Playlist
        /// It already holds everything being added: shown greyed out (the server can't hold a
        /// song twice, so adding would do nothing).
        public let alreadyHoldsAll: Bool
    }

    /// Every playlist, in `order`.
    public private(set) var playlists: [Playlist] = []
    /// Music playlists, most recently played first: the Music home's row.
    public private(set) var recent: [Playlist] = []
    public private(set) var hasLoaded = false
    /// The order of `playlists` (the Playlists section's sort menu).
    public var order: PlaylistOrder = .recentlyPlayed {
        didSet { if order != oldValue { Task { await reload() } } }
    }
    /// The entries shown for each playlist opened or edited; nil until they're known.
    public private(set) var entries: [PlaylistID: [PlaylistEntry]] = [:]
    /// Playlists being fetched again from the server (opening one).
    public private(set) var refreshing: Set<PlaylistID> = []
    /// The latest confirmation, for a toast; the UI clears it when the toast goes.
    public var notice: Notice?
    public var alert: AlertContent?
    /// The last read of the saved playlists failed; the Playlists screen says so with Try Again
    /// (instead of loading placeholders forever). Nil once a read works.
    public private(set) var loadError: AlertContent?

    static let recentLimit = 20
    static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Playlists")

    private let store: LibraryStore
    private let librarySync: LibrarySync
    private let backend: @MainActor (String) async throws -> any PlaylistBackend
    private let leaves: @MainActor (MediaItem) async -> [MediaItem]
    private let playSongs: @MainActor ([MediaItem], Int?, Bool) -> Void
    private let now: @Sendable () -> Date

    private var states: [PlaylistID: EditState] = [:]
    /// The playlist's fields as last confirmed (by the server or the store).
    private var confirmed: [PlaylistID: Playlist] = [:]
    /// Fields edited here and not yet confirmed (renames).
    private var fieldEdits: [PlaylistID: Playlist] = [:]
    /// Playlists deleted here, hidden while the server is asked.
    private var deleting: Set<PlaylistID> = []
    /// Each playlist's line of server calls: the last one queued, and how many are queued.
    private var tails: [PlaylistID: Task<Void, Never>] = [:]
    private var queued: [PlaylistID: Int] = [:]
    private var saving: Task<Void, Never>?
    private var nextToken = 0

    /// - Parameters:
    ///   - backend: the playlists of a server (connecting to it if needed).
    ///   - leaves: what an item stands for in a playlist: a song, movie or episode itself, an
    ///     album's or artist's songs (from the cache when it has them).
    ///   - play: plays songs from an index (nil: shuffled from a random one), shuffled or not.
    init(store: LibraryStore,
         backend: @escaping @MainActor (String) async throws -> any PlaylistBackend,
         leaves: @escaping @MainActor (MediaItem) async -> [MediaItem],
         play: @escaping @MainActor ([MediaItem], Int?, Bool) -> Void,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        librarySync = LibrarySync(store: store, now: now)
        self.backend = backend
        self.leaves = leaves
        playSongs = play
        self.now = now
    }

    // MARK: Reading

    /// Reads the lists again from the store (after a sync, or a change of order). Playlists
    /// opened here without edits on their way take the store's entries too.
    public func reload() async {
        do {
            let all = try await store.playlists(order: order)
            let recent = try await store.playlists(kind: .audio, order: .recentlyPlayed, limit: Self.recentLimit + deleting.count)
            for playlist in all { confirmed[playlist.id] = playlist }
            playlists = all.filter { !deleting.contains($0.id) }.map(shown)
            self.recent = Array(recent.filter { !deleting.contains($0.id) }.map(shown).prefix(Self.recentLimit))
            hasLoaded = true
            if loadError != nil { loadError = nil }
            for id in states.keys where isIdle(id) {
                if let saved = try await store.entries(of: id), isIdle(id) {
                    states[id]?.base = saved
                    publish(id)
                } else if try await store.playlist(id) == nil, isIdle(id) {
                    forget(id)
                }
            }
        } catch {
            ErrorReporter.shared.record(error, context: "Playlists.reload", shown: playlists.isEmpty)
            loadError = .forError(error)
            hasLoaded = true
        }
    }

    public func playlist(_ id: PlaylistID) -> Playlist? {
        guard !deleting.contains(id) else { return nil }
        return confirmed[id].map(shown)
    }

    /// Shows the playlist's entries: the store's at once, then the server's when they were never
    /// fetched, or always for a smart playlist (the server refills those without saying).
    public func open(_ id: PlaylistID) async {
        if states[id] == nil, let saved = try? await store.entries(of: id), states[id] == nil {
            states[id] = EditState(base: saved)
            publish(id)
        }
        if confirmed[id] == nil, let saved = try? await store.playlist(id) { confirmed[id] = saved }
        let smart = confirmed[id]?.isSmart ?? false
        guard states[id] == nil || smart else { return }
        await fetch(id)
    }

    /// Fetches the playlist's entries from the server now (pull to refresh).
    public func refresh(_ id: PlaylistID) async {
        await fetch(id)
    }

    /// Fetches the entries and shows them when no edit is on its way. Returns them (nil when it
    /// couldn't, or a fetch was already running).
    @discardableResult
    private func fetch(_ id: PlaylistID) async -> [PlaylistEntry]? {
        guard !refreshing.contains(id) else { return nil }
        refreshing.insert(id)
        defer { refreshing.remove(id) }
        do {
            let fetched = try await librarySync.refreshEntries(of: id, backend: backend(id.serverID))
            if let playlist = try await store.playlist(id) { confirmed[id] = playlist }
            if isIdle(id) {
                if states[id] == nil { states[id] = EditState(base: fetched) } else { states[id]?.base = fetched }
                publish(id)
            }
            await reloadLists()
            return fetched
        } catch MediaError.notFound {
            forget(id)
            await reloadLists()
        } catch {
            // The saved copy (if any) stays on screen; say so only when there's nothing to show.
            if states[id] == nil { alert = .forError(error, serverName: nil) }
            Self.logger.info("Couldn't fetch a playlist: \(String(describing: error), privacy: .public)")
        }
        return nil
    }

    /// The playlists `items` can go in (same server, right kind, not smart), most recently
    /// changed first, each saying whether it already holds all of them. Throws when the saved
    /// playlists can't be read (the sheet says so, rather than "No playlists yet").
    public func choices(for items: [MediaItem]) async throws -> [Choice] {
        guard let first = items.first, let kind = Playlist.Kind(for: first.type) else { return [] }
        let candidates = try await store.playlists(kind: kind, serverID: first.id.serverID, order: .recentlyUpdated)
        let open = candidates.filter { playlist in
            !deleting.contains(playlist.id) && items.allSatisfy { playlist.rejection(for: $0) == nil }
        }
        var wanted = Set<ItemID>()
        for item in items { wanted.formUnion(await leaves(item).map(\.id)) }
        let held: [PlaylistID: Int]
        do {
            held = try await store.playlistMembership(of: Array(wanted))
        } catch {
            // Only the "Already added" marks go without; adding still works (the server skips repeats).
            ErrorReporter.shared.record(error, context: "Playlists.membership")
            held = [:]
        }
        return open.map { playlist in
            Choice(playlist: shown(playlist), alreadyHoldsAll: !wanted.isEmpty && held[playlist.id, default: 0] >= wanted.count)
        }
    }

    // MARK: Playing

    /// Plays a music playlist from `entry` (nil: the start, or a random one when shuffled).
    public func play(_ id: PlaylistID, from entry: PlaylistEntryID? = nil, shuffled: Bool = false) async {
        if entries[id] == nil { await open(id) }
        let shown = entries[id] ?? []
        let songs = shown.filter { $0.item.type == .track }
        guard !songs.isEmpty else {
            // A failed fetch has already said why; otherwise the playlist really is empty (or
            // still loading from a fetch already under way).
            if alert == nil {
                alert = entries[id] == nil
                    ? AlertContent(title: "Still Loading", message: "This playlist is still loading. Try again in a moment.", code: "PL-BUSY")
                    : AlertContent(title: "Nothing to Play", message: "This playlist has no songs.", code: "PL-EMPTY")
            }
            return
        }
        let index = entry.flatMap { entry in songs.firstIndex { $0.id == entry } } ?? (shuffled ? nil : 0)
        playSongs(songs.map(\.item), index, shuffled)
        do {
            try await store.markPlaylistPlayed(id, at: now())
        } catch {
            ErrorReporter.shared.record(error, context: "Playlists.markPlayed")   // only the Recent order goes stale
        }
        await reloadLists()
    }

    // MARK: Editing entries

    /// Adds `items` (songs, albums, artists; movies, episodes…) to the end of `playlist`. Items
    /// already in it are skipped by the server; the notice says how many went in, unless
    /// `announces` is false (Add Songs, where each song's own tick confirms it).
    public func add(_ items: [MediaItem], to id: PlaylistID, announces: Bool = true) async {
        guard let playlist = playlist(id) else {
            // Deleted (here or elsewhere) between choosing it and the add.
            alert = AlertContent(title: "Playlist Deleted", message: "This playlist is no longer there, so nothing was added.", code: "PL-GONE")
            return
        }
        if items.isEmpty { return fail(PlaylistRejection.noItems) }
        if let rejection = items.lazy.compactMap(playlist.rejection(for:)).first { return fail(rejection) }
        guard await prepare(id) else { return }
        var optimistic: [PlaylistEntry] = []
        var seen = Set((entries[id] ?? []).map(\.item.id))
        for item in items {
            for leaf in await leaves(item) where seen.insert(leaf.id).inserted {
                optimistic.append(PlaylistEntry(id: Self.standIn(), item: leaf))
            }
        }
        enqueue(.add(items: items, entries: optimistic, announces: announces), in: id)
    }

    /// Removes entries; the notice says how many went.
    public func remove(_ entryIDs: [PlaylistEntryID], from id: PlaylistID) async {
        guard playlist(id) != nil, !entryIDs.isEmpty, await prepare(id) else { return }
        if let rejection = editRejection(id) { return fail(rejection) }
        let shown = entries[id] ?? []
        let wanted = Set(entryIDs.map { resolve($0, in: id) })
        let removed = shown.filter { wanted.contains($0.id) }
        guard !removed.isEmpty else { return }
        enqueue(.remove(removed.map(\.id)), in: id)
        let name = playlist(id)?.title ?? ""
        let noun = removed.count == 1 ? "" : " \(removed.count) \(noun(for: id, count: removed.count))"
        notice = Notice(id: UUID(), message: "Removed\(noun) from “\(name)”", isRemoval: true)
    }

    /// Moves entries as a list's drag does (`onMove`): the fewest moves that make the new order.
    public func move(in id: PlaylistID, fromOffsets source: IndexSet, toOffset destination: Int) async {
        guard playlist(id) != nil, await prepare(id) else { return }
        if let rejection = editRejection(id) { return fail(rejection) }
        let current = (entries[id] ?? []).map(\.id)
        var target = current
        target.move(fromOffsets: source, toOffset: destination)
        guard let moves = PlaylistReorder.moves(from: current, to: target) else { return }
        for move in moves { enqueue(.move(move.entry, after: move.after), in: id) }
    }

    /// Moves one entry right after another (nil: to the top). For moving without a drag (Apple TV).
    public func move(_ entry: PlaylistEntryID, after: PlaylistEntryID?, in id: PlaylistID) async {
        guard playlist(id) != nil, await prepare(id) else { return }
        if let rejection = editRejection(id) { return fail(rejection) }
        enqueue(.move(resolve(entry, in: id), after: after.map { resolve($0, in: id) }), in: id)
    }

    /// Empties the playlist, keeping it.
    public func removeAll(from id: PlaylistID) async {
        guard playlist(id) != nil, await prepare(id) else { return }
        if let rejection = editRejection(id) { return fail(rejection) }
        enqueue(.removeAll, in: id)
    }

    // MARK: Editing playlists

    /// A new playlist on `serverID` (by default the items' server), holding `items` or empty.
    /// Returns it once the server has made it; nil (with an alert) when it couldn't.
    @discardableResult
    public func create(title: String, kind: Playlist.Kind = .audio, items: [MediaItem] = [], serverID: String? = nil) async -> Playlist? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { fail(PlaylistRejection.emptyTitle); return nil }
        guard let serverID = serverID ?? items.first?.id.serverID else { fail(PlaylistRejection.noItems); return nil }
        if items.contains(where: { $0.id.serverID != serverID }) { fail(PlaylistRejection.otherServer); return nil }
        if let item = items.first(where: { !kind.accepts($0.type) }) { fail(PlaylistRejection.wrongKind(item.type)); return nil }
        do {
            let backend = try await backend(serverID)
            let playlist = try await backend.create(title: title, kind: kind, items: items)
            let fetched = items.isEmpty ? [] : try await Self.fetchEntries(of: playlist.id, from: backend)
            try await store.savePlaylist(playlist, editedAt: now())
            try await store.saveEntries(fetched, of: playlist.id, editedAt: now())
            confirmed[playlist.id] = playlist
            states[playlist.id] = EditState(base: fetched)
            publish(playlist.id)
            await reloadLists()
            notice = Notice(id: UUID(), message: items.isEmpty ? "Created “\(title)”" : "Added to “\(title)”",
                            isRemoval: false)
            return playlist
        } catch {
            fail(error)
            return nil
        }
    }

    /// Renames and/or redescribes (nil leaves a field as it is; an empty summary clears it).
    public func update(_ id: PlaylistID, title: String? = nil, summary: String? = nil) async {
        guard var edited = playlist(id) else { return }
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if title?.isEmpty == true { return fail(PlaylistRejection.emptyTitle) }
        if let title { edited.title = title }
        if let summary { edited.summary = summary.isEmpty ? nil : summary }
        fieldEdits[id] = edited
        publishFields(id)
        await runInOrder(id) { [self] in
            do {
                let saved = try await backend(id.serverID).update(id, title: title, summary: summary)
                confirmed[id] = saved
                try await store.savePlaylist(confirmed[id]!, editedAt: now())
            } catch {
                fail(error)
            }
            if fieldEdits[id] == edited { fieldEdits[id] = nil }
            publishFields(id)
        }
    }

    /// Sets the playlist's picture (JPEG or PNG).
    public func setImage(_ data: Data, for id: PlaylistID) async {
        guard playlist(id) != nil else { return }
        await runInOrder(id) { [self] in
            do {
                let backend = try await backend(id.serverID)
                guard backend.capabilities.canSetImage else { throw MediaError.unsupported }
                try await backend.setImage(data, for: id)
                confirmed[id] = try await backend.playlist(id)
                try await store.savePlaylist(confirmed[id]!, editedAt: now())
            } catch {
                fail(error)
            }
            publishFields(id)
        }
    }

    /// Deletes the playlist (not its songs). It disappears at once and comes back if the server
    /// refuses. The UI asks first.
    public func delete(_ id: PlaylistID) async {
        guard playlist(id) != nil else { return }
        deleting.insert(id)
        playlists.removeAll { $0.id == id }
        recent.removeAll { $0.id == id }
        await runInOrder(id) { [self] in
            do {
                try await backend(id.serverID).delete(id)
                try await store.deletePlaylist(id)
                forget(id)
            } catch MediaError.notFound {
                try? await store.deletePlaylist(id)
                forget(id)
            } catch {
                fail(error)
            }
            deleting.remove(id)
            await reloadLists()
        }
    }

    // MARK: Edits on their way

    enum Edit {
        /// `items` as sent (albums stay albums); `entries` their songs with stand-in IDs.
        case add(items: [MediaItem], entries: [PlaylistEntry], announces: Bool)
        case remove([PlaylistEntryID])
        case move(PlaylistEntryID, after: PlaylistEntryID?)
        case removeAll
    }

    struct Pending {
        let token: Int
        let edit: Edit
    }

    struct EditState {
        /// What the server last confirmed.
        var base: [PlaylistEntry]
        var pending: [Pending] = []
        /// Stand-in entry IDs and the server's IDs for them.
        var aliases: [PlaylistEntryID: PlaylistEntryID] = [:]
    }

    /// Loads what's needed to show an edit at once: the entries, from the store or the server.
    private func prepare(_ id: PlaylistID) async -> Bool {
        if states[id] != nil { return true }
        await open(id)
        if states[id] == nil { alert = alert ?? AlertContent(title: "Couldn't Load the Playlist", message: "Please try again.", code: "PL-LOAD") }
        return states[id] != nil
    }

    private func editRejection(_ id: PlaylistID) -> PlaylistRejection? {
        playlist(id)?.isSmart == true ? .smartPlaylist : nil
    }

    private func enqueue(_ edit: Edit, in id: PlaylistID) {
        nextToken += 1
        let token = nextToken
        states[id]?.pending.append(Pending(token: token, edit: edit))
        publish(id)
        persist(id)
        chain(id) { [self] in await send(token, in: id) }
    }

    /// Runs `work` after everything already queued for the playlist.
    private func runInOrder(_ id: PlaylistID, _ work: @escaping @MainActor () async -> Void) async {
        await chain(id, work).value
    }

    /// Queues `work` now (so calls made one after another run in that order).
    @discardableResult
    private func chain(_ id: PlaylistID, _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tails[id]
        queued[id, default: 0] += 1
        let task = Task { @MainActor [self] in
            await previous?.value
            await work()
            queued[id, default: 1] -= 1
            if queued[id] == 0 { queued[id] = nil; tails[id] = nil }
        }
        tails[id] = task
        return task
    }

    /// No edit of the playlist is on its way: the store's or server's copy can replace what's shown.
    private func isIdle(_ id: PlaylistID) -> Bool {
        (states[id]?.pending.isEmpty ?? true) && queued[id] == nil
    }

    private func send(_ token: Int, in id: PlaylistID) async {
        guard let pending = states[id]?.pending.first(where: { $0.token == token }) else { return }
        guard let playlist = playlist(id) ?? confirmed[id] else { return drop(token, in: id) }
        do {
            let backend = try await backend(id.serverID)
            var base = states[id]?.base ?? []
            switch pending.edit {
            case let .add(items, optimistic, announces):
                let result = try await backend.add(items, to: playlist)
                let fresh = try await Self.fetchEntries(of: id, from: backend)
                link(optimistic, to: fresh, previous: base, in: id)
                base = fresh
                // Keep the picture shown: Plex moves the mosaic's URL on every add, which would
                // reload the cover. The next sync brings the new mosaic.
                var updated = result.playlist
                updated.image = confirmed[id]?.image ?? updated.image
                confirmed[id] = updated
                if announces { notice = addNotice(result, title: playlist.title, id: id) }
            case let .remove(ids):
                let real = ids.compactMap { confirmedID($0, in: id) }
                if !real.isEmpty { try await backend.remove(real, from: playlist) }
                base.removeAll { real.contains($0.id) }
            case let .move(entry, after):
                if let entry = confirmedID(entry, in: id) {
                    let after = after.flatMap { confirmedID($0, in: id) }
                    try await backend.move(entry, after: after, in: playlist)
                    base = Self.reordered(base, PlaylistReorder.apply([PlaylistMove(entry: entry, after: after)], to: base.map(\.id)))
                }
            case .removeAll:
                try await backend.removeAll(from: playlist)
                base = []
            }
            states[id]?.base = base
            drop(token, in: id)
        } catch MediaError.notFound {
            // The playlist is gone (deleted elsewhere), or an entry is: start again from what's
            // there. This edit is still running, so `fetch` won't take the entries itself; no
            // other send runs meanwhile, so they can be the base the edits after this one apply to.
            if let fresh = await fetch(id) { states[id]?.base = fresh }
            drop(token, in: id)
            if self.playlist(id) == nil { alert = AlertContent(title: "Playlist Deleted", message: "This playlist is no longer on the server.") }
        } catch {
            drop(token, in: id)
            fail(error)
        }
    }

    /// Finishes an edit (done or failed): what's shown is recomputed without it.
    private func drop(_ token: Int, in id: PlaylistID) {
        states[id]?.pending.removeAll { $0.token == token }
        publish(id)
        persist(id)
    }

    /// Learns the server's IDs of entries just added (`fresh` minus `previous`), matched by item.
    private func link(_ standIns: [PlaylistEntry], to fresh: [PlaylistEntry], previous: [PlaylistEntry], in id: PlaylistID) {
        let before = Set(previous.map(\.id))
        var added = fresh.filter { !before.contains($0.id) }
        for standIn in standIns {
            guard let index = added.firstIndex(where: { $0.item.id == standIn.item.id }) else { continue }
            states[id]?.aliases[standIn.id] = added.remove(at: index).id
        }
    }

    /// The ID to show or match: a stand-in's server ID once known.
    private func resolve(_ entry: PlaylistEntryID, in id: PlaylistID) -> PlaylistEntryID {
        states[id]?.aliases[entry] ?? entry
    }

    /// The ID to send: nil for a stand-in the server never confirmed (its add failed or skipped it).
    private func confirmedID(_ entry: PlaylistEntryID, in id: PlaylistID) -> PlaylistEntryID? {
        let resolved = resolve(entry, in: id)
        return Self.isStandIn(resolved) ? nil : resolved
    }

    /// `base` with the pending edits applied: what's shown.
    private func shownEntries(_ id: PlaylistID) -> [PlaylistEntry]? {
        guard let state = states[id] else { return nil }
        var shown = state.base
        for pending in state.pending { shown = apply(pending.edit, to: shown, in: id) }
        return shown
    }

    private func apply(_ edit: Edit, to entries: [PlaylistEntry], in id: PlaylistID) -> [PlaylistEntry] {
        var entries = entries
        switch edit {
        case let .add(_, added, _):
            for entry in added where !entries.contains(where: { $0.item.id == entry.item.id }) {
                entries.append(withID(entry, resolve(entry.id, in: id)))
            }
        case let .remove(ids):
            let gone = Set(ids.map { resolve($0, in: id) })
            entries.removeAll { gone.contains($0.id) }
        case let .move(entry, after):
            let move = PlaylistMove(entry: resolve(entry, in: id), after: after.map { resolve($0, in: id) })
            entries = Self.reordered(entries, PlaylistReorder.apply([move], to: entries.map(\.id)))
        case .removeAll:
            entries = []
        }
        return entries
    }

    private func withID(_ entry: PlaylistEntry, _ id: PlaylistEntryID) -> PlaylistEntry {
        PlaylistEntry(id: id, item: entry.item)
    }

    private static func reordered(_ entries: [PlaylistEntry], _ order: [PlaylistEntryID]) -> [PlaylistEntry] {
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return order.compactMap { byID[$0] }
    }

    // MARK: Showing and saving

    private func publish(_ id: PlaylistID) {
        entries[id] = shownEntries(id)
        publishFields(id)
    }

    /// The playlist as shown: confirmed fields, a rename on its way, and counts from what's shown.
    private func shown(_ playlist: Playlist) -> Playlist {
        var shown = fieldEdits[playlist.id] ?? playlist
        if let state = states[playlist.id], !state.pending.isEmpty, let entries = entries[playlist.id] {
            shown.itemCount = entries.count
            let durations = entries.compactMap(\.item.duration)
            shown.duration = durations.isEmpty ? nil : durations.reduce(0, +)
        }
        return shown
    }

    private func publishFields(_ id: PlaylistID) {
        guard let base = confirmed[id] else { return }
        let value = shown(base)
        if let index = playlists.firstIndex(where: { $0.id == id }) { playlists[index] = value }
        if let index = recent.firstIndex(where: { $0.id == id }) { recent[index] = value }
    }

    /// Saves what's shown, so membership and other screens see it and an older sync can't undo it.
    private func persist(_ id: PlaylistID) {
        // The confirmed fields (a rename on its way isn't saved until the server takes it) with
        // the counts of what's shown.
        guard let entries = entries[id], var playlist = confirmed[id], !deleting.contains(id) else { return }
        playlist.itemCount = entries.count
        let durations = entries.compactMap(\.item.duration)
        playlist.duration = durations.isEmpty ? nil : durations.reduce(0, +)
        let store = store, stamp = now(), previous = saving
        // One save after another, so an older state never lands after a newer one.
        saving = Task {
            await previous?.value
            // These saves are what keep an older sync from undoing the edit on screen: worth a record.
            do {
                try await store.savePlaylist(playlist, editedAt: stamp)
                try await store.saveEntries(entries, of: id, editedAt: stamp)
            } catch {
                ErrorReporter.shared.record(error, context: "Playlists.persist")
            }
        }
    }

    /// Waits until every edit has reached the server and been saved (tests).
    func settled() async {
        while let tail = tails.values.first {
            await tail.value
        }
        await saving?.value
    }

    private func forget(_ id: PlaylistID) {
        states[id] = nil
        entries[id] = nil
        confirmed[id] = nil
        fieldEdits[id] = nil
        playlists.removeAll { $0.id == id }
        recent.removeAll { $0.id == id }
    }

    private func reloadLists() async {
        await reload()
    }

    // MARK: Messages

    private func addNotice(_ result: PlaylistAddResult, title: String, id: PlaylistID) -> Notice {
        let message = if result.added == 0 {
            "Already in “\(title)”"
        } else if result.skipped > 0 {
            "Added \(result.added) of \(result.requested) \(noun(for: id, count: result.requested)) to “\(title)”"
        } else if result.added == 1 {
            "Added to “\(title)”"
        } else {
            "Added \(result.added) \(noun(for: id, count: result.added)) to “\(title)”"
        }
        return Notice(id: UUID(), message: message, isRemoval: false)
    }

    private func noun(for id: PlaylistID, count: Int) -> String {
        let audio = (confirmed[id]?.kind ?? .audio) == .audio
        return count == 1 ? (audio ? "song" : "video") : (audio ? "songs" : "videos")
    }

    private func fail(_ error: Error) {
        Self.logger.info("Playlist edit failed: \(String(describing: error), privacy: .public)")
        alert = .forError(error, serverName: nil)
    }

    // MARK: Helpers

    private static let standInPrefix = "local-"
    private static func standIn() -> PlaylistEntryID { PlaylistEntryID(rawValue: standInPrefix + UUID().uuidString) }
    static func isStandIn(_ id: PlaylistEntryID) -> Bool { id.rawValue.hasPrefix(standInPrefix) }

    private static func fetchEntries(of id: PlaylistID, from backend: any PlaylistBackend) async throws -> [PlaylistEntry] {
        var entries: [PlaylistEntry] = []
        for try await page in backend.entries(of: id) { entries += page }
        return entries
    }
}
