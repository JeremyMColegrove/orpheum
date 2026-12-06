import Foundation
import MediaCore
import MediaCoreTestSupport
import Testing
@testable import PlaybackPlanner

/// Engine choice with the engines built today (AVPlayer, MPV): the base engine rules,
/// carried over unchanged.
@Suite struct EngineSelectionTodayTests {
    struct Row: CustomTestStringConvertible, Sendable {
        let name: String
        let container: String?
        let video: String?
        var tag: String?
        var bitDepth: Int?
        var range: DynamicRange = .sdr
        var audio: String? = "aac"
        var decodesAV1 = false
        let expected: EngineChoice
        var testDescription: String { name }
    }

    static let rows: [Row] = [
        // The fixture clips (scripts/make-fixtures.sh).
        Row(name: "h264_aac.mp4", container: "mp4", video: "h264", expected: .avPlayer),
        Row(name: "hevc_hvc1.mp4", container: "mp4", video: "hevc", tag: "hvc1", expected: .avPlayer),
        Row(name: "hevc_hdr10.mkv", container: "mkv", video: "hevc", range: .hdr10, expected: .mpv),
        Row(name: "av1.mkv", container: "mkv", video: "av1", expected: .mpv),
        Row(name: "audio_ac3.mkv", container: "mkv", video: "h264", audio: "ac3", expected: .mpv),
        Row(name: "audio_dts.mkv", container: "mkv", video: "h264", audio: "dca", expected: .mpv),
        Row(name: "audio_truehd.mkv", container: "mkv", video: "h264", audio: "truehd", expected: .mpv),
        Row(name: "audio_flac.mkv", container: "mkv", video: "h264", audio: "flac", expected: .mpv),
        Row(name: "multi_track.mp4", container: "mp4", video: "h264", audio: "ac3", expected: .avPlayer),
        Row(name: "sidecar.mp4", container: "mp4", video: "h264", expected: .avPlayer),
        // Containers.
        Row(name: "MOV", container: "mov", video: "h264", expected: .avPlayer),
        Row(name: "M4V, upper case", container: "M4V", video: "H264", audio: "AAC", expected: .avPlayer),
        Row(name: "AVI", container: "avi", video: "h264", expected: .mpv),
        Row(name: "WebM", container: "webm", video: "vp9", expected: .mpv),
        Row(name: "unknown container", container: nil, video: "h264", expected: .mpv),
        // HEVC tags and HDR.
        Row(name: "HEVC hev1 in MP4", container: "mp4", video: "hevc", tag: "hev1", expected: .mpv),
        Row(name: "HEVC without a tag", container: "mp4", video: "hevc", tag: nil, expected: .mpv),
        Row(name: "HDR10 hvc1", container: "mp4", video: "hevc", tag: "hvc1", range: .hdr10, expected: .avPlayer),
        Row(name: "HDR10+ hvc1", container: "mp4", video: "hevc", tag: "hvc1", range: .hdr10Plus, expected: .avPlayer),
        Row(name: "HLG hvc1", container: "mp4", video: "hevc", tag: "hvc1", range: .hlg, expected: .avPlayer),
        Row(name: "DV P5 dvh1", container: "mp4", video: "hevc", tag: "dvh1", range: .dolbyVision(profile: 5), expected: .avPlayer),
        Row(name: "DV P8 hvc1", container: "mp4", video: "hevc", tag: "hvc1", range: .dolbyVision(profile: 8), expected: .avPlayer),
        Row(name: "DV P8 hev1", container: "mp4", video: "hevc", tag: "hev1", range: .dolbyVision(profile: 8), expected: .mpv),
        Row(name: "DV P7 in MP4", container: "mp4", video: "hevc", tag: "dvh1", range: .dolbyVision(profile: 7), expected: .mpv),
        Row(name: "DV profile unknown", container: "mp4", video: "hevc", tag: "dvh1", range: .dolbyVision(profile: nil), expected: .mpv),
        // H.264 bit depth, AV1, other codecs.
        Row(name: "H.264 High 10", container: "mp4", video: "h264", bitDepth: 10, expected: .mpv),
        Row(name: "AV1 MP4, no hardware", container: "mp4", video: "av1", expected: .mpv),
        Row(name: "AV1 MP4, hardware", container: "mp4", video: "av1", decodesAV1: true, expected: .avPlayer),
        Row(name: "MPEG-4 Part 2", container: "mp4", video: "mpeg4", expected: .mpv),
        Row(name: "unknown video codec", container: "mp4", video: nil, expected: .mpv),
        // Audio.
        Row(name: "EAC3", container: "mp4", video: "h264", audio: "eac3", expected: .avPlayer),
        Row(name: "ALAC", container: "mp4", video: "h264", audio: "alac", expected: .avPlayer),
        Row(name: "MP3", container: "mp4", video: "h264", audio: "mp3", expected: .avPlayer),
        Row(name: "DTS in MP4", container: "mp4", video: "h264", audio: "dca", expected: .mpv),
        Row(name: "FLAC in MP4", container: "mp4", video: "h264", audio: "flac", expected: .mpv),
        Row(name: "Opus in MP4", container: "mp4", video: "h264", audio: "opus", expected: .mpv),
        Row(name: "no audio", container: "mp4", video: "h264", audio: nil, expected: .avPlayer),
    ]

    static func today(decodesAV1: Bool = false) -> PlaybackEnvironment {
        PlaybackEnvironment(device: DeviceCapabilities(platform: .macOS, engines: [.avPlayer, .mpv], decodesAV1: decodesAV1),
                            display: DisplayCapabilities(signals: [.sdr]), audio: AudioRoute(maxPCMChannels: 2))
    }

    static func facts(_ row: Row) -> MediaFacts {
        var video = MediaStream(id: "v", kind: .video)
        video.codec = row.video
        video.codecTag = row.tag
        video.bitDepth = row.bitDepth
        video.dynamicRange = row.range
        var streams = [video]
        if let codec = row.audio { streams.append(Make.audio("a", codec)) }
        return Make.facts(row.container, streams)
    }

    @Test(arguments: rows)
    func table(_ row: Row) {
        let plan = PlaybackPlanner.plan(Self.facts(row), environment: Self.today(decodesAV1: row.decodesAV1))
        #expect(plan.engine == row.expected)
        #expect(plan.fallbacks == (row.expected == .avPlayer ? [.mpv] : []))
    }

    @Test func twoVideoStreamsChooseMPV() {
        var facts = Self.facts(Self.rows[0])
        facts.streams.append(facts.streams[0])
        #expect(PlaybackPlanner.plan(facts, environment: Self.today()).engine == .mpv)
    }

    /// Real files on the test server (canonical fixtures from the server).
    @Test(arguments: ["detail-dv-p8-hdr10plus-mp4", "detail-dv-p5-mkv", "detail-dv-p7-truehd-atmos", "detail-hdr10", "detail-movie"])
    func serverFilesNeedMPVToday(name: String) throws {
        #expect(PlaybackPlanner.plan(try Make.canonical(name), environment: Self.today()).engine == .mpv)
    }

    @Test func theP8FileWouldPlayInAVPlayerIfTaggedHvc1() throws {
        var facts = try Make.canonical("detail-dv-p8-hdr10plus-mp4")
        facts.streams = facts.streams.map { stream in
            var stream = stream
            if stream.kind == .video { stream.codecTag = "hvc1" }
            return stream
        }
        #expect(PlaybackPlanner.plan(facts, environment: Self.today()).engine == .avPlayer)
    }

    @Test func profile5NeedsTheSystemDecoder() {
        let facts = Make.facts("mp4", [Make.video("hevc", tag: "dvh1", range: .dolbyVision(profile: 5),
                                                  dolbyVision: Make.dolbyVision(profile: 5, compatibility: 0))])
        var environment = Self.today()
        environment.device.decodesDolbyVision = false
        #expect(PlaybackPlanner.plan(facts, environment: environment).engine == .mpv)
        environment.device.engines.insert(.native)
        #expect(PlaybackPlanner.plan(facts, environment: environment).engine == .mpv)
    }

    @Test func audioSwitchingNeedsMPVForCodecsAVPlayerCantPlay() {
        let facts = Make.facts("mp4", [Make.video("h264", bitDepth: 8), Make.audio("dts", "dca"), Make.audio("eac3", "eac3")])
        #expect(!PlaybackPlanner.engine(.avPlayer, plays: "dts", in: facts))
        #expect(PlaybackPlanner.engine(.avPlayer, plays: "eac3", in: facts))
        #expect(PlaybackPlanner.engine(.mpv, plays: "dts", in: facts))
        #expect(PlaybackPlanner.engine(.native, plays: "dts", in: facts))
        #expect(!PlaybackPlanner.engine(.mpv, plays: "missing", in: facts))
    }

    /// The audio track decides the engine; choosing DTS moves an MP4 off AVPlayer.
    @Test func chosenAudioChoosesTheEngine() {
        let facts = Make.facts("mp4", [Make.video("h264", bitDepth: 8), Make.audio("aac", "aac", isDefault: true), Make.audio("dts", "dca")])
        #expect(PlaybackPlanner.plan(facts, environment: Self.today()).engine == .avPlayer)
        #expect(PlaybackPlanner.plan(facts, environment: Self.today(), choice: TrackSelection(audio: "dts")).engine == .mpv)
    }
}

/// Engine choice once the native engine exists.
@Suite struct EngineSelectionNativeTests {
    static let environment = Environments.all[0].environment

    @Test(arguments: ["detail-dv-p8-hdr10plus-mp4", "detail-dv-p5-mkv", "detail-dv-p7-truehd-atmos", "detail-hdr10", "detail-movie"])
    func serverFilesPlayNatively(name: String) throws {
        let plan = PlaybackPlanner.plan(try Make.canonical(name), environment: Self.environment)
        #expect(plan.engine == .native)
        #expect(plan.fallbacks.last == .mpv)
    }

    @Test(arguments: [("vc1", 8), ("mpeg2video", 8), ("h264", 10), ("vp9", 10), ("av1", 10)])
    func codecsAppleCantDecodeGoToMPV(codec: String, bitDepth: Int) {
        let facts = Make.facts("mkv", [Make.video(codec, bitDepth: bitDepth), Make.audio("a", "aac")])
        #expect(PlaybackPlanner.plan(facts, environment: Self.environment).engine == .mpv)
    }

    @Test func av1WithHardwarePlaysNatively() {
        var environment = Self.environment
        environment.device.decodesAV1 = true
        let facts = Make.facts("mkv", [Make.video("av1"), Make.audio("a", "opus")])
        #expect(PlaybackPlanner.plan(facts, environment: environment).engine == .native)
    }

    @Test func unknownContainerOrAudioCodecGoesToMPV() {
        #expect(PlaybackPlanner.plan(Make.facts("avi", [Make.video("h264", bitDepth: 8)]), environment: Self.environment).engine == .mpv)
        #expect(PlaybackPlanner.plan(Make.facts(nil, [Make.video("h264", bitDepth: 8)]), environment: Self.environment).engine == .mpv)
        let oddAudio = Make.facts("mkv", [Make.video("h264", bitDepth: 8), Make.audio("a", "wmapro")])
        #expect(PlaybackPlanner.plan(oddAudio, environment: Self.environment).engine == .mpv)
    }

    @Test func noVideoStreamGoesToMPV() {
        let plan = PlaybackPlanner.plan(Make.facts("mkv", [Make.audio("a", "flac")]), environment: Self.environment)
        #expect(plan.engine == .mpv)
        #expect(plan.video == nil)
    }

    @Test func withoutMPVTheBestEngineIsTriedWithANote() {
        var environment = Self.environment
        environment.device.engines = [.native, .avPlayer]
        let plan = PlaybackPlanner.plan(Make.facts("mkv", [Make.video("vc1")]), environment: environment)
        #expect(plan.engine == .native)
        #expect(plan.fallbacks == [.avPlayer])
        #expect(plan.notes.contains { if case .mayNotPlay = $0 { true } else { false } })
    }

    @Test func factsFromMetadataUseThePartContainerFirst() {
        var version = MediaVersion(id: "m")
        version.container = "mp4"
        var part = MediaPart(id: "p", key: "/k")
        part.container = "mkv"
        part.streams = [Make.video("h264")]
        let facts = MediaFacts(version: version, part: part)
        #expect(facts.container == "mkv")
        #expect(facts.source == .metadata)
        part.container = nil
        #expect(MediaFacts(version: version, part: part).container == "mp4")
    }
}

@Suite struct LanguageTests {
    @Test(arguments: [("en", "eng", true), ("en-US", "en", true), ("fre", "fr", true), ("fre", "fra", true), ("ger", "de", true),
                      ("chi", "zh", true), ("en", "fr", false), (nil, "en", false), ("", "en", false), ("und", "und", true)])
    func matching(lhs: String?, rhs: String?, same: Bool) {
        #expect(Language.same(lhs, rhs) == same)
    }
}
