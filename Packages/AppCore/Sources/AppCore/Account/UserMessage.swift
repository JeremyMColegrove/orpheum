import DesignSystem
import Foundation
import MediaCore
import os
import PlaybackKit

/// Turns errors into words for the UI. One table, used by inline messages, alerts and the player's
/// failure panel. Every alert it builds for a failure carries an error code (`AlertContent.code`),
/// the same one `ErrorReporter` logs, so a user's report can be matched to the failure.
enum UserMessage {
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Errors")

    /// A sentence for inline display (e.g. the sign-in screen). `service` names who we were talking to.
    static func `for`(_ error: Error, service: String = "the server") -> String {
        alert(for: error, service: service).message
    }

    /// - Parameters:
    ///   - serverName: personalises server-specific messages.
    ///   - service: who we were talking to, for account-level failures (e.g. "Plex").
    static func alert(for error: Error, serverName: String? = nil, service: String = "the server") -> AlertContent {
        if let rejection = error as? PlaylistRejection { return alert(for: rejection) }
        if let error = error as? MediaError { return alert(for: error, serverName: serverName, service: service) }
        if let error = error as? PlaybackSession.SessionError { return alert(for: error, serverName: serverName) }
        if let error = error as? PlaybackError { return alert(for: error) }
        if let error = error as? SubtitleParseError {
            return AlertContent(title: "Subtitle Unreadable", message: "This subtitle file couldn't be read.", code: error.diagnosticCode)
        }
        if let error = error as? SecureStoreError {
            return AlertContent(title: "Keychain Problem",
                                message: "Orpheum couldn't use the Keychain, where your sign-in is kept. Restarting the device usually fixes this.",
                                retryTitle: "Try Again", code: error.diagnosticCode)
        }
        if let error = error as? URLError {
            // Backends map these to MediaError; one that slips through still gets the right words.
            return alert(for: error.code == .notConnectedToInternet ? .offline : error.code == .timedOut ? .timedOut : .serverUnreachable,
                         serverName: serverName, service: service)
        }
        if let error = error as? CocoaError, error.code == .fileWriteOutOfSpace {
            return AlertContent(title: "Not Enough Storage",
                                message: "This device is out of space. Free some up in Settings, then try again.",
                                retryTitle: "Try Again", code: "FS-FULL")
        }
        // Not in this table: say something honest, and log it loudly so the gap gets filled.
        let code = fallbackCode(for: error)
        logger.fault("No user message for \(String(reflecting: type(of: error)), privacy: .public) (\(code, privacy: .public)): \(String(describing: error), privacy: .private)")
        return AlertContent(title: "Something Went Wrong", message: "Something went wrong. Please try again.",
                            retryTitle: "Try Again", code: code)
    }

    /// A code for an error outside the table: its own if it has one, else the NSError domain and code.
    static func fallbackCode(for error: Error) -> String {
        if let coded = error as? DiagnosticCoded { return coded.diagnosticCode }
        let ns = error as NSError
        let domain = ns.domain.split(separator: ".").last.map(String.init) ?? ns.domain
        return "X-\(domain)-\(ns.code)"
    }

    static func alert(for error: MediaError, serverName: String? = nil, service: String = "the server") -> AlertContent {
        let server = serverName.map { "“\($0)”" } ?? "This server"
        let target = serverName.map { "“\($0)”" } ?? service
        let code = error.diagnosticCode
        switch error {
        case .remoteStreamingNotAllowed:
            return AlertContent(
                title: "Can't Stream Away from Home",
                message: "\(server) only allows playback on its own network. To watch remotely, the server owner needs Plex Pass, or you need a Remote Watch Pass. Music and playback at home still work.",
                code: code
            )
        case .serverUnreachable:
            return AlertContent(title: "Server Unavailable",
                                message: "Couldn't reach \(target). Check your internet connection and try again.",
                                retryTitle: "Try Again", code: code)
        case .offline:
            return AlertContent(title: "You're Offline",
                                message: "This device isn't connected to the internet. Check Wi-Fi or Ethernet, then try again.",
                                retryTitle: "Try Again", code: code)
        case .timedOut:
            return AlertContent(title: "Server Not Responding",
                                message: "\(serverName.map { "“\($0)”" } ?? service.prefix(1).uppercased() + service.dropFirst()) took too long to answer. It may be busy or asleep; try again in a moment.",
                                retryTitle: "Try Again", code: code)
        case .secureConnectionFailed:
            return AlertContent(title: "Secure Connection Failed",
                                message: "Couldn't set up a secure connection to \(target). Check that this device's date and time are correct, then try again.",
                                retryTitle: "Try Again", code: code)
        case .unauthorized:
            return AlertContent(title: "Signed Out", message: "Your sign-in is no longer accepted. Sign in again to continue.", code: code)
        case .serverAccessDenied:
            return AlertContent(title: "No Access",
                                message: "\(server) no longer accepts your account. Its owner may have stopped sharing it. Your other servers still work.",
                                code: code)
        case .notFound:
            return AlertContent(title: "Not Found", message: "This item is no longer on the server.", code: code)
        case .decoding:
            // Retrying gets the same response.
            return AlertContent(title: "Unexpected Response",
                                message: "The server sent a response this version of Orpheum doesn't understand.", code: code)
        case .wrongPIN:
            return AlertContent(title: "Wrong PIN", message: "That PIN isn't right. Try again.", code: code)
        case .unsupported:
            return AlertContent(title: "Not Available", message: "\(service.prefix(1).uppercased() + service.dropFirst()) doesn't support this.", code: code)
        case let .http(status):
            switch status {
            case 403:
                return AlertContent(title: "No Access", message: "\(server) refused this request.", code: code)
            case 429:
                return AlertContent(title: "Too Many Requests",
                                    message: "\(server) is asking Orpheum to slow down. Wait a minute, then try again.",
                                    retryTitle: "Try Again", code: code)
            case 500..<600:
                return AlertContent(title: "Server Problem",
                                    message: "\(server) had a problem handling this (HTTP \(status)). Try again; if it keeps happening, restart the server.",
                                    retryTitle: "Try Again", code: code)
            default:
                return AlertContent(title: "Something Went Wrong", message: "The server returned an error (\(status)). Please try again.",
                                    retryTitle: "Try Again", code: code)
            }
        }
    }

    /// Playback that couldn't start or broke off.
    static func alert(for error: PlaybackSession.SessionError, serverName: String?) -> AlertContent {
        switch error {
        case let .server(mediaError):
            alert(for: mediaError, serverName: serverName)
        case .noPlayableVersion:
            AlertContent(title: "Nothing to Play", message: "The server has no playable file for this item.", code: error.diagnosticCode)
        case let .playback(playback):
            alert(for: playback)
        }
    }

    static func alert(for error: PlaybackError) -> AlertContent {
        let code = error.diagnosticCode
        switch error {
        case _ where error.isOpenTimeout:
            return AlertContent(title: "Server Not Responding", message: "The server took too long to start this video.",
                                retryTitle: "Try Again", code: code)
        case .network:
            return AlertContent(title: "Playback Stopped", message: "The connection to the server was lost.",
                                retryTitle: "Try Again", code: code)
        case .unsupported:
            return AlertContent(title: "Can't Play This File",
                                message: "This file uses a format Orpheum can't play. Try another version of it, or a lower quality so the server converts it.",
                                code: code)
        case .cannotOpen:
            return AlertContent(title: "Can't Play This File", message: "None of Orpheum's players could open this file.",
                                retryTitle: "Try Again", code: code)
        case .engine:
            return AlertContent(title: "Playback Error", message: "The player stopped unexpectedly.",
                                retryTitle: "Try Again", code: code)
        }
    }

    /// One sentence on why a conversion (quality change) failed, for the alert.
    static func qualityFailureReason(_ error: Error) -> String {
        switch error {
        case let PlaybackSession.SessionError.server(.http(status)): "The server refused to convert this file (HTTP \(status))."
        case let PlaybackSession.SessionError.server(media) where media.isConnectivity: "The server couldn't be reached."
        case PlaybackSession.SessionError.server(.unsupported): "This server can't convert files."
        case PlaybackSession.SessionError.server: "The server couldn't convert this file."
        case let PlaybackSession.SessionError.playback(playback) where playback.isOpenTimeout: "The server took too long to start converting."
        case PlaybackSession.SessionError.playback: "The converted stream wouldn't play."
        default: "The quality couldn't be changed."
        }
    }

    /// One sentence on why a subtitle or audio track couldn't be switched to, for the alert.
    static func trackFailureReason(_ error: Error, track: String) -> String {
        switch error {
        case let PlaybackSession.SessionError.server(media) where media.isConnectivity:
            "The server couldn't be reached."
        case PlaybackSession.SessionError.server:
            "The server couldn't prepare this \(track)."
        case let PlaybackSession.SessionError.playback(playback) where playback.isOpenTimeout:
            "The server took too long to respond."
        case let PlaybackSession.SessionError.playback(.cannotOpen(reason)) where reason.contains("timed out"):
            // Sidecar downloads past `SidecarLoader.downloadDeadline` say so in their reason.
            "The server took too long to respond."
        case is SubtitleParseError:
            "This \(track) file couldn't be read."
        default:
            "Couldn't load this \(track)."
        }
    }

    /// The error code for `error`, for alerts built by hand around it.
    static func code(for error: Error) -> String { fallbackCode(for: error) }

    /// Playlist edits refused before reaching the server. The UI should mostly not offer these.
    /// They explain themselves, so they carry no error code.
    static func alert(for rejection: PlaylistRejection) -> AlertContent {
        switch rejection {
        case .smartPlaylist:
            AlertContent(title: "Smart Playlist", message: "This playlist fills itself from your library, so its songs can't be added, moved or removed here.")
        case let .wrongKind(type):
            AlertContent(title: "Can't Add This",
                         message: [.track, .album, .artist].contains(type)
                             ? "Music can only go in a music playlist."
                             : "Movies and episodes can only go in a video playlist.")
        case .otherServer:
            AlertContent(title: "Can't Add This", message: "A playlist can only hold items from its own server.")
        case .emptyTitle:
            AlertContent(title: "Name Needed", message: "Give the playlist a name.")
        case .noItems:
            AlertContent(title: "Nothing to Add", message: "There's nothing here to add to the playlist.")
        }
    }
}

extension SecureStoreError: DiagnosticCoded {
    public var diagnosticCode: String { "K\(status)" }
}

public extension AlertContent {
    /// The standard alert for an error from a backend or elsewhere.
    static func forError(_ error: Error, serverName: String? = nil) -> AlertContent {
        UserMessage.alert(for: error, serverName: serverName)
    }

    /// The error code for `error`, for an alert built by hand around it.
    static func errorCode(for error: Error) -> String {
        UserMessage.code(for: error)
    }
}
