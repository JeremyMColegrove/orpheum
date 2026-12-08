import Foundation
import MediaCore
import os

/// `DownloadTransport` over a background `URLSession`: transfers run in the system's download
/// service, so they continue while the app is suspended and survive a relaunch.
///
/// A failed request's resume data is kept, so retrying the same piece continues inside it instead
/// of starting the piece again. Finished pieces are moved to `staging` before the delegate call
/// returns (the system deletes its copy afterwards).
final class BackgroundTransport: NSObject, DownloadTransport, @unchecked Sendable {
    let events: AsyncStream<TransferEvent>
    private let continuation: AsyncStream<TransferEvent>.Continuation
    private let staging: URL
    private let lock = NSLock()
    // Guarded by `lock`.
    private var resumeData: [String: Data] = [:]
    private var eventsFinished: [@Sendable () -> Void] = []
    /// The system finished delivering before anyone waited.
    private var deliveredUnasked = false
    private var session: URLSession!

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Downloads")

    /// The one background session of the app (the system allows one delegate per identifier).
    static let shared: BackgroundTransport? = {
        guard let folder = DownloadFiles.defaultFolder else { return nil }
        return BackgroundTransport(identifier: identifier, staging: folder.appendingPathComponent("Staging", isDirectory: true))
    }()

    static let identifier = (Bundle.main.bundleIdentifier ?? "Orpheum") + ".downloads"

    init(identifier: String, staging: URL) {
        (events, continuation) = AsyncStream.makeStream(of: TransferEvent.self)
        self.staging = staging
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.isDiscretionary = false
        #if os(iOS)
        configuration.sessionSendsLaunchEvents = true
        #endif
        configuration.httpMaximumConnectionsPerHost = 4
        // Per request (`TransferRequest.urlRequest`); the session itself allows everything.
        configuration.allowsCellularAccess = true
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func start(_ request: TransferRequest) {
        let saved = lock.withLock { resumeData.removeValue(forKey: request.taskName) }
        let task = saved.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: request.urlRequest)
        task.taskDescription = request.taskName
        task.resume()
    }

    func cancel(downloadID: String) {
        session.getAllTasks { tasks in
            for task in tasks where task.taskDescription.flatMap(TransferRequest.parse)?.downloadID == downloadID {
                if let download = task as? URLSessionDownloadTask {
                    // The resume data arrives with the failure too (`didCompleteWithError`), and is kept there.
                    download.cancel(byProducingResumeData: { _ in })
                } else {
                    task.cancel()
                }
            }
        }
    }

    func running() async -> [(downloadID: String, offset: Int64)] {
        await session.allTasks.compactMap { task in
            guard task.state == .running || task.state == .suspended else { return nil }
            return task.taskDescription.flatMap(TransferRequest.parse)
        }
    }

    /// Waits until the system has delivered every event it held for the app (an iOS relaunch for
    /// background transfers).
    func backgroundEventsDelivered() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = lock.withLock {
                if deliveredUnasked {
                    deliveredUnasked = false
                    return true
                }
                eventsFinished.append { continuation.resume() }
                return false
            }
            if done { continuation.resume() }
        }
    }
}

extension BackgroundTransport: URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let name = downloadTask.taskDescription.flatMap(TransferRequest.parse) else { return }
        let response = downloadTask.response as? HTTPURLResponse
        let total = response.flatMap { (200..<300).contains($0.statusCode) ? $0.totalFileLength : nil }
        continuation.yield(.progress(downloadID: name.downloadID, offset: name.offset, received: totalBytesWritten, total: total))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let name = downloadTask.taskDescription.flatMap(TransferRequest.parse) else { return }
        guard let response = downloadTask.response as? HTTPURLResponse else {
            continuation.yield(.failed(downloadID: name.downloadID, offset: name.offset, .network(offline: false)))
            return
        }
        guard response.statusCode == 200 || response.statusCode == 206 else {
            Self.logger.info("A download was refused: HTTP \(response.statusCode)")
            continuation.yield(.failed(downloadID: name.downloadID, offset: name.offset, .http(status: response.statusCode)))
            return
        }
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let kept = staging.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: location, to: kept)
            continuation.yield(.finished(downloadID: name.downloadID, offset: name.offset, file: kept,
                                         total: response.totalFileLength, ignoredRange: name.offset > 0 && response.statusCode == 200))
        } catch {
            Self.logger.error("Couldn't keep a downloaded piece: \(String(describing: error), privacy: .public)")
            continuation.yield(.failed(downloadID: name.downloadID, offset: name.offset, TransferFailure.from(error)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Success was reported by `didFinishDownloadingTo` (or a refusal there).
        guard let error, let name = task.taskDescription.flatMap(TransferRequest.parse) else { return }
        if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data, let taskName = task.taskDescription {
            lock.withLock { resumeData[taskName] = data }
        }
        continuation.yield(.failed(downloadID: name.downloadID, offset: name.offset, TransferFailure.from(error)))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let waiting = lock.withLock {
            defer { eventsFinished = [] }
            if eventsFinished.isEmpty { deliveredUnasked = true }
            return eventsFinished
        }
        waiting.forEach { $0() }
    }
}

/// For the iPhone app's scene: the system relaunches the app to hand over finished transfers.
public enum BackgroundDownloads {
    /// The background session's identifier (`.backgroundTask(.urlSession(_:))`).
    public static var identifier: String { BackgroundTransport.identifier }

    /// Reconnects to the session and waits until the system has delivered everything it held.
    public static func deliverEvents() async {
        await BackgroundTransport.shared?.backgroundEventsDelivered()
    }
}
