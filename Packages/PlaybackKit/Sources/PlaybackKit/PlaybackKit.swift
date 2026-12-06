import os
import MediaCore
// The planner's vocabulary (EngineChoice, PlaybackPlan, PlaybackEnvironment…) is part of
// PlaybackKit's API: `PlayerAdapter.engine` is an `EngineChoice`, and sessions take environments.
@_exported import PlaybackPlanner

/// PlaybackKit hides the player engines (AVPlayer, libmpv) behind `PlayerAdapter` (Milestone 3).
/// What plays how is decided by `PlaybackPlanner`; engines carry out its plans.
public enum PlaybackKit {
    static let logger = Logger(subsystem: AppLog.subsystem, category: "PlaybackKit")
}

public extension Platform {
    /// The platform this build runs on.
    static var current: Platform {
        #if os(tvOS)
        .tvOS
        #elseif os(iOS)
        .iOS
        #else
        .macOS
        #endif
    }
}

public extension SubtitlePolicy {
    /// Whether `engine` offers this sidecar file as a subtitle track.
    static func isOffered(_ sidecar: SidecarSubtitle, on engine: EngineChoice) -> Bool {
        isOffered(sidecarFormat: sidecar.format, on: engine)
    }
}

extension PlaybackError {
    /// The server didn't answer the opening within `Timeouts.load` (never for a server
    /// conversion, which has no deadline: see `PlayerSource.isServerConversion`).
    static let openTimedOut = PlaybackError.cannotOpen("timed out opening the file")

    /// A server conversion that timed out opening: the server is slow to start converting, which
    /// another engine waits on just the same (MPV then showed black for as long again).
    public var isOpenTimeout: Bool { self == .openTimedOut }

    /// Whether another engine might open the file. A network failure would fail there too.
    var allowsEngineFallback: Bool {
        switch self {
        case .cannotOpen, .unsupported, .engine: true
        case .network: false
        }
    }
}

extension PlaybackError: DiagnosticCoded {
    public var diagnosticCode: String {
        switch self {
        case _ where isOpenTimeout: "P-TIMEOUT"
        case .cannotOpen: "P-OPEN"
        case .unsupported: "P-UNSUP"
        case .network: "P-NET"
        case .engine: "P-ENGINE"
        }
    }
}

extension PlaybackSession.SessionError: DiagnosticCoded {
    public var diagnosticCode: String {
        switch self {
        case .noPlayableVersion: "S-NOVER"
        case let .playback(error): error.diagnosticCode
        case let .server(error): error.diagnosticCode
        }
    }
}

extension SubtitleParseError: DiagnosticCoded {
    public var diagnosticCode: String {
        switch self {
        case .unsupportedFormat: "SUB-FORMAT"
        case .unreadable: "SUB-READ"
        }
    }
}
