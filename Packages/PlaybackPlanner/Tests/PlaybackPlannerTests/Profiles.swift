import Foundation
import MediaCore
import MediaCoreTestSupport
@testable import PlaybackPlanner

/// Builders for test streams.
enum Make {
    static func video(_ codec: String?, id: String = "v", tag: String? = nil, bitDepth: Int? = 10, range: DynamicRange = .sdr,
                      dolbyVision: DolbyVision? = nil, hdr10Plus: Bool = false, transfer: String? = nil,
                      width: Int = 3840, height: Int = 2160, frameRate: Double = 23.976, level: Int? = nil) -> MediaStream {
        var stream = MediaStream(id: id, kind: .video)
        stream.codec = codec
        stream.codecTag = tag
        stream.bitDepth = bitDepth
        stream.dynamicRange = range
        stream.dolbyVision = dolbyVision
        stream.hdr10Plus = hdr10Plus
        stream.colorTransfer = transfer
        stream.width = width
        stream.height = height
        stream.frameRate = frameRate
        stream.level = level
        return stream
    }

    static func dolbyVision(profile: Int, compatibility: Int?, enhancementLayer: Bool = false) -> DolbyVision {
        DolbyVision(profile: profile, level: 6, baseLayerCompatibility: compatibility, hasEnhancementLayer: enhancementLayer, version: "1.0")
    }

    static func audio(_ id: String, _ codec: String?, channels: Int = 6, atmos: Bool = false, language: String? = "en",
                      isDefault: Bool = false, selected: Bool = false) -> MediaStream {
        var stream = MediaStream(id: id, kind: .audio)
        stream.codec = codec
        stream.channels = channels
        stream.isAtmos = atmos
        stream.languageTag = language
        stream.isDefault = isDefault
        stream.selected = selected
        return stream
    }

    static func subtitle(_ id: String, _ codec: String, language: String? = "en", forced: Bool = false,
                         external: Bool = false) -> MediaStream {
        var stream = MediaStream(id: id, kind: .subtitle)
        stream.codec = codec
        stream.languageTag = language
        stream.forced = forced
        if external {
            stream.key = "/sidecar/\(id)"
            stream.format = codec
        }
        return stream
    }

    static func facts(_ container: String?, _ streams: [MediaStream], source: MediaFacts.Source = .metadata) -> MediaFacts {
        MediaFacts(source: source, container: container, streams: streams)
    }

    static func canonical(_ name: String) throws -> MediaFacts {
        let detail = try CanonicalFixtures.load(MediaItemDetail.self, name)
        guard let version = detail.item.media.first, let part = version.parts.first else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return MediaFacts(version: version, part: part)
    }
}

/// The device setups the golden plans cover.
enum Environments {
    static let dolbyVisionTV: Set<VideoSignal> = [.sdr, .hlg, .hdr10, .dolbyVision]
    static let receiver51 = AudioRoute(maxPCMChannels: 6, passthrough: [.ac3, .eac3])

    /// The reference setup with every planned native feature: what the finished engine will do.
    static let target = PlaybackEnvironment(
        device: DeviceCapabilities(platform: .tvOS, engines: [.native, .avPlayer, .mpv], nativeFeatures: Set(NativeFeature.allCases)),
        display: DisplayCapabilities(signals: dolbyVisionTV, matchesDynamicRange: true, matchesFrameRate: true),
        audio: receiver51)

    /// The device setups the golden files list, in order. The native engine has the features built
    /// so far, except in the "target" setup.
    static let all: [(name: String, environment: PlaybackEnvironment)] = [
        ("Apple TV · DV TV · 5.1 receiver", PlaybackEnvironment(
            device: DeviceCapabilities(platform: .tvOS, engines: [.native, .avPlayer, .mpv]),
            display: DisplayCapabilities(signals: dolbyVisionTV, matchesDynamicRange: true, matchesFrameRate: true),
            audio: receiver51)),
        ("Apple TV · DV TV · 5.1 receiver · finished native engine (target)", target),
        ("Apple TV · DV TV · 5.1 receiver · without the native engine", PlaybackEnvironment(
            device: DeviceCapabilities(platform: .tvOS, engines: [.avPlayer, .mpv]),
            display: DisplayCapabilities(signals: dolbyVisionTV, matchesDynamicRange: true, matchesFrameRate: true),
            audio: receiver51)),
        ("Apple TV · HDR10+ TV · 7.1 receiver", PlaybackEnvironment(
            device: DeviceCapabilities(platform: .tvOS, engines: [.native, .avPlayer, .mpv]),
            display: DisplayCapabilities(signals: [.sdr, .hlg, .hdr10, .hdr10Plus], matchesDynamicRange: true, matchesFrameRate: true),
            audio: AudioRoute(maxPCMChannels: 8, passthrough: [.ac3, .eac3]))),
        ("Apple TV · SDR TV · TV speakers", PlaybackEnvironment(
            device: DeviceCapabilities(platform: .tvOS, engines: [.native, .avPlayer, .mpv]),
            display: DisplayCapabilities(signals: [.sdr], matchesDynamicRange: true, matchesFrameRate: true),
            audio: AudioRoute(maxPCMChannels: 2))),
        ("Apple TV · DV TV · AirPods", PlaybackEnvironment(
            device: DeviceCapabilities(platform: .tvOS, engines: [.native, .avPlayer, .mpv]),
            display: DisplayCapabilities(signals: dolbyVisionTV, matchesDynamicRange: true, matchesFrameRate: true),
            audio: AudioRoute(maxPCMChannels: 2))),
        ("Mac · HDR (EDR) display", PlaybackEnvironment(
            device: DeviceCapabilities(platform: .macOS, engines: [.native, .avPlayer, .mpv], decodesAV1: true),
            display: DisplayCapabilities(signals: dolbyVisionTV),
            audio: AudioRoute(maxPCMChannels: 2))),
        ("Mac · SDR display", PlaybackEnvironment(
            device: DeviceCapabilities(platform: .macOS, engines: [.native, .avPlayer, .mpv], decodesAV1: true),
            display: DisplayCapabilities(signals: [.sdr]),
            audio: AudioRoute(maxPCMChannels: 2))),
        ("iPhone", PlaybackEnvironment(
            device: DeviceCapabilities(platform: .iOS, engines: [.native, .avPlayer, .mpv], decodesAV1: true),
            display: DisplayCapabilities(signals: dolbyVisionTV),
            audio: AudioRoute(maxPCMChannels: 2))),
    ]

    // The entries of `all` that tests use on their own.
    static var appleTV: PlaybackEnvironment { all[0].environment }
    static var hdr10PlusTV: PlaybackEnvironment { all[3].environment }
    static var sdrTV: PlaybackEnvironment { all[4].environment }
    static var airPods: PlaybackEnvironment { all[5].environment }
    static var macHDR: PlaybackEnvironment { all[6].environment }
    static var macSDR: PlaybackEnvironment { all[7].environment }
    static var iPhone: PlaybackEnvironment { all[8].environment }

    /// Everything on: the best any device could do. A plan below this must explain itself.
    static let ideal = PlaybackEnvironment(
        device: DeviceCapabilities(platform: .tvOS, engines: Set(EngineChoice.allCases), nativeFeatures: Set(NativeFeature.allCases),
                                   decodesAV1: true, decodesDolbyVision: true),
        display: DisplayCapabilities(signals: Set(VideoSignal.allCases), matchesDynamicRange: true, matchesFrameRate: true),
        audio: AudioRoute(maxPCMChannels: 8, passthrough: [.ac3, .eac3]))
}

/// The file types the golden plans cover: real files on the test server (canonical fixtures) plus
/// synthetic ones for formats the server doesn't have.
enum Files {
    static func all() throws -> [(name: String, facts: MediaFacts)] {
        let dv = Make.dolbyVision
        return [
            ("Blocks: DV P5 MKV, EAC3 Atmos", try Make.canonical("detail-dv-p5-mkv")),
            ("Art: DV P7 MKV, TrueHD Atmos 7.1", try Make.canonical("detail-dv-p7-truehd-atmos")),
            ("GOAT: DV P8.1 + HDR10+ MP4 (hev1), EAC3 Atmos", try Make.canonical("detail-dv-p8-hdr10plus-mp4")),
            ("HDR10 MKV, DTS-HD MA, PGS", try Make.canonical("detail-hdr10")),
            ("Movie (server)", try Make.canonical("detail-movie")),
            ("Episode (server)", try Make.canonical("detail-episode")),
            ("DV P8.1 MKV, TrueHD Atmos, PGS", Make.facts("mkv", [
                Make.video("hevc", range: .dolbyVision(profile: 8), dolbyVision: dv(8, 1), transfer: "smpte2084", level: 153),
                Make.audio("a1", "truehd", channels: 8, atmos: true, isDefault: true),
                Make.audio("a2", "ac3", channels: 6),
                Make.subtitle("s1", "pgs"), Make.subtitle("s2", "pgs", forced: true),
            ])),
            ("DV P5 MP4 (dvh1), AAC, SRT sidecar", Make.facts("mp4", [
                Make.video("hevc", tag: "dvh1", range: .dolbyVision(profile: 5), dolbyVision: dv(5, 0), level: 153),
                Make.audio("a1", "aac", channels: 2), Make.subtitle("s1", "srt", external: true),
            ])),
            ("DV P8.4 (HLG) MKV, AAC", Make.facts("mkv", [
                Make.video("hevc", range: .dolbyVision(profile: 8), dolbyVision: dv(8, 4), transfer: "arib-std-b67", level: 153),
                Make.audio("a1", "aac", channels: 2),
            ])),
            ("DV P10 AV1 MKV, Opus", Make.facts("mkv", [
                Make.video("av1", range: .dolbyVision(profile: 10), dolbyVision: dv(10, 1), transfer: "smpte2084"),
                Make.audio("a1", "opus", channels: 6),
            ])),
            ("HDR10+ MKV, EAC3 Atmos 7.1, ASS", Make.facts("mkv", [
                Make.video("hevc", range: .hdr10Plus, hdr10Plus: true, transfer: "smpte2084", level: 153),
                Make.audio("a1", "eac3", channels: 8, atmos: true), Make.subtitle("s1", "ass"),
            ])),
            ("HLG MKV, AAC", Make.facts("mkv", [
                Make.video("hevc", range: .hlg, transfer: "arib-std-b67", width: 1920, height: 1080, frameRate: 50, level: 123),
                Make.audio("a1", "aac", channels: 2),
            ])),
            ("SDR H.264 MP4, AAC, mov_text + SRT sidecar", Make.facts("mp4", [
                Make.video("h264", bitDepth: 8, width: 1920, height: 1080, level: 41),
                Make.audio("a1", "aac", channels: 2), Make.subtitle("s1", "mov_text"), Make.subtitle("s2", "srt", external: true),
            ])),
            ("SDR H.264 High 10 MKV, FLAC, ASS", Make.facts("mkv", [
                Make.video("h264", bitDepth: 10, width: 1920, height: 1080, level: 51),
                Make.audio("a1", "flac", channels: 2), Make.subtitle("s1", "ass"),
            ])),
            ("VC-1 MKV, DTS 5.1", Make.facts("mkv", [
                Make.video("vc1", bitDepth: 8, width: 1920, height: 1080),
                Make.audio("a1", "dca", channels: 6),
            ])),
            ("AV1 HDR10 MKV, Opus", Make.facts("mkv", [
                Make.video("av1", range: .hdr10, transfer: "smpte2084"),
                Make.audio("a1", "opus", channels: 6),
            ])),
        ]
    }
}

/// Make.dolbyVision with positional arguments, for the table above.
private extension Make {
    static func dolbyVision(_ profile: Int, _ compatibility: Int) -> DolbyVision {
        dolbyVision(profile: profile, compatibility: compatibility, enhancementLayer: profile == 7)
    }
}

/// How good a plan is, for "never worse" comparisons.
struct PlanQuality: Comparable {
    var video: Int
    var atmosKept: Int
    var channels: Int

    /// - Parameter route: where the audio goes (passthrough keeps Atmos only if the output takes it
    ///   or renders spatial audio).
    init(_ plan: PlaybackPlan, facts: MediaFacts, route: AudioRoute) {
        video = plan.video?.output.rank ?? 0
        let stream = plan.audio.flatMap { audio in facts.streams.first { $0.id == audio.streamID } }
        switch plan.audio?.mode {
        case let .passthrough(format)?:
            let source = max(1, stream?.channels ?? 2)
            let bitstreamed = route.passthrough.contains(format)
            atmosKept = stream?.isAtmos == true && (bitstreamed || route.rendersSpatialAudio) ? 1 : 0
            channels = bitstreamed ? source : min(source, route.maxPCMChannels)
        case let .decode(channels)?:
            atmosKept = 0
            self.channels = channels
        case nil:
            atmosKept = 0
            channels = 0
        }
    }

    static func < (lhs: PlanQuality, rhs: PlanQuality) -> Bool {
        (lhs.video, lhs.atmosKept, lhs.channels) < (rhs.video, rhs.atmosKept, rhs.channels)
    }
}
