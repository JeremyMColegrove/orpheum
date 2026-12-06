import Foundation
import MediaCore

/// A player engine. The planner chooses one; PlaybackKit implements them.
public enum EngineChoice: String, Sendable, Equatable, Codable, CaseIterable {
    /// FFmpeg demuxing into Apple's sample-buffer renderers: system Dolby Vision and HDR, EAC3
    /// passthrough, any container (docs/native-engine.md). Not built yet.
    case native
    /// Apple's player: MP4/MOV with codecs Apple plays as-is.
    case avPlayer
    /// libmpv: plays everything, but renders and tone-maps itself and decodes all audio.
    case mpv

    /// Best first. Every engine that can play a file is tried in this order.
    static let preferenceOrder: [EngineChoice] = [.native, .avPlayer, .mpv]
}

public enum Platform: String, Sendable, Equatable, Codable {
    case macOS, tvOS, iOS
}

/// Native-engine features that land step by step (docs/native-engine.md). The planner never
/// plans a feature the engine doesn't have.
public enum NativeFeature: String, Sendable, Equatable, CaseIterable {
    /// AC3/EAC3 bitstreamed to the receiver (step 3).
    case passthrough
    /// Dolby Vision profile 7 → 8.1, libdovi's conversion ported to Swift (step 4).
    case profile7Conversion
    /// PGS/VobSub/DVB decoded to bitmaps for the overlay (step 5).
    case bitmapSubtitles
    /// ASS/SSA styled by libass, embedded and sidecar (step 5).
    case styledASS
    /// Annex B streams: MPEG-TS/M2TS (hardening).
    case transportStreams
    /// Picture steps (`FrameProcessing`), one feature each: a plan asks only for stages that exist.
    case upscaling, sharpening, frameInterpolation

    /// In this build.
    public static let built: Set<NativeFeature> = [.passthrough, .profile7Conversion, .bitmapSubtitles, .styledASS]
}

/// What this device can decode, and which engines this build has.
public struct DeviceCapabilities: Sendable, Equatable {
    public var platform: Platform
    public var engines: Set<EngineChoice>
    /// What the native engine can do (when it is in `engines`).
    public var nativeFeatures: Set<NativeFeature>
    /// Hardware AV1 decoding (Apple silicon M3 / A17 Pro and later).
    public var decodesAV1: Bool
    /// The system's Dolby Vision decoder. Needed for profile 5, whose base layer can't be shown alone.
    public var decodesDolbyVision: Bool

    public init(platform: Platform, engines: Set<EngineChoice> = [.avPlayer, .mpv], nativeFeatures: Set<NativeFeature> = NativeFeature.built,
                decodesAV1: Bool = false, decodesDolbyVision: Bool = true) {
        self.platform = platform
        self.engines = engines
        self.nativeFeatures = nativeFeatures
        self.decodesAV1 = decodesAV1
        self.decodesDolbyVision = decodesDolbyVision
    }
}

/// A picture format a display can show. `sdr` is always possible.
public enum VideoSignal: String, Sendable, Equatable, Codable, CaseIterable {
    case sdr, hlg, hdr10, hdr10Plus, dolbyVision

    /// For "is this plan worse" comparisons only. HLG and HDR10 are different, not better or worse.
    var rank: Int {
        switch self {
        case .sdr: 1
        case .hlg, .hdr10: 2
        case .hdr10Plus: 3
        case .dolbyVision: 4
        }
    }
}

public struct DisplayCapabilities: Sendable, Equatable {
    /// What the display can show. On a Mac, HDR and Dolby Vision are shown through EDR.
    public var signals: Set<VideoSignal>
    /// tvOS "Match Content" settings: switch the TV's dynamic range / refresh rate to the video's.
    public var matchesDynamicRange: Bool
    public var matchesFrameRate: Bool

    public init(signals: Set<VideoSignal>, matchesDynamicRange: Bool = false, matchesFrameRate: Bool = false) {
        self.signals = signals.union([.sdr])
        self.matchesDynamicRange = matchesDynamicRange
        self.matchesFrameRate = matchesFrameRate
    }
}

/// Compressed audio a route accepts as-is (bitstreamed to a receiver or TV).
public enum PassthroughFormat: String, Sendable, Equatable, Codable {
    /// Dolby Digital.
    case ac3
    /// Dolby Digital Plus, including Atmos carried in it.
    case eac3
}

/// Where audio goes now: speakers, headphones, HDMI to a receiver.
public struct AudioRoute: Sendable, Equatable {
    public var maxPCMChannels: Int
    /// Compressed formats the output takes as-is (HDMI to a Dolby receiver or TV).
    public var passthrough: Set<PassthroughFormat>
    /// Headphones with spatial audio: the system renders Dolby Atmos itself.
    public var rendersSpatialAudio: Bool

    public init(maxPCMChannels: Int, passthrough: Set<PassthroughFormat> = [], rendersSpatialAudio: Bool = false) {
        self.maxPCMChannels = max(1, maxPCMChannels)
        self.passthrough = passthrough
        self.rendersSpatialAudio = rendersSpatialAudio
    }
}

/// Everything about the device that the plan depends on. `CapabilityProbe` (PlaybackKit) fills it in
/// and publishes a new value when something changes (another screen, headphones connected).
public struct PlaybackEnvironment: Sendable, Equatable {
    public var device: DeviceCapabilities
    public var display: DisplayCapabilities
    public var audio: AudioRoute

    public init(device: DeviceCapabilities, display: DisplayCapabilities, audio: AudioRoute) {
        self.device = device
        self.display = display
        self.audio = audio
    }

    /// Until the capability probe exists: today's engines, an SDR display, stereo, no passthrough.
    /// Only the engine and track choices of a plan are acted on so far.
    public static func conservative(platform: Platform, decodesAV1: Bool = false) -> PlaybackEnvironment {
        PlaybackEnvironment(device: DeviceCapabilities(platform: platform, decodesAV1: decodesAV1),
                            display: DisplayCapabilities(signals: [.sdr]),
                            audio: AudioRoute(maxPCMChannels: 2))
    }
}

/// What to do with Dolby Vision profile 7 (UHD Blu-ray, two layers) on a Dolby Vision display.
public enum Profile7Handling: String, Sendable, Equatable, Codable {
    /// Convert the RPU to profile 8.1 and drop the enhancement layer, so the TV runs in Dolby Vision
    /// mode. What Infuse and other players do; a full enhancement layer (FEL) loses some detail.
    case convertToProfile8
    /// Play the HDR10 base layer only.
    case baseLayer
}

public struct PlaybackPreferences: Sendable, Equatable {
    /// BCP 47 or ISO 639; nil: the file's own default.
    public var audioLanguage: String?
    /// The language subtitles are wanted in; nil: none (only `forcedOnly`/`automatic` may still
    /// pick a forced track in the audio's language).
    public var subtitleLanguage: String?
    public var subtitleMode: SubtitleMode
    /// Bitstream AC3/EAC3 to a receiver when the route accepts it.
    public var allowsPassthrough: Bool
    public var profile7: Profile7Handling
    /// The system's accessibility media preferences (Settings › Accessibility): subtitles with
    /// sound descriptions (SDH/CC) over plain ones, and audio description tracks. Off: plain
    /// subtitles win, and an audio description track is never picked by itself.
    public var prefersSDH: Bool
    public var prefersAudioDescription: Bool
    /// Picture steps wanted for every file, in order (`VideoPlan.processing` keeps those that fit).
    public var frameProcessing: [FrameProcessing]

    public init(audioLanguage: String? = nil, subtitleLanguage: String? = nil, subtitleMode: SubtitleMode = .always,
                allowsPassthrough: Bool = true, profile7: Profile7Handling = .convertToProfile8,
                frameProcessing: [FrameProcessing] = [], prefersSDH: Bool = false, prefersAudioDescription: Bool = false) {
        self.prefersSDH = prefersSDH
        self.prefersAudioDescription = prefersAudioDescription
        self.audioLanguage = audioLanguage
        self.subtitleLanguage = subtitleLanguage
        self.subtitleMode = subtitleMode
        self.allowsPassthrough = allowsPassthrough
        self.profile7 = profile7
        self.frameProcessing = frameProcessing
    }
}

/// The user's explicit track picks, which beat preferences.
public struct TrackSelection: Sendable, Equatable {
    public enum Subtitle: Sendable, Equatable {
        /// From `PlaybackPreferences.subtitleLanguage`.
        case automatic
        case off
        /// A `MediaStream.id`.
        case stream(String)
    }

    /// A `MediaStream.id`; nil: from preferences.
    public var audio: String?
    public var subtitle: Subtitle

    public init(audio: String? = nil, subtitle: Subtitle = .automatic) {
        self.audio = audio
        self.subtitle = subtitle
    }
}

/// The facts about one file the plan is made from.
public struct MediaFacts: Sendable, Equatable, Codable {
    public enum Source: String, Sendable, Equatable, Codable {
        /// From the server's metadata, before opening the file: the provisional plan.
        case metadata
        /// From the file's own headers, after opening it: the confirmed plan. These win.
        case file
    }

    /// Dolby Vision profile 7's enhancement-layer type. Only the file says (from its first RPU).
    public enum EnhancementLayer: String, Sendable, Equatable, Codable {
        /// Full enhancement layer: real picture data; dropping it loses some detail.
        case full
        /// Minimal enhancement layer: effectively empty; dropping it loses nothing.
        case minimal
    }

    public var source: Source
    public var container: String?
    /// Video, audio and subtitle streams (sidecar subtitles included), in file order.
    public var streams: [MediaStream]
    public var enhancementLayer: EnhancementLayer?

    public init(source: Source, container: String?, streams: [MediaStream], enhancementLayer: EnhancementLayer? = nil) {
        self.source = source
        self.container = container
        self.streams = streams
        self.enhancementLayer = enhancementLayer
    }

    /// The provisional facts, from the backend's metadata.
    public init(version: MediaVersion, part: MediaPart) {
        self.init(source: .metadata, container: part.container ?? version.container, streams: part.streams)
    }

    var videoStreams: [MediaStream] { streams.filter { $0.kind == .video } }
    var audioStreams: [MediaStream] { streams.filter { $0.kind == .audio } }
    var subtitleStreams: [MediaStream] { streams.filter { $0.kind == .subtitle } }
}
