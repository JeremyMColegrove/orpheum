import Foundation

/// Identifies a playlist across servers. A separate type from `ItemID` so a playlist can't be
/// passed where a library item is expected.
public struct PlaylistID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let serverID: String
    /// The backend's own ID for the playlist. Opaque: only the backend that issued it interprets it.
    public let key: String

    public init(serverID: String, key: String) {
        self.serverID = serverID
        self.key = key
    }

    public var description: String { "\(serverID)/playlist/\(key)" }
}

/// A playlist on one server: songs, or videos (movies and episodes together).
public struct Playlist: Sendable, Equatable, Identifiable, Codable {
    /// What a playlist holds. A playlist only ever holds one kind.
    public enum Kind: OpenEnum {
        case audio, video, photo
        case other(String)

        public static let known: [Self] = [.audio, .video, .photo]

        public var rawValue: String {
            switch self {
            case .audio: "audio"
            case .video: "video"
            case .photo: "photo"
            case let .other(value): value
            }
        }

        /// The kind of playlist an item of `type` goes in; nil for types no playlist takes.
        public init?(for type: ItemType) {
            switch type {
            case .artist, .album, .track: self = .audio
            case .movie, .show, .season, .episode: self = .video
            case .other: return nil
            }
        }

        /// Whether items of `type` can be added. Containers (artists, albums, shows, seasons) add
        /// what they contain.
        public func accepts(_ type: ItemType) -> Bool {
            Kind(for: type) == self
        }
    }

    public let id: PlaylistID
    public var title: String
    public var summary: String?
    public let kind: Kind
    /// A smart playlist is a saved search: the server fills it, and its entries can't be added,
    /// moved or removed one by one.
    public let isSmart: Bool
    /// Playable entries (songs, movies, episodes).
    public var itemCount: Int
    /// Total running time; nil when the server doesn't say (an empty playlist).
    public var duration: TimeInterval?
    /// The picture the user set, else a mosaic of the first entries' artwork. Changes after every
    /// edit, so a cache keyed by it stays correct.
    public var image: ImageRef?
    /// True when `image` is one the user set rather than the server's mosaic.
    public var hasCustomImage: Bool
    public var addedAt: Date?
    /// When the playlist or its contents last changed (adding, removing, moving, renaming). Sync
    /// compares it to decide whether to refetch the entries. Whole seconds on Plex: an edit made
    /// in the same second as a fetch can leave it unchanged, so treat a playlist whose `updatedAt`
    /// is not before the last fetch (minus a second) as changed. Smart playlists also change
    /// when the library does, without this moving.
    public var updatedAt: Date?
    public var playCount: Int?
    public var lastPlayedAt: Date?

    public init(id: PlaylistID, title: String, summary: String? = nil, kind: Kind, isSmart: Bool, itemCount: Int,
                duration: TimeInterval? = nil, image: ImageRef? = nil, hasCustomImage: Bool = false,
                addedAt: Date? = nil, updatedAt: Date? = nil, playCount: Int? = nil, lastPlayedAt: Date? = nil) {
        self.id = id
        self.title = title
        self.summary = summary
        self.kind = kind
        self.isSmart = isSmart
        self.itemCount = itemCount
        self.duration = duration
        self.image = image
        self.hasCustomImage = hasCustomImage
        self.addedAt = addedAt
        self.updatedAt = updatedAt
        self.playCount = playCount
        self.lastPlayedAt = lastPlayedAt
    }

    /// Whether entries can be added, moved and removed (everything but smart playlists).
    public var contentsAreEditable: Bool { !isSmart }

    /// Why `item` can't be added to this playlist, or nil when it can. The UI uses it to offer
    /// only playlists that take an item; backends check it again before sending anything.
    /// (Whether the item is already in the playlist isn't checked: see `PlaylistCapabilities`.)
    public func rejection(for item: MediaItem) -> PlaylistRejection? {
        if isSmart { return .smartPlaylist }
        if item.id.serverID != id.serverID { return .otherServer }
        if !kind.accepts(item.type) { return .wrongKind(item.type) }
        return nil
    }
}

/// Why a playlist edit was refused before reaching the server.
public enum PlaylistRejection: Error, Equatable, Sendable {
    /// Smart playlists are filled by the server; their entries can't be edited.
    case smartPlaylist
    /// The item doesn't belong in this kind of playlist (a song in a video playlist).
    case wrongKind(ItemType)
    /// The item is on another server; a playlist only holds its own server's items.
    case otherServer
    /// A playlist needs a name.
    case emptyTitle
    /// Nothing to add.
    case noItems
}

/// The handle of one entry in a playlist, used to move or remove it. Different from the item's
/// ID: on backends that allow it, the same song can be in a playlist twice, as two entries.
/// Opaque: only the backend that issued it interprets it.
public struct PlaylistEntryID: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// One entry of a playlist: a library item (fully playable, with `media`) at a position.
public struct PlaylistEntry: Sendable, Equatable, Identifiable, Codable {
    /// Stable across fetches, so lists can animate changes.
    public let id: PlaylistEntryID
    public var item: MediaItem

    public init(id: PlaylistEntryID, item: MediaItem) {
        self.id = id
        self.item = item
    }
}

/// What an add did. Containers count as what they hold: adding an album asks for its songs.
public struct PlaylistAddResult: Sendable, Equatable {
    /// The playlist after the add.
    public var playlist: Playlist
    /// Playable items the request named or contained.
    public var requested: Int
    /// Entries actually added. Fewer than `requested` when some were already in the playlist
    /// (on backends without duplicates) or no longer exist.
    public var added: Int

    public init(playlist: Playlist, requested: Int, added: Int) {
        self.playlist = playlist
        self.requested = requested
        self.added = added
    }

    /// Already in the playlist (or gone): asked for but not added.
    public var skipped: Int { max(0, requested - added) }
}

/// How one backend's playlists behave, so the UI can match it instead of being surprised.
public struct PlaylistCapabilities: Sendable, Equatable {
    /// Whether one item can be in a playlist twice. When false the server silently skips an item
    /// that is already there (reported as `PlaylistAddResult.skipped`).
    public var allowsDuplicateItems: Bool
    /// Whether `setImage` works.
    public var canSetImage: Bool
    /// The kinds `create` accepts.
    public var creatableKinds: Set<Playlist.Kind>

    public init(allowsDuplicateItems: Bool, canSetImage: Bool, creatableKinds: Set<Playlist.Kind>) {
        self.allowsDuplicateItems = allowsDuplicateItems
        self.canSetImage = canSetImage
        self.creatableKinds = creatableKinds
    }
}

/// One step of a reorder: put `entry` right after `after`, or first when `after` is nil.
public struct PlaylistMove: Sendable, Equatable, CustomStringConvertible {
    public let entry: PlaylistEntryID
    public let after: PlaylistEntryID?

    public init(entry: PlaylistEntryID, after: PlaylistEntryID?) {
        self.entry = entry
        self.after = after
    }

    public var description: String { "\(entry) after \(after?.rawValue ?? "start")" }
}

/// Turns a new order into the moves a server needs. Servers move one entry at a time, and each
/// move is a request, so this keeps the longest run of entries that are already in order where
/// they are and moves only the rest: dragging one song is one move.
public enum PlaylistReorder {
    /// The moves that turn `current` into `target`, to be sent in order. Nil when the two don't
    /// hold the same entries (the list on screen is out of date: refetch instead).
    public static func moves(from current: [PlaylistEntryID], to target: [PlaylistEntryID]) -> [PlaylistMove]? {
        guard current.count == target.count, Set(current).count == current.count,
              Set(current) == Set(target) else { return nil }
        let position = Dictionary(uniqueKeysWithValues: current.enumerated().map { ($1, $0) })
        let kept = longestIncreasingRun(target.map { position[$0]! })
        // Each entry not kept goes right after the one before it in `target` (or first). Sent in
        // target order, every pair placed side by side stays side by side: a later move only
        // inserts after an entry that comes later in `target`.
        var moves: [PlaylistMove] = []
        for (index, entry) in target.enumerated() where !kept.contains(index) {
            moves.append(PlaylistMove(entry: entry, after: index == 0 ? nil : target[index - 1]))
        }
        return moves
    }

    /// What the server does with `moves`: for showing an edit before the server confirms it, and
    /// for tests. Moves naming entries that aren't there are ignored, as servers answer them 404.
    public static func apply(_ moves: [PlaylistMove], to order: [PlaylistEntryID]) -> [PlaylistEntryID] {
        var order = order
        for move in moves {
            guard let from = order.firstIndex(of: move.entry), move.entry != move.after else { continue }
            if let after = move.after, !order.contains(after) { continue }
            order.remove(at: from)
            let to = move.after.flatMap { order.firstIndex(of: $0).map { $0 + 1 } } ?? 0
            order.insert(move.entry, at: to)
        }
        return order
    }

    /// Indices (into `values`) of one longest strictly increasing subsequence. O(n log n).
    static func longestIncreasingRun(_ values: [Int]) -> Set<Int> {
        var tails: [Int] = []          // index into values of the smallest tail for each length
        var previous = [Int](repeating: -1, count: values.count)
        for (index, value) in values.enumerated() {
            var low = 0, high = tails.count
            while low < high {
                let middle = (low + high) / 2
                if values[tails[middle]] < value { low = middle + 1 } else { high = middle }
            }
            if low > 0 { previous[index] = tails[low - 1] }
            if low == tails.count { tails.append(index) } else { tails[low] = index }
        }
        var run = Set<Int>()
        var index = tails.last ?? -1
        while index >= 0 {
            run.insert(index)
            index = previous[index]
        }
        return run
    }
}
