/// Every failure a backend reports. Other modules switch on these; they never see URLError,
/// HTTP status codes or a backend's own error types.
public enum MediaError: Error, Equatable, Sendable {
    /// The account sign-in is missing, invalid or revoked. The user must sign in again.
    case unauthorized
    /// One server refused our credential (for example, its owner stopped sharing it). The account
    /// itself may still be fine, and other servers keep working.
    case serverAccessDenied
    /// No connection could be made: wrong address, host down, refused. See also the three more
    /// specific connectivity cases below; `isConnectivity` covers all four.
    case serverUnreachable
    /// This device has no network connection.
    case offline
    /// The server didn't answer in time.
    case timedOut
    /// A secure (TLS) connection couldn't be set up: certificate or protocol problem.
    case secureConnectionFailed
    /// The server refused playback away from its own network (a subscription requirement).
    case remoteStreamingNotAllowed
    /// The resource does not exist, or (for sign-in codes) it has expired.
    case notFound
    /// The response did not have the shape we expected.
    case decoding(underlying: String)
    /// A household member's PIN was wrong (switching users).
    case wrongPIN
    /// The backend doesn't offer this (e.g. household users on a backend without them).
    case unsupported
    /// Any other unsuccessful HTTP status.
    case http(status: Int)
}

public extension MediaError {
    /// The server couldn't be reached at all (as opposed to answering with a refusal). Code that
    /// treats "unreachable" specially (keep polling, fall back to the cache, offer Try Again)
    /// checks this, so a more precise case never changes behaviour.
    var isConnectivity: Bool {
        switch self {
        case .serverUnreachable, .offline, .timedOut, .secureConnectionFailed: true
        default: false
        }
    }
}

/// A short, stable code for an error, shown in alerts ("Error code: M-OFFLINE") and kept in the
/// diagnostics log, so a report from a user can be matched to the exact failure.
public protocol DiagnosticCoded {
    var diagnosticCode: String { get }
}

extension MediaError: DiagnosticCoded {
    public var diagnosticCode: String {
        switch self {
        case .unauthorized: "M-AUTH"
        case .serverAccessDenied: "M-DENIED"
        case .serverUnreachable: "M-UNREACH"
        case .offline: "M-OFFLINE"
        case .timedOut: "M-TIMEOUT"
        case .secureConnectionFailed: "M-TLS"
        case .remoteStreamingNotAllowed: "M-REMOTE"
        case .notFound: "M-404"
        case .decoding: "M-DECODE"
        case .wrongPIN: "M-PIN"
        case .unsupported: "M-UNSUP"
        case let .http(status): "M-HTTP\(status)"
        }
    }
}

extension PlaylistRejection: DiagnosticCoded {
    public var diagnosticCode: String {
        switch self {
        case .smartPlaylist: "PL-SMART"
        case .wrongKind: "PL-KIND"
        case .otherServer: "PL-SERVER"
        case .emptyTitle: "PL-TITLE"
        case .noItems: "PL-EMPTY"
        }
    }
}
