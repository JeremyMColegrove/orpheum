import Foundation
import MediaCore

/// What each engine can play. Codec names follow FFmpeg, lowercased (Plex uses the same names).
/// Unknown or missing values are never assumed playable, except by MPV, the last resort.
enum EngineSupport {
    // MARK: Native engine (FFmpeg demux → Apple's renderers)

    static let nativeContainers: Set<String> = ["mkv", "matroska", "webm", "mp4", "mov", "m4v"]
    static let nativeTransportContainers: Set<String> = ["ts", "mpegts", "m2ts"]
    /// FFmpeg decodes these (or AC3/EAC3 are passed through).
    static let nativeAudio: Set<String> = [
        "aac", "ac3", "eac3", "truehd", "mlp", "dca", "dts", "flac", "opus", "mp3", "mp2", "alac", "vorbis",
        "pcm", "pcm_s16le", "pcm_s24le", "pcm_s32le", "pcm_s16be", "pcm_s24be", "pcm_f32le", "pcm_bluray", "pcm_dvd",
    ]

    // MARK: AVPlayer

    static let avPlayerContainers: Set<String> = ["mp4", "mov", "m4v"]
    static let avPlayerAudio: Set<String> = ["aac", "ac3", "eac3", "alac", "mp3"]
    /// Sample-entry tags AVPlayer accepts for HEVC in MP4. `hev1`/`dvhe` (parameter sets in-band) it rejects.
    static let avPlayerHEVCTags: Set<String> = ["hvc1", "dvh1"]
    static let avPlayerDolbyVisionProfiles: Set<Int> = [5, 8]

    // MARK: Engines

    /// Whether `engine` plays this file correctly with `audio` as the audio track.
    /// The subtitle is deliberately not a parameter (docs/decisions.md, "Playback planning").
    static func canPlay(_ engine: EngineChoice, facts: MediaFacts, audio: MediaStream?, device: DeviceCapabilities) -> Bool {
        guard device.engines.contains(engine) else { return false }
        switch engine {
        case .mpv:
            return true
        case .avPlayer:
            guard let container = facts.container?.lowercased(), avPlayerContainers.contains(container) else { return false }
            let videos = facts.videoStreams
            guard videos.count == 1, let video = videos.first, avPlayerPlays(video: video, device: device) else { return false }
            return audio.map(avPlayerPlays(audio:)) ?? true
        case .native:
            guard let container = facts.container?.lowercased(),
                  nativeContainers.contains(container)
                    || device.nativeFeatures.contains(.transportStreams) && nativeTransportContainers.contains(container),
                  let video = facts.videoStreams.first, nativePlays(video: video, device: device) else { return false }
            return audio.map(nativePlays(audio:)) ?? true
        }
    }

    /// Whether `engine` can play `audio` (switching to a track it can't means reopening elsewhere).
    static func engine(_ engine: EngineChoice, plays audio: MediaStream) -> Bool {
        switch engine {
        case .mpv: true
        case .avPlayer: avPlayerPlays(audio: audio)
        case .native: nativePlays(audio: audio)
        }
    }

    static func avPlayerPlays(video: MediaStream, device: DeviceCapabilities) -> Bool {
        switch video.codec?.lowercased() {
        case "h264":
            // VideoToolbox decodes 8-bit H.264 only; "high 10" needs software decoding.
            return (video.bitDepth ?? 8) <= 8
        case "hevc":
            guard let tag = video.codecTag?.lowercased(), avPlayerHEVCTags.contains(tag) else { return false }
            if let dolbyVision = DolbyVisionFacts(video) {
                guard let profile = dolbyVision.profile, avPlayerDolbyVisionProfiles.contains(profile) else { return false }
                return dolbyVision.baseLayer != nil || device.decodesDolbyVision
            }
            return true
        case "av1":
            return device.decodesAV1 && DolbyVisionFacts(video) == nil
        default:
            return false
        }
    }

    static func avPlayerPlays(audio: MediaStream) -> Bool {
        audio.codec.map { avPlayerAudio.contains($0.lowercased()) } ?? false
    }

    static func nativePlays(video: MediaStream, device: DeviceCapabilities) -> Bool {
        let codec = video.codec?.lowercased()
        switch codec {
        case "h264":
            guard (video.bitDepth ?? 8) <= 8 else { return false }
        case "hevc":
            break
        case "av1":
            guard device.decodesAV1 else { return false }
        default:
            return false
        }
        // Dolby Vision whose base layer can't be shown alone (profile 5) needs the system's decoder.
        if let dolbyVision = DolbyVisionFacts(video), dolbyVision.baseLayer == nil {
            return codec == "hevc" && dolbyVision.profile == 5 && device.decodesDolbyVision
        }
        return true
    }

    static func nativePlays(audio: MediaStream) -> Bool {
        audio.codec.map { nativeAudio.contains($0.lowercased()) } ?? false
    }
}

/// The Dolby Vision details the plan depends on.
struct DolbyVisionFacts: Equatable {
    let profile: Int?
    /// What the base layer shows on its own; nil: nothing usable (profile 5's IPT picture).
    let baseLayer: VideoSignal?
    let hasEnhancementLayer: Bool

    /// Nil when `video` isn't Dolby Vision.
    init?(_ video: MediaStream) {
        let rangeProfile: Int?
        if case let .dolbyVision(profile) = video.dynamicRange {
            rangeProfile = profile
        } else if video.dolbyVision != nil {
            rangeProfile = nil
        } else {
            return nil
        }
        let profile = video.dolbyVision?.profile ?? rangeProfile
        self.profile = profile
        hasEnhancementLayer = video.dolbyVision?.hasEnhancementLayer ?? (profile == 7)

        let transfer: VideoSignal? = switch video.colorTransfer?.lowercased() {
        case "smpte2084": video.hdr10Plus ? .hdr10Plus : .hdr10
        case "arib-std-b67": .hlg
        default: nil
        }
        let hdr10: VideoSignal = video.hdr10Plus ? .hdr10Plus : .hdr10
        switch video.dolbyVision?.baseLayerCompatibility {
        case 1?, 6?: baseLayer = hdr10
        case 2?: baseLayer = .sdr
        case 4?: baseLayer = .hlg
        case 0?: baseLayer = nil
        default:
            // Compatibility unknown: go by profile, then by the stream's transfer function.
            switch profile {
            case 5?: baseLayer = nil
            case 7?: baseLayer = hdr10
            case 8?: baseLayer = transfer ?? hdr10
            default: baseLayer = transfer
            }
        }
    }
}

/// Which subtitles each engine can show. The subtitle never chooses the engine: an engine that
/// can't show a format simply doesn't offer it (docs/decisions.md, "Engines").
public enum SubtitlePolicy {
    /// Sidecar formats the app parses (`SubtitleParser`).
    static let drawableSidecarFormats: Set<String> = ["srt", "subrip", "vtt", "webvtt"]
    /// Embedded text formats AVPlayer delivers to `AVPlayerItemLegibleOutput`.
    static let avPlayerEmbeddedCodecs: Set<String> = ["mov_text", "tx3g", "webvtt", "wvtt", "eia_608", "eia_708", "c608", "c708"]

    /// Native engine: text drawn by the app, ASS through libass, bitmaps decoded by FFmpeg.
    static let nativeTextCodecs: Set<String> = ["srt", "subrip", "webvtt", "wvtt", "mov_text", "tx3g", "text"]
    static let nativeASSCodecs: Set<String> = ["ass", "ssa"]
    static let nativeBitmapCodecs: Set<String> = ["pgs", "hdmv_pgs_subtitle", "dvd_subtitle", "vobsub", "dvb_subtitle"]
    static let nativeSidecarFormats: Set<String> = ["srt", "subrip", "vtt", "webvtt", "ass", "ssa"]

    /// - Parameter features: the native engine's (`NativeFeature.built` by default).
    public static func isOffered(_ stream: MediaStream, on engine: EngineChoice,
                                 features: Set<NativeFeature> = NativeFeature.built) -> Bool {
        guard stream.kind == .subtitle else { return false }
        if stream.isExternal {
            return (stream.format ?? stream.codec).map { isOffered(sidecarFormat: $0, on: engine, features: features) } ?? (engine == .mpv)
        }
        guard let codec = stream.codec?.lowercased() else { return engine == .mpv }
        switch engine {
        case .mpv: return true
        case .avPlayer: return avPlayerEmbeddedCodecs.contains(codec)
        case .native:
            // Without libass, ASS is drawn as plain text (styling dropped) rather than hidden.
            return nativeTextCodecs.contains(codec) || nativeASSCodecs.contains(codec)
                || features.contains(.bitmapSubtitles) && nativeBitmapCodecs.contains(codec)
        }
    }

    /// For a sidecar file of `format` ("srt", "ass"…).
    public static func isOffered(sidecarFormat format: String, on engine: EngineChoice,
                                 features: Set<NativeFeature> = NativeFeature.built) -> Bool {
        let format = format.lowercased()
        switch engine {
        case .mpv: return true
        case .avPlayer: return drawableSidecarFormats.contains(format)
        case .native:
            return drawableSidecarFormats.contains(format) || features.contains(.styledASS) && nativeSidecarFormats.contains(format)
        }
    }

    static func renderer(for stream: MediaStream, on engine: EngineChoice, features: Set<NativeFeature>) -> SubtitlePlan.Renderer {
        switch engine {
        case .mpv: return .engine
        case .avPlayer: return .overlayText
        case .native:
            let codec = (stream.isExternal ? (stream.format ?? stream.codec) : stream.codec)?.lowercased() ?? ""
            if nativeASSCodecs.contains(codec), features.contains(.styledASS) { return .libass }
            if nativeBitmapCodecs.contains(codec) { return .overlayBitmap }
            return .overlayText
        }
    }
}
