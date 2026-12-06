import Foundation
import MediaCore

extension ClientInfo {
    /// Sent on every Plex request. Plex ties sign-in PINs to `clientIdentifier`: a PIN can only
    /// be polled with the identifier that created it.
    func plexHeaders(token: String?) -> [String: String] {
        var headers = [
            "Accept": "application/json",
            "X-Plex-Product": product,
            "X-Plex-Version": version,
            "X-Plex-Client-Identifier": clientIdentifier,
            "X-Plex-Platform": platform,
            "X-Plex-Platform-Version": platformVersion,
            "X-Plex-Device": device,
            "X-Plex-Device-Name": deviceName,
        ]
        if let token { headers["X-Plex-Token"] = token }
        return headers
    }
}

extension MediaError {
    /// - Parameter unauthorized: what a 401 means here. plex.tv: the account sign-in is invalid.
    ///   A media server: only that server refused us (`serverAccessDenied`).
    static func from(status: Int, unauthorized: MediaError = .unauthorized) -> MediaError? {
        switch status {
        case 200..<300: nil
        case 401: unauthorized
        case 404: .notFound
        default: .http(status: status)
        }
    }

    static func from(_ error: Error) -> Error {
        if error is MediaError || error is CancellationError { return error }
        if let urlError = error as? URLError { return from(urlError.code) }
        if error is DecodingError { return MediaError.decoding(underlying: String(describing: error)) }
        return error
    }

    /// The user-meaningful kind of network failure: "you're offline" and "the server timed out"
    /// call for different advice than "the server can't be reached".
    static func from(_ code: URLError.Code) -> Error {
        switch code {
        case .cancelled:
            CancellationError()
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
            MediaError.offline
        case .timedOut:
            MediaError.timedOut
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired, .appTransportSecurityRequiresSecureConnection:
            MediaError.secureConnectionFailed
        default:
            MediaError.serverUnreachable
        }
    }
}
