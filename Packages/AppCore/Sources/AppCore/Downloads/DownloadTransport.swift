import Foundation
import MediaCore

/// One request for part of a file: the bytes from `offset`, at most `length` of them (nil: to the end).
struct TransferRequest: Sendable, Equatable {
    let downloadID: String
    let source: PlaybackSource
    let offset: Int64
    let length: Int64?
    let allowsCellular: Bool

    /// Names the system's task, so a relaunch can tell which download and piece it belongs to.
    var taskName: String { Self.taskName(downloadID: downloadID, offset: offset) }

    static func taskName(downloadID: String, offset: Int64) -> String { "\(downloadID)|\(offset)" }

    static func parse(taskName: String) -> (downloadID: String, offset: Int64)? {
        let parts = taskName.split(separator: "|")
        guard parts.count == 2, let offset = Int64(parts[1]) else { return nil }
        return (String(parts[0]), offset)
    }

    var urlRequest: URLRequest {
        var request = URLRequest(url: source.url)
        for (name, value) in source.headers { request.setValue(value, forHTTPHeaderField: name) }
        if offset > 0 || length != nil {
            let end = length.map { String(offset + $0 - 1) } ?? ""
            request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
        }
        request.allowsCellularAccess = allowsCellular
        request.allowsExpensiveNetworkAccess = allowsCellular
        request.allowsConstrainedNetworkAccess = allowsCellular
        return request
    }
}

/// What a transport reports, on its `events` stream.
enum TransferEvent: Sendable, Equatable {
    /// Bytes received so far by this request. `total`: the whole file's length, when the answer's
    /// headers say (a converted file's length is known only from them).
    case progress(downloadID: String, offset: Int64, received: Int64, total: Int64?)
    /// The bytes asked for, in a file the receiver now owns (and must delete). `total` is the whole
    /// file's length when the server said. `ignoredRange`: the server sent the whole file (200)
    /// instead of the range asked for.
    case finished(downloadID: String, offset: Int64, file: URL, total: Int64?, ignoredRange: Bool)
    case failed(downloadID: String, offset: Int64, TransferFailure)
}

enum TransferFailure: Error, Sendable, Equatable {
    case http(status: Int)
    /// The connection failed; `offline` when the device has no network at all.
    case network(offline: Bool)
    /// Stopped on purpose (pause, remove, the network changed).
    case cancelled
    /// The file couldn't be kept on this device; `full` when there was no space.
    case local(full: Bool)
}

/// Fetches pieces of files. The live one runs them in the system's background download service,
/// so they carry on while the app is suspended and are still running after a relaunch.
protocol DownloadTransport: AnyObject, Sendable {
    var events: AsyncStream<TransferEvent> { get }
    func start(_ request: TransferRequest)
    /// Stops the download's request, if any; it ends with `.failed(.cancelled)`.
    func cancel(downloadID: String)
    /// Requests still running from before a relaunch.
    func running() async -> [(downloadID: String, offset: Int64)]
}

extension TransferFailure {
    static func from(_ error: Error) -> TransferFailure {
        guard let error = error as? URLError else {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError { return .local(full: true) }
            return .network(offline: false)
        }
        switch error.code {
        case .cancelled: return .cancelled
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return .network(offline: true)
        case .cannotWriteToFile, .cannotCreateFile, .cannotMoveFile: return .local(full: false)
        default: return .network(offline: false)
        }
    }
}

extension HTTPURLResponse {
    /// The whole file's length, from `Content-Range: bytes 0-15/116562935` (206) or the length of
    /// a whole-file answer (200).
    var totalFileLength: Int64? {
        if statusCode == 206 {
            guard let range = value(forHTTPHeaderField: "Content-Range"),
                  let total = range.split(separator: "/").last.flatMap({ Int64($0) }) else { return nil }
            return total
        }
        return expectedContentLength >= 0 ? expectedContentLength : nil
    }
}
