import Foundation
import MediaCore
import os
#if canImport(MetricKit)
import MetricKit
#endif

/// Receives the diagnostics Apple collects about the app itself (crashes, hangs, CPU and disk
/// exceptions) through MetricKit: a line in the error history (which, while the user shares
/// diagnostics, sends a report with the payload attached, as `DiagnosticsUploader` does for any
/// problem) and the payload under Application Support/Diagnostics/metrickit (the newest `keep`),
/// for "Share Diagnostics". Daily metrics are kept on the device only.
///
/// MetricKit exists on iOS and macOS; on Apple TV this does nothing.
public final class MetricKitSubscriber: NSObject, @unchecked Sendable {
    public static let shared = MetricKitSubscriber(directory: ErrorReporter.defaultDirectory?.appendingPathComponent("metrickit", isDirectory: true))

    static let keep = 10
    private let directory: URL?
    private let started = OSAllocatedUnfairLock(initialState: false)
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.MetricKit")

    init(directory: URL?) {
        self.directory = directory
    }

    /// Subscribes (once).
    public func start() {
        guard !started.withLock({ let was = $0; $0 = true; return was }) else { return }
        #if canImport(MetricKit) && !os(tvOS)
        MXMetricManager.shared.add(self)
        #endif
    }

    /// The saved payloads, newest first.
    public func savedPayloads() -> [URL] {
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return [] }
        return files.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    func save(_ json: Data, kind: String) {
        guard let directory else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            try json.write(to: directory.appendingPathComponent("\(stamp)-\(kind).json"), options: .atomic)
            for old in savedPayloads().dropFirst(Self.keep) { try? FileManager.default.removeItem(at: old) }
        } catch {
            Self.logger.error("Couldn't save a MetricKit payload: \(String(describing: error), privacy: .public)")
        }
    }
}

#if canImport(MetricKit) && !os(tvOS)
extension MetricKitSubscriber: MXMetricManagerSubscriber {
    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            let counts = [
                ("crash", payload.crashDiagnostics?.count ?? 0),
                ("hang", payload.hangDiagnostics?.count ?? 0),
                ("cpu", payload.cpuExceptionDiagnostics?.count ?? 0),
                ("disk-write", payload.diskWriteExceptionDiagnostics?.count ?? 0),
            ].filter { $0.1 > 0 }
            let summary = counts.map { "\($0.1) \($0.0)" }.joined(separator: ", ")
            let json = payload.jsonRepresentation()
            ErrorReporter.shared.note(code: "MX-DIAG", context: "MetricKit",
                                      detail: summary.isEmpty ? "diagnostic payload" : summary, attachment: json)
            save(json, kind: "diagnostic")
        }
    }

    public func didReceive(_ payloads: [MXMetricPayload]) {
        // Daily metrics (launch time, hang rate, memory): kept for the export, not logged as problems.
        for payload in payloads { save(payload.jsonRepresentation(), kind: "metrics") }
    }
}
#endif
