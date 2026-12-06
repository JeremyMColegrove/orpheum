import Foundation
import MediaCore
import os

/// Where every failure goes that the user isn't (or isn't only) shown: the unified log (which Apple
/// includes in sysdiagnoses), a small on-device history for Settings › About › Diagnostics, and
/// the sink: in the app, `DiagnosticsUploader`, which sends a report to the developer when the user
/// shares diagnostics (on by default; see PRIVACY.md).
///
/// - `record`: any failure, shown or not. Background failures (sync, Top Shelf, progress reports)
///   are recorded and not shown, per the error-handling rules in docs/decisions.md.
/// - `recordRepeating`: a background failure that may keep happening; says when it's time to tell
///   the user (once per session).
/// - `expected`: something that should never fail (a bundled file is missing); asserts in Debug.
public final class ErrorReporter: Sendable {
    public struct Entry: Codable, Equatable, Sendable, Identifiable {
        public var id: Date { date }
        public let date: Date
        /// The error code, as alerts show it.
        public let code: String
        /// What was being done ("Music.play", "Sync.playlists").
        public let context: String
        /// The error's description, scrubbed (`Redaction.scrub`).
        public let detail: String
        /// Whether the user was shown an alert or message for it.
        public let shown: Bool
    }

    /// The app's reporter. Tests make their own.
    public static let shared = ErrorReporter(directory: defaultDirectory)

    /// Application Support/Diagnostics; nil if Application Support can't be found.
    public static var defaultDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Diagnostics", isDirectory: true)
    }

    static let capacity = 200
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Errors")

    private struct State {
        var entries: [Entry] = []
        var repeats: [String: Int] = [:]
        var announced: Set<String> = []
        var loaded = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Told about every entry after it's stored, with any attachment (a MetricKit payload).
    public typealias Sink = @Sendable (Entry, Data?) -> Void
    private let sink = OSAllocatedUnfairLock<Sink?>(initialState: nil)
    private let file: URL?
    private let writer = DispatchQueue(label: "app.orpheum.error-reporter", qos: .utility)

    /// - Parameter directory: where the history is kept; nil keeps it in memory only.
    public init(directory: URL?) {
        file = directory?.appendingPathComponent("errors.jsonl")
    }

    /// Logs `error` and adds it to the history.
    public func record(_ error: Error, context: String, shown: Bool = false) {
        if error is CancellationError { return }
        let code = UserMessage.fallbackCode(for: error)
        let detail = Redaction.scrub(String(describing: error))
        if shown {
            Self.logger.error("[\(code, privacy: .public)] \(context, privacy: .public): \(detail, privacy: .private)")
        } else {
            Self.logger.notice("[\(code, privacy: .public)] \(context, privacy: .public) (not shown): \(detail, privacy: .private)")
        }
        append(Entry(date: Date(), code: code, context: context, detail: detail, shown: shown))
    }

    /// Adds an event that isn't a Swift error (a hang or crash Apple reported through MetricKit),
    /// with an optional attachment for the sink (the payload's JSON).
    public func note(code: String, context: String, detail: String, attachment: Data? = nil) {
        Self.logger.notice("[\(code, privacy: .public)] \(context, privacy: .public): \(detail, privacy: .public)")
        append(Entry(date: Date(), code: code, context: context, detail: Redaction.scrub(detail), shown: false),
               attachment: attachment)
    }

    /// Sets (or, with nil, removes) the sink.
    public func setSink(_ newSink: Sink?) {
        sink.withLock { $0 = newSink }
    }

    /// Records `error`; returns true the first time `key` reaches `threshold` failures in a row in
    /// this session: the moment to show the user one alert about it. `succeeded(key)` resets the run.
    @discardableResult
    public func recordRepeating(_ error: Error, key: String, threshold: Int = 3) -> Bool {
        record(error, context: key)
        return state.withLock { state in
            state.repeats[key, default: 0] += 1
            guard state.repeats[key, default: 0] >= threshold, !state.announced.contains(key) else { return false }
            state.announced.insert(key)
            return true
        }
    }

    /// The thing behind `key` worked again: a later run of failures counts from zero (but is still
    /// announced at most once per session).
    public func succeeded(_ key: String) {
        state.withLock { _ = $0.repeats.removeValue(forKey: key) }
    }

    /// Something that should never fail did (a bundled resource is missing): a bug. Asserts in
    /// Debug so it's caught at the desk; recorded in Release.
    public func expected(_ what: String, context: String, file: StaticString = #fileID, line: UInt = #line) {
        Self.logger.fault("Unexpected failure in \(context, privacy: .public): \(what, privacy: .public) (\(file, privacy: .public):\(line, privacy: .public))")
        append(Entry(date: Date(), code: "BUG", context: context, detail: what, shown: false))
        #if DEBUG
            assertionFailure("\(context): \(what)")
        #endif
    }

    /// The history, oldest first (at most `capacity` entries, this and earlier sessions).
    public func entries() -> [Entry] {
        loadIfNeeded()
        return state.withLock { $0.entries }
    }

    /// Empties the history (Settings → Share Diagnostics → Clear).
    public func clear() {
        state.withLock { $0.entries = []; $0.loaded = true }
        guard let file else { return }
        writer.async { try? FileManager.default.removeItem(at: file) }
    }

    // MARK: Storage

    private func append(_ entry: Entry, attachment: Data? = nil) {
        loadIfNeeded()
        let snapshot: [Entry] = state.withLock { state in
            state.entries.append(entry)
            if state.entries.count > Self.capacity { state.entries.removeFirst(state.entries.count - Self.capacity) }
            return state.entries
        }
        save(snapshot)
        sink.withLock { $0 }?(entry, attachment)
    }

    private func loadIfNeeded() {
        guard let file, !state.withLock({ $0.loaded }) else { return }
        var loaded: [Entry] = []
        if let data = try? Data(contentsOf: file) {
            // One entry per line; a damaged line (a crash mid-write) is skipped, not fatal.
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            for line in data.split(separator: UInt8(ascii: "\n")) {
                if let entry = try? decoder.decode(Entry.self, from: Data(line)) { loaded.append(entry) }
            }
        }
        let fromDisk = loaded
        state.withLock { state in
            guard !state.loaded else { return }
            state.entries = Array((fromDisk + state.entries).suffix(Self.capacity))
            state.loaded = true
        }
    }

    /// Rewrites the whole (small, capped) file off the main thread. A failure here is only logged:
    /// the history is a convenience, and reporting it would recurse.
    private func save(_ entries: [Entry]) {
        guard let file else { return }
        writer.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var data = Data()
            for entry in entries {
                guard let line = try? encoder.encode(entry) else { continue }
                data.append(line)
                data.append(UInt8(ascii: "\n"))
            }
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                Self.logger.error("Couldn't save the error history: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Waits for pending writes (tests).
    func flush() { writer.sync {} }
}
