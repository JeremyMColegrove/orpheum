import CloudKit
import Foundation

/// Saves each report as an `ErrorReport` record in the public database of the app's CloudKit
/// container, where the developer reads them (CloudKit Console; setup in docs/diagnostics.md).
///
/// Writing to a public database needs the user signed in to iCloud; without an account the
/// report waits (`DiagnosticSendError.later`). The record's ID is the report's, so a report sent
/// twice (the app quit before it knew) is saved once.
public struct CloudKitReportSender: DiagnosticReportSending {
    public static let recordType = "ErrorReport"
    /// The Info.plist key naming the container. It's set only in builds signed with the iCloud
    /// entitlement (project.yml): `CKContainer` crashes the app without it.
    public static let infoKey = "OrpheumDiagnosticsContainer"

    public let containerID: String

    public init(containerID: String) {
        self.containerID = containerID
    }

    /// The container this build may use, or nil (no entitlement: nothing is sent).
    public static func fromBundle(_ bundle: Bundle = .main) -> CloudKitReportSender? {
        guard let id = bundle.object(forInfoDictionaryKey: infoKey) as? String,
              id.hasPrefix("iCloud."), !id.contains("$(") else { return nil }
        return CloudKitReportSender(containerID: id)
    }

    public func send(_ report: DiagnosticReport) async throws {
        let container = CKContainer(identifier: containerID)
        let status: CKAccountStatus
        do {
            status = try await container.accountStatus()
        } catch {
            throw DiagnosticSendError.later("iCloud account status: \(error)")
        }
        guard status == .available else { throw DiagnosticSendError.later("no iCloud account (status \(status.rawValue))") }

        let record = Self.record(for: report)
        var attachmentFile: URL?
        if let attachment = report.attachment {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("report-\(report.id.uuidString).json")
            do {
                try attachment.write(to: file, options: .atomic)
                record["attachment"] = CKAsset(fileURL: file)
                attachmentFile = file
            } catch {
                record["detail"] = report.detail + " (payload not attached: \(error.localizedDescription))"
            }
        }
        defer {
            if let attachmentFile { try? FileManager.default.removeItem(at: attachmentFile) }  // a temporary file
        }

        do {
            _ = try await container.publicCloudDatabase.save(record)
        } catch let error as CKError {
            switch error.code {
            case .serverRecordChanged:
                return   // saved before
            case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy,
                 .notAuthenticated, .accountTemporarilyUnavailable, .quotaExceeded:
                throw DiagnosticSendError.later("CloudKit \(error.code.rawValue): \(error.localizedDescription)")
            default:
                throw DiagnosticSendError.rejected("CloudKit \(error.code.rawValue): \(error.localizedDescription)")
            }
        }
    }

    /// The record's fields (CloudKit creates the record type from the first one; docs/diagnostics.md).
    static func record(for report: DiagnosticReport) -> CKRecord {
        let record = CKRecord(recordType: recordType, recordID: CKRecord.ID(recordName: report.id.uuidString))
        record["occurredAt"] = report.occurredAt
        record["code"] = report.code
        record["context"] = report.context
        record["detail"] = report.detail
        record["shown"] = report.shown ? 1 : 0
        record["appVersion"] = report.appVersion
        record["platform"] = report.platform
        record["system"] = report.system
        record["device"] = report.device
        record["session"] = report.session
        record["log"] = report.log
        return record
    }
}
