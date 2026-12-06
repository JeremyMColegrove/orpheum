import Foundation
import MediaCore
import os
import Testing
@testable import AppCore

/// Records what it was asked to send; fails with `failure` while it's set.
final class FakeReportSender: DiagnosticReportSending, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock<(sent: [DiagnosticReport], failure: DiagnosticSendError?)>(initialState: ([], nil))

    var sent: [DiagnosticReport] { state.withLock { $0.sent } }
    func fail(with failure: DiagnosticSendError?) { state.withLock { $0.failure = failure } }

    func send(_ report: DiagnosticReport) async throws {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.sent.append(report)
        }
    }
}

@Suite struct DiagnosticsUploaderTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("uploader-\(UUID().uuidString)")
    let sender = FakeReportSender()

    func uploader(enabled: Bool = true, sender: (any DiagnosticReportSending)? = nil) -> DiagnosticsUploader {
        let uploader = DiagnosticsUploader(directory: directory, readLog: { "line 1\nline 2" })
        uploader.start(sender: sender ?? self.sender, enabled: enabled, reporter: ErrorReporter(directory: nil))
        return uploader
    }

    func entry(_ code: String, context: String = "Test.action", detail: String = "it broke") -> ErrorReporter.Entry {
        ErrorReporter.Entry(date: Date(), code: code, context: context, detail: detail, shown: true)
    }

    @Test func aProblemIsSentWithWhereItHappenedAndTheLog() async {
        let uploader = uploader()
        await uploader.submit(entry("P-NET"), attachment: Data("{\"host\":\"https://10.0.0.5:32400/x?X-Plex-Token=abc\"}".utf8))
        let report = try? #require(sender.sent.first)
        #expect(sender.sent.count == 1)
        #expect(report?.code == "P-NET")
        #expect(report?.context == "Test.action")
        #expect(report?.shown == true)
        #expect(report?.log == "line 1\nline 2")
        #expect(report?.platform == DeviceInfo.platform)
        let attachment = report?.attachment.map { String(decoding: $0, as: UTF8.self) } ?? ""
        #expect(!attachment.contains("abc"))
        #expect(!attachment.contains("10.0.0.5"))
        #expect(await uploader.waiting().isEmpty)
    }

    @Test func theSameProblemIsSentOncePerLaunch() async {
        let uploader = uploader()
        await uploader.submit(entry("P-NET"), attachment: nil)
        await uploader.submit(entry("P-NET"), attachment: nil)
        await uploader.submit(entry("P-NET", context: "Other.action"), attachment: nil)
        #expect(sender.sent.map(\.context) == ["Test.action", "Other.action"])
    }

    @Test func nothingIsSentWhenSharingIsOffOrOffline() async {
        let off = uploader(enabled: false)
        await off.submit(entry("P-NET"), attachment: nil)
        let on = uploader()
        await on.submit(entry("M-OFFLINE"), attachment: nil)
        #expect(sender.sent.isEmpty)
        #expect(await off.waiting().isEmpty)
    }

    @Test func aBuildWithoutCloudKitKeepsNothing() async {
        let uploader = DiagnosticsUploader(directory: directory, readLog: { "" })
        uploader.start(sender: nil, enabled: true, reporter: ErrorReporter(directory: nil))
        await uploader.submit(entry("P-NET"), attachment: nil)
        #expect(await uploader.waiting().isEmpty)
    }

    @Test func reportsWaitUntilTheyCanBeSentEvenAcrossLaunches() async {
        sender.fail(with: .later("offline"))
        let first = uploader()
        await first.submit(entry("P-NET"), attachment: nil)
        await first.submit(entry("M-404"), attachment: nil)
        #expect(sender.sent.isEmpty)
        #expect(await first.waiting().map(\.code) == ["P-NET", "M-404"])

        // The next launch sends them, oldest first.
        sender.fail(with: nil)
        let next = uploader()
        await next.flush()
        #expect(sender.sent.map(\.code) == ["P-NET", "M-404"])
        #expect(await next.waiting().isEmpty)
    }

    @Test func aRefusedReportIsDropped() async {
        sender.fail(with: .rejected("bad record"))
        let uploader = uploader()
        await uploader.submit(entry("P-NET"), attachment: nil)
        #expect(await uploader.waiting().isEmpty)
    }

    @Test func turningSharingOffDropsWaitingReports() async throws {
        sender.fail(with: .later("offline"))
        let uploader = uploader()
        await uploader.submit(entry("P-NET"), attachment: nil)
        uploader.setEnabled(false)
        // setEnabled hands the clearing to the actor; wait for it.
        for _ in 0..<100 where await !uploader.waiting().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await uploader.waiting().isEmpty)
    }

    @Test func atMostTheDailyLimitIsSent() async {
        let uploader = uploader()
        for index in 0..<(DiagnosticsUploader.dailyLimit + 5) {
            await uploader.submit(entry("P-NET", context: "Action\(index)"), attachment: nil)
        }
        #expect(sender.sent.count == DiagnosticsUploader.dailyLimit)
    }

    @Test func longLogsKeepTheirEnd() {
        let log = String(repeating: "a", count: 100) + "END"
        let tail = DiagnosticsUploader.tail(log, bytes: 10)
        #expect(tail.hasSuffix("END"))
        #expect(tail.utf8.count <= 10 + "…".utf8.count)
        #expect(DiagnosticsUploader.tail("short", bytes: 10) == "short")
    }

    @Test func tooBigAPayloadIsLeftOut() {
        #expect(DiagnosticsUploader.scrubbed(Data(count: DiagnosticsUploader.attachmentBytes + 1)) == nil)
    }
}

@Suite struct ErrorReporterTests {
    @Test func everyEntryReachesTheSinkScrubbed() {
        let reporter = ErrorReporter(directory: nil)
        let received = OSAllocatedUnfairLock<[ErrorReporter.Entry]>(initialState: [])
        reporter.setSink { entry, _ in received.withLock { $0.append(entry) } }
        reporter.record(URLError(.badServerResponse, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://plex.example.com:32400/a?X-Plex-Token=secret"]),
                        context: "Test.record")
        reporter.record(CancellationError(), context: "Test.cancelled")
        let entries = received.withLock { $0 }
        #expect(entries.map(\.context) == ["Test.record"])
        #expect(!(entries.first?.detail.contains("secret") ?? true))
        #expect(!(entries.first?.detail.contains("plex.example.com") ?? true))
    }

    @Test func historyIsKeptOnDisk() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("reporter-\(UUID().uuidString)")
        let reporter = ErrorReporter(directory: directory)
        reporter.record(MediaError.notFound, context: "Test.saved", shown: true)
        reporter.flush()
        let reopened = ErrorReporter(directory: directory)
        #expect(reopened.entries().map(\.code) == ["M-404"])
    }

    @Test func aRepeatingFailureIsAnnouncedOnce() {
        let reporter = ErrorReporter(directory: nil)
        let results = (0..<5).map { _ in reporter.recordRepeating(MediaError.serverUnreachable, key: "Sync", threshold: 3) }
        #expect(results == [false, false, true, false, false])
    }
}

@Suite struct DiagnosticsSettingTests {
    @MainActor @Test func sharingIsOnByDefaultAndRemembered() {
        let store = InMemorySettingsStore()
        let settings = AppSettings(store: store)
        #expect(settings.shareDiagnostics)
        var told: [Bool] = []
        settings.onShareDiagnosticsChange = { told.append($0) }
        settings.shareDiagnostics = false
        #expect(told == [false])
        #expect(!AppSettings(store: store).shareDiagnostics)
    }

    @Test func aBuildWithoutTheContainerKeySendsNothing() {
        // The test bundle has no OrpheumDiagnosticsContainer key (and no iCloud entitlement).
        #expect(CloudKitReportSender.fromBundle(Bundle(for: FakeReportSender.self)) == nil)
    }

    @Test func recordCarriesTheReportsFields() {
        let report = DiagnosticReport(id: UUID(), occurredAt: Date(timeIntervalSince1970: 0), code: "P-NET", context: "Player.open",
                                      detail: "d", shown: false, appVersion: "1.0.0 (1)", platform: "tvOS", system: "s",
                                      device: "AppleTV14,1", session: "x", log: "l", attachment: nil)
        let record = CloudKitReportSender.record(for: report)
        #expect(record.recordType == "ErrorReport")
        #expect(record.recordID.recordName == report.id.uuidString)
        #expect(record["code"] as? String == "P-NET")
        #expect(record["shown"] as? Int == 0)
        #expect(record["log"] as? String == "l")
    }
}
