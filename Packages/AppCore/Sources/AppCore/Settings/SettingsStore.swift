import Foundation
import MediaCore
import Observation
import PlaybackKit

/// Where settings live. Local for now (`UserDefaultsSettingsStore`); CloudKit sync comes later
/// behind the same protocol. Never holds secrets: tokens stay in the Keychain.
public protocol SettingsStore: AnyObject, Sendable {
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
}

public final class UserDefaultsSettingsStore: SettingsStore, @unchecked Sendable {
    // UserDefaults is thread-safe.
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func data(forKey key: String) -> Data? { defaults.data(forKey: key) }

    public func set(_ data: Data?, forKey key: String) {
        if let data { defaults.set(data, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}

public final class InMemorySettingsStore: SettingsStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    public init() {}

    public func data(forKey key: String) -> Data? { lock.withLock { values[key] } }
    public func set(_ data: Data?, forKey key: String) { lock.withLock { values[key] = data } }
}

extension SettingsStore {
    /// The saved value; nil when there's none, or when it can't be read (saved by another version):
    /// the setting falls back to its default, and that is recorded.
    func value<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        guard let data = data(forKey: key) else { return nil }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            ErrorReporter.shared.record(error, context: "Settings.read.\(key)")
            return nil
        }
    }

    /// Saves `value` (nil removes it). A value that can't be encoded leaves the saved one as it
    /// was, rather than deleting it.
    func setValue<T: Encodable>(_ value: T?, forKey key: String) {
        guard let value else { return set(nil, forKey: key) }
        do {
            set(try JSONEncoder().encode(value), forKey: key)
        } catch {
            ErrorReporter.shared.record(error, context: "Settings.write.\(key)")
        }
    }
}

/// The user's settings, observable by the UI.
@MainActor
@Observable
public final class AppSettings {
    let store: SettingsStore

    public init(store: SettingsStore) {
        self.store = store
        allowInsecureConnections = store.value(Bool.self, forKey: Keys.allowInsecure) ?? false
        subtitleStyle = store.value(SubtitleStyle.self, forKey: Keys.subtitleStyle) ?? .standard
        audioLanguage = store.value(Optional<String>.self, forKey: Keys.audioLanguage) ?? nil
        subtitleLanguage = store.value(Optional<String>.self, forKey: Keys.subtitleLanguage) ?? Self.systemLanguage
        subtitleMode = store.value(SubtitleMode.self, forKey: Keys.subtitleMode) ?? .automatic
        autoSkipIntro = store.value(Bool.self, forKey: Keys.autoSkipIntro) ?? false
        autoSkipCredits = store.value(Bool.self, forKey: Keys.autoSkipCredits) ?? false
        autoplayNext = store.value(Bool.self, forKey: Keys.autoplayNext) ?? true
        nowPlayingShowsNeighbours = store.value(Bool.self, forKey: Keys.nowPlayingShowsNeighbours) ?? true
        nowPlayingStyle = store.value(NowPlayingStyle.self, forKey: Keys.nowPlayingStyle) ?? .cover
        matchSampleRate = store.value(Bool.self, forKey: Keys.matchSampleRate) ?? true
        autoQuality = store.value(Bool.self, forKey: Keys.autoQuality) ?? true
        offerLowerQuality = store.value(Bool.self, forKey: Keys.offerLowerQuality) ?? true
        controlsHideDelay = store.value(Int.self, forKey: Keys.controlsHideDelay)
            .flatMap { Self.controlsHideDelays.contains($0) ? $0 : nil } ?? Self.defaultControlsHideDelay
        mode = store.value(AppMode.self, forKey: Keys.mode) ?? .watch
        shareDiagnostics = store.value(Bool.self, forKey: Keys.shareDiagnostics) ?? true
        downloadsOverCellular = store.value(Bool.self, forKey: Keys.downloadsOverCellular) ?? false
        musicDownloads = store.value(MusicDownloadQuality.self, forKey: Keys.musicDownloads) ?? .original
    }

    /// How songs are kept: as they are, or lossless ones converted to save space. Applies to
    /// downloads asked for from now on.
    public var musicDownloads: MusicDownloadQuality {
        didSet { store.setValue(musicDownloads, forKey: Keys.musicDownloads) }
    }

    /// Downloads may use cellular data (and personal hotspots, Low Data Mode); otherwise they wait
    /// for Wi-Fi or a wired network.
    public var downloadsOverCellular: Bool {
        didSet { store.setValue(downloadsOverCellular, forKey: Keys.downloadsOverCellular) }
    }

    /// Send the developer a report when something goes wrong (on by default):
    /// the error and the app's recent log, scrubbed, through Apple's iCloud (`DiagnosticsUploader`,
    /// PRIVACY.md). Nothing is sent while everything works.
    public var shareDiagnostics: Bool {
        didSet {
            store.setValue(shareDiagnostics, forKey: Keys.shareDiagnostics)
            onShareDiagnosticsChange?(shareDiagnostics)
        }
    }

    /// Told when `shareDiagnostics` changes (the live app passes it to the uploader).
    @ObservationIgnored public var onShareDiagnosticsChange: (@MainActor (Bool) -> Void)?

    /// Watch or Listen: the app opens in the one used last.
    public var mode: AppMode {
        didSet { store.setValue(mode, forKey: Keys.mode) }
    }

    // MARK: Playback

    /// How text subtitles look.
    public var subtitleStyle: SubtitleStyle {
        didSet { store.setValue(subtitleStyle, forKey: Keys.subtitleStyle) }
    }

    /// The audio language to pick; nil: the file's default track.
    public var audioLanguage: String? {
        didSet { store.setValue(Optional(audioLanguage), forKey: Keys.audioLanguage) }
    }

    /// The language subtitles are wanted in (default: the system's); nil: none.
    public var subtitleLanguage: String? {
        didSet { store.setValue(Optional(subtitleLanguage), forKey: Keys.subtitleLanguage) }
    }

    /// When subtitles come on by themselves (default: automatic, so forced lines with audio in
    /// your language and full subtitles for foreign audio).
    public var subtitleMode: SubtitleMode {
        didSet { store.setValue(subtitleMode, forKey: Keys.subtitleMode) }
    }

    public var autoSkipIntro: Bool {
        didSet { store.setValue(autoSkipIntro, forKey: Keys.autoSkipIntro) }
    }

    /// Credits in the middle of an episode; the final credits lead to the next-up countdown.
    public var autoSkipCredits: Bool {
        didSet { store.setValue(autoSkipCredits, forKey: Keys.autoSkipCredits) }
    }

    /// Play the next episode when the next-up countdown ends.
    public var autoplayNext: Bool {
        didSet { store.setValue(autoplayNext, forKey: Keys.autoplayNext) }
    }

    /// Now Playing shows the previous and next songs' covers peeking beside the current one
    /// (TV, Mac, iPad; its own button turns them off).
    public var nowPlayingShowsNeighbours: Bool {
        didSet { store.setValue(nowPlayingShowsNeighbours, forKey: Keys.nowPlayingShowsNeighbours) }
    }

    /// How Now Playing shows the song: its cover, or (optional) a record slowly turning with the
    /// cover as its label (remembered). Its own button switches between them.
    public var nowPlayingStyle: NowPlayingStyle {
        didSet { store.setValue(nowPlayingStyle, forKey: Keys.nowPlayingStyle) }
    }

    /// Set the audio output to the playing track's sample rate (on by default), so decoded audio
    /// reaches the device without resampling; the previous rate comes back after playback.
    public var matchSampleRate: Bool {
        didSet { store.setValue(matchSampleRate, forKey: Keys.matchSampleRate) }
    }

    /// Start in Auto quality (on by default): the original file while the connection keeps up,
    /// a server conversion when it can't, switched inside the buffer so playback doesn't stop.
    public var autoQuality: Bool {
        didSet { store.setValue(autoQuality, forKey: Keys.autoQuality) }
    }

    /// With Auto quality off, offer a server conversion when playback keeps pausing to load
    /// (on by default). "Keep Original" on the offer turns this off, so it isn't asked again;
    /// servers that can't convert files have no use for it.
    public var offerLowerQuality: Bool {
        didSet { store.setValue(offerLowerQuality, forKey: Keys.offerLowerQuality) }
    }

    /// Seconds without input before the player's controls fade away while a video plays.
    public var controlsHideDelay: Int {
        didSet { store.setValue(controlsHideDelay, forKey: Keys.controlsHideDelay) }
    }

    /// 0 is "Never": the controls stay until dismissed (for anyone who needs them to stay put,
    /// such as Voice Control users, whose spoken commands only reach controls on screen).
    public static let controlsHideDelays = [2, 4, 8, 15, neverHideControls]
    public static let neverHideControls = 0
    public static let defaultControlsHideDelay = 4

    /// Also try plain-HTTP server addresses. Off by default: over HTTP the server's credential crosses
    /// the network unencrypted. Takes effect the next time the app opens.
    public var allowInsecureConnections: Bool {
        didSet { store.setValue(allowInsecureConnections, forKey: Keys.allowInsecure) }
    }

    /// Servers seen last time, so the sidebar has names before the server list arrives (and offline).
    /// No credentials: just what the sidebar shows.
    var knownServers: [KnownServer] {
        get { store.value([KnownServer].self, forKey: Keys.knownServers) ?? [] }
        set { store.setValue(newValue, forKey: Keys.knownServers) }
    }

    func clearAccountData() {
        store.set(nil, forKey: Keys.knownServers)
    }

    enum Keys {
        static let mode = "app.mode"
        static let allowInsecure = "connections.allowInsecure"
        static let knownServers = "servers.known"
        static let subtitleStyle = "playback.subtitleStyle"
        static let audioLanguage = "playback.audioLanguage"
        static let subtitleLanguage = "playback.subtitleLanguage"
        static let subtitleMode = "playback.subtitleMode"
        static let autoSkipIntro = "playback.autoSkipIntro"
        static let autoSkipCredits = "playback.autoSkipCredits"
        static let autoplayNext = "playback.autoplayNext"
        static let nowPlayingShowsNeighbours = "music.nowPlayingShowsNeighbours"
        static let nowPlayingStyle = "music.nowPlayingStyle"
        static let matchSampleRate = "playback.matchSampleRate"
        static let autoQuality = "playback.autoQuality"
        static let offerLowerQuality = "playback.offerLowerQuality"
        static let controlsHideDelay = "playback.controlsHideDelay"
        static let shareDiagnostics = "privacy.shareDiagnostics"
        static let downloadsOverCellular = "downloads.overCellular"
        static let musicDownloads = "downloads.music"
        static func series(_ id: ItemID) -> String { "playback.series.\(id)" }
        static func offset(_ id: ItemID) -> String { "playback.subtitleOffset.\(id)" }
        static func item(_ id: ItemID) -> String { "playback.item.\(id)" }
        /// The items and series with remembered choices, most recently played first.
        static let recentItems = "playback.recentItems"
        static let recentSeries = "playback.recentSeries"
    }
}

struct KnownServer: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let owned: Bool
}

/// How songs are downloaded.
public enum MusicDownloadQuality: String, Codable, Sendable, CaseIterable {
    case original
    /// Lossless songs become AAC 256 kbps (`DownloadQuality.spaceSaver`).
    case spaceSaver

    public var downloadQuality: DownloadQuality { self == .original ? .original : .spaceSaver }
}

/// The app's two halves, each with its own sections: movies and shows, or music. Only one is open
/// at a time; switching closes what's playing.
public enum AppMode: String, Codable, Sendable, CaseIterable {
    case watch, listen

    public var other: AppMode { self == .watch ? .listen : .watch }

    public var title: String {
        switch self {
        case .watch: "Watch"
        case .listen: "Listen"
        }
    }
}

/// How Now Playing shows the song playing.
public enum NowPlayingStyle: String, Codable, Sendable, CaseIterable {
    /// The cover, square (the default).
    case cover
    /// A record turning slowly, the cover as its label; it stops while paused.
    case record
}
