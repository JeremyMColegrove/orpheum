import Foundation
import MediaCore
import PlaybackKit

/// Makes playback sessions: the device's environment for the planner plus the engines.
/// The live one uses the real engines; tests pass fake players.
public struct PlaybackFactory: Sendable {
    let environment: @MainActor @Sendable () async -> PlaybackEnvironment
    let makePlayer: @MainActor @Sendable (EngineChoice) throws -> any PlayerAdapter
    /// Measures the connection before a title starts (nil: don't). Tests pass a fake.
    let measureSpeed: (@Sendable (PlaybackSource) async -> Double?)?
    /// Measures it in the background while nothing streams (`ConnectionWatch`): smaller and
    /// shorter, as it repeats (nil: don't). Tests pass a fake.
    let probeSpeed: (@Sendable (PlaybackSource) async -> Double?)?
    /// Watches this device's network to forget speeds when it changes (off in tests).
    let watchesNetwork: Bool
    /// Starts the media services at launch so the first play doesn't (nothing in tests).
    let warmUp: @Sendable () async -> Void
    /// The music engine; tests pass a fake.
    let makeMusicOutput: @MainActor @Sendable () -> any MusicOutput

    init(environment: @escaping @MainActor @Sendable () async -> PlaybackEnvironment,
         makePlayer: @escaping @MainActor @Sendable (EngineChoice) throws -> any PlayerAdapter,
         measureSpeed: (@Sendable (PlaybackSource) async -> Double?)? = { await NetworkEstimates.measure($0) },
         probeSpeed: (@Sendable (PlaybackSource) async -> Double?)? = { await NetworkEstimates.measure($0, seconds: 1, bytes: 1 << 20) },
         watchesNetwork: Bool = true,
         warmUp: @escaping @Sendable () async -> Void = {},
         makeMusicOutput: @escaping @MainActor @Sendable () -> any MusicOutput = { MusicEngine() }) {
        self.environment = environment
        self.makePlayer = makePlayer
        self.measureSpeed = measureSpeed
        self.probeSpeed = probeSpeed
        self.watchesNetwork = watchesNetwork
        self.warmUp = warmUp
        self.makeMusicOutput = makeMusicOutput
    }

    @MainActor
    func makeSession(_ backend: any MediaServerBackend) async -> PlaybackSession {
        PlaybackSession(backend: backend, environment: await environment(), makePlayer: makePlayer)
    }

    /// The native engine first (on since it draws PGS/VobSub, native step 5), AVPlayer and MPV as
    /// fallbacks, each drawing into its own layer; the device as `CapabilityProbe` measures it.
    /// Debug builds keep mpv's verbose log for the player's diagnostics key.
    #if DEBUG
    static let mpvLogLevel = "v"
    #else
    static let mpvLogLevel = "warn"
    #endif

    public static let live = PlaybackFactory(
        environment: { await CapabilityProbe.environment() },
        makePlayer: { engine in
            switch engine {
            case .avPlayer: AVPlayerEngine()
            case .mpv: try MPVEngine(videoLayer: MPVEngine.makeVideoLayer(), logLevel: mpvLogLevel)
            case .native: NativeEngine(styledASS: CapabilityProbe.nativeFeatures(.current).contains(.styledASS))
            }
        },
        warmUp: { await CapabilityProbe.warmUp() }
    )
}
