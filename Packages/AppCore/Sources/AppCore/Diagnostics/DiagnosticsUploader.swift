import Foundation
import MediaCore
import os

/// One problem, as reported to the developer: the error (code, what was being done, its scrubbed
/// description), where it happened (app version, system, device model) and the app's own recent
/// log, scrubbed. No account, server, title, token, address or name (`Redaction.scrub`).
public struct DiagnosticReport: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let occurredAt: Date
    public let code: String
    public let context: String
    public let detail: String
    /// Whether the user saw an alert or message for it.
    public let shown: Bool
    public let appVersion: String
    public let platform: String
    public let system: String
    public let device: String
    /// Random for each launch: groups one run's reports, and means nothing beyond it.
    public let session: String
    /// The app's log lines leading up to the problem.
    public let log: String
    /// A MetricKit crash or hang payload (JSON).
    public let attachment: Data?
}

/// Delivers reports (CloudKit in the app; a fake in tests).
public protocol DiagnosticReportSending: Sendable {
    /// Throws `DiagnosticSendError`; anything else counts as `.later`.
    func send(_ report: DiagnosticReport) async throws
}

public enum DiagnosticSendError: Error, Sendable {
    /// Not now (offline, no iCloud account, the service is busy): kept and tried again later.
    case later(String)
    /// Never (refused by the service): dropped.
    case rejected(String)
}

/// Sends a report to the developer whenever something goes wrong, while the user shares
/// diagnostics (Settings › About; on by default, PRIVACY.md). Fed by `ErrorReporter`'s sink.
///
/// - Each problem (code and context) is reported once per launch, at most `dailyLimit` a day, so
///   a failure that keeps happening, or a crash at every launch, can't flood anyone.
/// - A device with no connection isn't worth a report (`skippedCodes`).
/// - Reports wait on the device (at most `pendingLimit`, for `maxAge`) until they can be sent:
///   offline, or without an iCloud account, nothing is lost straight away.
/// - Turning sharing off drops whatever is waiting.
///
/// Its own failures only go to the log: recording them as problems would report the reporter.
public actor DiagnosticsUploader {
    public static let shared = DiagnosticsUploader(directory: ErrorReporter.defaultDirectory)

    static let dailyLimit = 25
    static let pendingLimit = 20
    static let maxAge: TimeInterval = 14 * 24 * 3600
    static let logWindow: TimeInterval = 30 * 60
    static let logLines = 300
    static let logBytes = 64 * 1024
    static let attachmentBytes = 512 * 1024
    static let skippedCodes: Set<String> = ["M-OFFLINE"]

    private struct Config {
        var sender: (any DiagnosticReportSending)?
        var enabled = false
    }

    private struct Allowance: Codable {
        var day: String
        var count: Int
    }

    private nonisolated let config = OSAllocatedUnfairLock(initialState: Config())
    private let session = UUID().uuidString
    private let pendingFile: URL?
    private let allowanceFile: URL?
    private let readLog: @Sendable () -> String
    private let now: @Sendable () -> Date
    private var reportedThisSession: Set<String> = []
    private var pending: [DiagnosticReport] = []
    private var allowance: Allowance?
    private var loaded = false
    private var sending = false
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.DiagnosticsUploader")

    /// - Parameters:
    ///   - directory: where waiting reports are kept; nil keeps them in memory.
    ///   - readLog: the log lines a report carries.
    public init(directory: URL?,
                readLog: @escaping @Sendable () -> String = DiagnosticsUploader.recentLog,
                now: @escaping @Sendable () -> Date = Date.init) {
        pendingFile = directory?.appendingPathComponent("pending-reports.json")
        allowanceFile = directory?.appendingPathComponent("report-allowance.json")
        self.readLog = readLog
        self.now = now
    }

    /// Connects to `reporter` and sends anything left from earlier launches. Without a sender (a
    /// build without the iCloud entitlement) nothing is kept or sent.
    public nonisolated func start(sender: (any DiagnosticReportSending)?, enabled: Bool, reporter: ErrorReporter = .shared) {
        config.withLock { $0 = Config(sender: sender, enabled: enabled) }
        reporter.setSink { [weak self] entry, attachment in
            guard let self else { return }
            Task { await self.submit(entry, attachment: attachment) }
        }
        Task { await self.flush() }
    }

    /// The user's choice (Settings). Off drops the reports waiting to be sent.
    public nonisolated func setEnabled(_ enabled: Bool) {
        config.withLock { $0.enabled = enabled }
        Task { await self.enabledChanged(enabled) }
    }

    /// Reports waiting to be sent (tests, and the Diagnostics screen).
    public func waiting() -> [DiagnosticReport] {
        loadIfNeeded()
        return pending
    }

    // MARK: Reporting

    func submit(_ entry: ErrorReporter.Entry, attachment: Data?) async {
        let config = config.withLock { $0 }
        guard config.enabled, config.sender != nil, !Self.skippedCodes.contains(entry.code) else { return }
        guard reportedThisSession.insert("\(entry.code)|\(entry.context)").inserted else { return }
        loadIfNeeded()
        guard takeAllowance() else {
            Self.logger.notice("Daily report limit reached; \(entry.code, privacy: .public) not reported")
            return
        }
        let report = DiagnosticReport(
            id: UUID(), occurredAt: entry.date, code: entry.code, context: entry.context, detail: entry.detail,
            shown: entry.shown, appVersion: DeviceInfo.appVersion, platform: DeviceInfo.platform,
            system: DeviceInfo.system, device: DeviceInfo.model, session: session,
            log: Self.tail(readLog(), bytes: Self.logBytes), attachment: attachment.flatMap(Self.scrubbed))
        pending.append(report)
        if pending.count > Self.pendingLimit { pending.removeFirst(pending.count - Self.pendingLimit) }
        savePending()
        await flush()
    }

    /// Sends what's waiting, oldest first; stops at the first that has to wait.
    func flush() async {
        guard !sending else { return }   // the loop running already picks up new reports
        sending = true
        defer { sending = false }
        loadIfNeeded()
        let cutoff = now().addingTimeInterval(-Self.maxAge)
        pending.removeAll { $0.occurredAt < cutoff }
        while let report = pending.first {
            let config = config.withLock { $0 }
            guard config.enabled, let sender = config.sender else { break }
            do {
                try await sender.send(report)
                Self.logger.info("Sent report \(report.id, privacy: .public) [\(report.code, privacy: .public)]")
            } catch DiagnosticSendError.rejected(let reason) {
                Self.logger.error("Report \(report.code, privacy: .public) refused, dropped: \(reason, privacy: .public)")
            } catch {
                Self.logger.notice("Reports wait for later: \(String(describing: error), privacy: .public)")
                break
            }
            // By id: sharing may have been turned off (and the list emptied) during the send.
            pending.removeAll { $0.id == report.id }
            savePending()
        }
        savePending()
    }

    private func enabledChanged(_ enabled: Bool) async {
        if enabled {
            await flush()
        } else {
            loadIfNeeded()
            pending = []
            savePending()
        }
    }

    /// One more report today, if the limit allows.
    private func takeAllowance() -> Bool {
        let day = ISO8601DateFormatter.string(from: now(), timeZone: .current, formatOptions: .withFullDate)
        var current = allowance.flatMap { $0.day == day ? $0 : nil } ?? Allowance(day: day, count: 0)
        guard current.count < Self.dailyLimit else { return false }
        current.count += 1
        allowance = current
        write(current, to: allowanceFile)
        return true
    }

    // MARK: Content

    /// The app's log for the last half hour, newest `logLines` lines, scrubbed.
    public static let recentLog: @Sendable () -> String = {
        DiagnosticsReport.recentLog(since: Date().addingTimeInterval(-logWindow), limit: logLines).joined(separator: "\n")
    }

    /// The end of `text`, at most `bytes` long (the newest lines matter most).
    static func tail(_ text: String, bytes: Int) -> String {
        let utf8 = text.utf8
        guard utf8.count > bytes else { return text }
        let start = utf8.index(utf8.endIndex, offsetBy: -bytes)
        return "…" + String(decoding: utf8[start...], as: UTF8.self)
    }

    /// A payload with anything identifying scrubbed; nil when it's too big to send whole.
    static func scrubbed(_ data: Data) -> Data? {
        let text = Redaction.scrub(String(decoding: data, as: UTF8.self))
        let result = Data(text.utf8)
        return result.count <= attachmentBytes ? result : nil
    }

    // MARK: Storage

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let pendingFile, let data = try? Data(contentsOf: pendingFile) {
            do {
                // Earlier launches' reports go first; anything already queued this launch follows.
                pending = try decoder.decode([DiagnosticReport].self, from: data) + pending
            } catch {
                Self.logger.error("Waiting reports unreadable, dropped: \(String(describing: error), privacy: .public)")
            }
        }
        if let allowanceFile, let data = try? Data(contentsOf: allowanceFile) {
            allowance = try? decoder.decode(Allowance.self, from: data)
        }
    }

    private func savePending() {
        guard let pendingFile else { return }
        if pending.isEmpty {
            do {
                try FileManager.default.removeItem(at: pendingFile)
            } catch CocoaError.fileNoSuchFile {
            } catch {
                Self.logger.error("Couldn't remove sent reports: \(String(describing: error), privacy: .public)")
            }
        } else {
            write(pending, to: pendingFile)
        }
    }

    private func write(_ value: some Encodable, to file: URL?) {
        guard let file else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(value).write(to: file, options: .atomic)
        } catch {
            Self.logger.error("Couldn't save \(file.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }
}
