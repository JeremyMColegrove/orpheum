import Foundation
import MediaCore
import OSLog

/// The text "Share Diagnostics" hands to the share sheet: what the user sees before sending, and
/// sent only where they choose. (Automatic reports are `DiagnosticsUploader`'s.) Everything that came from errors or logs is scrubbed
/// (`Redaction.scrub`): no tokens, addresses, host names, emails or user folders.
public enum DiagnosticsReport {
    /// - Parameters:
    ///   - appVersion: "1.0.0 (12)".
    ///   - logWindow: how far back the unified log is read (this run of the app only).
    public static func make(appVersion: String, reporter: ErrorReporter = .shared,
                            metricKit: MetricKitSubscriber = .shared, logWindow: TimeInterval = 24 * 3600) -> String {
        var lines: [String] = []
        lines.append("Orpheum diagnostics")
        lines.append("Created: \(ISO8601DateFormatter().string(from: Date()))")
        lines.append("Version: \(appVersion)")
        lines.append("System: \(DeviceInfo.system)")
        lines.append("Device: \(DeviceInfo.model)")
        lines.append("")

        let entries = reporter.entries()
        lines.append("== Recent problems (\(entries.count), oldest first)")
        let formatter = ISO8601DateFormatter()
        for entry in entries {
            lines.append("\(formatter.string(from: entry.date))  [\(entry.code)] \(entry.context)\(entry.shown ? " (shown)" : ""): \(entry.detail)")
        }
        lines.append("")

        let payloads = metricKit.savedPayloads()
        lines.append("== Apple diagnostics (MetricKit, \(payloads.count) saved)")
        for url in payloads {
            guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { continue }
            lines.append("-- \(url.lastPathComponent)")
            lines.append(Redaction.scrub(text))
        }
        lines.append("")

        lines.append("== Log (this run, last \(Int(logWindow / 3600)) h)")
        lines.append(contentsOf: recentLog(since: Date().addingTimeInterval(-logWindow)))
        return lines.joined(separator: "\n")
    }

    /// The app's own unified-log lines from this run (the system keeps no older ones for the app
    /// to read). Private values are already redacted by the log; the rest is scrubbed again.
    static func recentLog(since date: Date, limit: Int = 2000) -> [String] {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let entries = try store.getEntries(at: store.position(date: date),
                                               matching: NSPredicate(format: "subsystem == %@", AppLog.subsystem))
            var lines: [String] = []
            let formatter = ISO8601DateFormatter()
            for case let entry as OSLogEntryLog in entries {
                lines.append("\(formatter.string(from: entry.date)) \(entry.category) \(Redaction.scrub(entry.composedMessage))")
            }
            return Array(lines.suffix(limit))
        } catch {
            return ["(the log couldn't be read: \(error.localizedDescription))"]
        }
    }
}
