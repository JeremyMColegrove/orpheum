import Foundation
import MediaCore
import Testing
@testable import PlaybackPlanner

/// The reference setup (Apple TV, Dolby Vision TV, 5.1 receiver) with the finished native engine:
/// these tests pin the target behaviour. `NativeFeatureTests` covers what's built today.
private let tv = Environments.target

private func with(_ environment: PlaybackEnvironment, _ change: (inout PlaybackEnvironment) -> Void) -> PlaybackEnvironment {
    var environment = environment
    change(&environment)
    return environment
}

private func p7(enhancementLayer: MediaFacts.EnhancementLayer? = nil) -> MediaFacts {
    var facts = Make.facts("mkv", [
        Make.video("hevc", range: .dolbyVision(profile: 7), dolbyVision: Make.dolbyVision(profile: 7, compatibility: 6, enhancementLayer: true),
                   transfer: "smpte2084", frameRate: 23.976, level: 153),
        Make.audio("a", "truehd", channels: 8, atmos: true),
    ], source: enhancementLayer == nil ? .metadata : .file)
    facts.enhancementLayer = enhancementLayer
    return facts
}

@Suite struct DolbyVisionTests {
    @Test func profile5PlaysAsDolbyVision() throws {
        let plan = PlaybackPlanner.plan(try Make.canonical("detail-dv-p5-mkv"), environment: tv)
        #expect(plan.engine == .native)
        #expect(plan.video?.dolbyVision == .native(profile: 5))
        #expect(plan.video?.output == .dolbyVision)
        #expect(plan.video?.toneMapping == nil)
    }

    @Test func profile5OnAnHDR10DisplayIsMappedByTheSystem() throws {
        let environment = with(tv) { $0.display.signals = [.sdr, .hdr10] }
        let plan = PlaybackPlanner.plan(try Make.canonical("detail-dv-p5-mkv"), environment: environment)
        #expect(plan.video?.dolbyVision == .native(profile: 5))
        #expect(plan.video?.output == .hdr10)
        #expect(plan.video?.toneMapping == .system)
        #expect(plan.notes.contains(.dolbyVisionNotShown(.displayLacksDolbyVision, showing: .hdr10)))
    }

    @Test func profile5WithoutTheSystemDecoderIsToneMappedByMPV() throws {
        let environment = with(tv) { $0.device.decodesDolbyVision = false }
        let plan = PlaybackPlanner.plan(try Make.canonical("detail-dv-p5-mkv"), environment: environment)
        #expect(plan.engine == .mpv)
        #expect(plan.video?.dolbyVision == .mpvToneMapped)
        #expect(plan.video?.output == .hdr10)
        #expect(plan.video?.toneMapping == .mpv)
        #expect(plan.notes.contains(.dolbyVisionNotShown(.engineCannotOutputDolbyVision, showing: .hdr10)))
    }

    @Test func profile8PlaysAsDolbyVisionOrItsBaseLayer() throws {
        let facts = try Make.canonical("detail-dv-p8-hdr10plus-mp4")
        let dv = PlaybackPlanner.plan(facts, environment: tv)
        #expect(dv.video?.dolbyVision == .native(profile: 8))
        #expect(dv.video?.output == .dolbyVision)

        let hdr10PlusTV = PlaybackPlanner.plan(facts, environment: Environments.all[3].environment)
        #expect(hdr10PlusTV.video?.dolbyVision == .baseLayer)
        #expect(hdr10PlusTV.video?.output == .hdr10Plus)
        #expect(hdr10PlusTV.notes.contains(.dolbyVisionNotShown(.displayLacksDolbyVision, showing: .hdr10Plus)))

        let noDecoder = PlaybackPlanner.plan(facts, environment: with(tv) { $0.device.decodesDolbyVision = false })
        #expect(noDecoder.video?.dolbyVision == .baseLayer)
        #expect(noDecoder.notes.contains(.dolbyVisionNotShown(.deviceLacksDolbyVision, showing: .hdr10)))
    }

    @Test func profile8HLGBaseLayer() {
        let facts = Make.facts("mkv", [Make.video("hevc", range: .dolbyVision(profile: 8),
                                                  dolbyVision: Make.dolbyVision(profile: 8, compatibility: 4), transfer: "arib-std-b67")])
        let plan = PlaybackPlanner.plan(facts, environment: with(tv) { $0.display.signals = [.sdr, .hlg, .hdr10] })
        #expect(plan.video?.dolbyVision == .baseLayer)
        #expect(plan.video?.output == .hlg)
    }

    @Test func profile7IsConvertedOnADolbyVisionDisplay() {
        let plan = PlaybackPlanner.plan(p7(), environment: tv)
        #expect(plan.engine == .native)
        #expect(plan.video?.dolbyVision == .convertToProfile8)
        #expect(plan.video?.output == .dolbyVision)
        #expect(plan.notes.contains(.enhancementLayerDropped(full: nil)))
    }

    @Test func profile7EnhancementLayerTypeComesFromTheFile() {
        #expect(PlaybackPlanner.plan(p7(enhancementLayer: .full), environment: tv).notes.contains(.enhancementLayerDropped(full: true)))
        #expect(PlaybackPlanner.plan(p7(enhancementLayer: .minimal), environment: tv).notes.contains(.enhancementLayerDropped(full: false)))
    }

    @Test func profile7BaseLayerWhenDolbyVisionIsntPossibleOrWanted() {
        let hdr10TV = PlaybackPlanner.plan(p7(), environment: with(tv) { $0.display.signals = [.sdr, .hdr10] })
        #expect(hdr10TV.video?.dolbyVision == .baseLayer)
        #expect(hdr10TV.video?.output == .hdr10)
        #expect(hdr10TV.notes.contains(.dolbyVisionNotShown(.displayLacksDolbyVision, showing: .hdr10)))
        #expect(!hdr10TV.notes.contains(.enhancementLayerDropped(full: nil)))

        let preference = PlaybackPlanner.plan(p7(), environment: tv, preferences: PlaybackPreferences(profile7: .baseLayer))
        #expect(preference.video?.dolbyVision == .baseLayer)
        #expect(preference.notes.contains(.dolbyVisionNotShown(.userPrefersBaseLayer, showing: .hdr10)))
    }

    @Test func profile7WithoutTheNativeEngineIsMPV() {
        let plan = PlaybackPlanner.plan(p7(), environment: with(tv) { $0.device.engines = [.avPlayer, .mpv] })
        #expect(plan.engine == .mpv)
        #expect(plan.video?.dolbyVision == .mpvToneMapped)
    }

    @Test func otherProfilesPlayTheirBaseLayer() {
        let p4 = Make.facts("mkv", [Make.video("hevc", range: .dolbyVision(profile: 4),
                                               dolbyVision: Make.dolbyVision(profile: 4, compatibility: 1), transfer: "smpte2084")])
        let plan = PlaybackPlanner.plan(p4, environment: tv)
        #expect(plan.engine == .native)
        #expect(plan.video?.dolbyVision == .baseLayer)
        #expect(plan.video?.output == .hdr10)
        #expect(plan.notes.contains(.dolbyVisionNotShown(.profileNotSupported, showing: .hdr10)))
    }

    /// An SDR base layer (compatibility 2): the native engine could only show SDR, while MPV applies
    /// the Dolby Vision metadata and shows HDR. The better picture wins.
    @Test func sdrBaseLayerPrefersMPVOnAnHDRDisplay() {
        let p82 = Make.facts("mkv", [Make.video("hevc", range: .dolbyVision(profile: 8),
                                                dolbyVision: Make.dolbyVision(profile: 8, compatibility: 2))])
        let hdr10TV = with(tv) { $0.display.signals = [.sdr, .hdr10] }
        let plan = PlaybackPlanner.plan(p82, environment: hdr10TV)
        #expect(plan.engine == .mpv)
        #expect(plan.video?.output == .hdr10)
        #expect(plan.fallbacks == [.native])
        // A Dolby Vision display: native Dolby Vision is best.
        #expect(PlaybackPlanner.plan(p82, environment: tv).video?.dolbyVision == .native(profile: 8))
        // No MPV: the SDR base layer.
        let noMPV = PlaybackPlanner.plan(p82, environment: with(hdr10TV) { $0.device.engines = [.native] })
        #expect(noMPV.video?.dolbyVision == .baseLayer)
        #expect(noMPV.video?.output == .sdr)
        #expect(noMPV.notes.contains(.dolbyVisionNotShown(.displayLacksDolbyVision, showing: .sdr)))
    }

    @Test func unknownProfileWithoutABaseLayerGoesToMPV() {
        let facts = Make.facts("mkv", [Make.video("hevc", range: .dolbyVision(profile: nil))])
        #expect(PlaybackPlanner.plan(facts, environment: tv).engine == .mpv)
    }

    @Test(arguments: [(1, "smpte2084", false, .hdr10), (1, "smpte2084", true, .hdr10Plus), (6, nil, false, .hdr10),
                      (4, nil, false, .hlg), (2, nil, false, .sdr)] as [(Int, String?, Bool, VideoSignal)])
    func baseLayerSignal(compatibility: Int, transfer: String?, hdr10Plus: Bool, expected: VideoSignal) {
        let stream = Make.video("hevc", range: .dolbyVision(profile: 8),
                                dolbyVision: Make.dolbyVision(profile: 8, compatibility: compatibility), hdr10Plus: hdr10Plus, transfer: transfer)
        #expect(DolbyVisionFacts(stream)?.baseLayer == expected)
    }

    @Test func baseLayerWithoutCompatibilityID() {
        #expect(DolbyVisionFacts(Make.video("hevc", range: .dolbyVision(profile: 5)))?.baseLayer == nil)
        #expect(DolbyVisionFacts(Make.video("hevc", range: .dolbyVision(profile: 7)))?.baseLayer == .hdr10)
        #expect(DolbyVisionFacts(Make.video("hevc", range: .dolbyVision(profile: 8), transfer: "arib-std-b67"))?.baseLayer == .hlg)
        #expect(DolbyVisionFacts(Make.video("hevc", range: .dolbyVision(profile: 8)))?.baseLayer == .hdr10)
        #expect(DolbyVisionFacts(Make.video("hevc", range: .hdr10)) == nil)
    }
}

@Suite struct HDRTests {
    @Test(arguments: [
        (.hdr10, [.sdr, .hdr10], .hdr10),
        (.hdr10, [.sdr], .sdr),
        (.hdr10Plus, [.sdr, .hdr10, .hdr10Plus], .hdr10Plus),
        (.hdr10Plus, [.sdr, .hdr10], .hdr10),
        (.hlg, [.sdr, .hlg], .hlg),
        (.hlg, [.sdr, .hdr10], .hdr10),
        (.hlg, [.sdr], .sdr),
        (.sdr, [.sdr, .hdr10, .dolbyVision], .sdr),
    ] as [(VideoSignal, Set<VideoSignal>, VideoSignal)])
    func fit(content: VideoSignal, display: Set<VideoSignal>, expected: VideoSignal) {
        #expect(PlaybackPlanner.fit(content, to: DisplayCapabilities(signals: display)) == expected)
    }

    @Test func toneMappingIsNoted() {
        let facts = Make.facts("mkv", [Make.video("hevc", range: .hdr10, transfer: "smpte2084")])
        let plan = PlaybackPlanner.plan(facts, environment: Environments.all[4].environment)
        #expect(plan.video?.output == .sdr)
        #expect(plan.video?.toneMapping == .system)
        #expect(plan.notes == [.toneMapped(from: .hdr10, to: .sdr)])
    }

    @Test func hdr10PlusOnAnHDR10Display() {
        let facts = Make.facts("mkv", [Make.video("hevc", range: .hdr10Plus, hdr10Plus: true, transfer: "smpte2084")])
        let plan = PlaybackPlanner.plan(facts, environment: tv)
        #expect(plan.video?.output == .hdr10)
        #expect(plan.notes == [.hdr10PlusShownAsHDR10])
    }

    @Test func mpvToneMapsItself() {
        let facts = Make.facts("mkv", [Make.video("vc1"), Make.audio("a", "aac", channels: 2)])
        var hdr = facts
        hdr.streams[0].dynamicRange = .hdr10
        let plan = PlaybackPlanner.plan(hdr, environment: Environments.all[7].environment)
        #expect(plan.engine == .mpv)
        #expect(plan.video?.toneMapping == .mpv)
        #expect(PlaybackPlanner.plan(facts, environment: tv).video?.toneMapping == nil)
    }
}

@Suite struct AudioTests {
    @Test func eac3AtmosIsPassedThrough() throws {
        let plan = PlaybackPlanner.plan(try Make.canonical("detail-dv-p5-mkv"), environment: tv)
        #expect(plan.audio?.mode == .passthrough(.eac3))
        #expect(plan.notes.allSatisfy { if case .atmosNotPassedThrough = $0 { false } else { true } })
    }

    @Test func trueHDAtmosIsDecodedAndDownmixed() throws {
        let plan = PlaybackPlanner.plan(try Make.canonical("detail-dv-p7-truehd-atmos"), environment: tv)
        #expect(plan.audio?.mode == .decode(channels: 6))
        #expect(plan.notes.contains(.atmosNotPassedThrough(codec: "truehd", .platformCannotPassthrough)))
        #expect(plan.notes.contains(.downmixed(from: 8, to: 6)))
    }

    @Test func passthroughNeedsTheRouteTheEngineAndThePreference() throws {
        let facts = try Make.canonical("detail-dv-p5-mkv")
        // Headphones: still handed over compressed; the system decodes it for them.
        let airPods = PlaybackPlanner.plan(facts, environment: Environments.all[5].environment)
        #expect(airPods.audio?.mode == .passthrough(.eac3))
        #expect(airPods.notes.contains(.atmosNotPassedThrough(codec: "eac3", .routeCannotPassthrough)))
        #expect(airPods.notes.contains(.downmixed(from: 6, to: 2)))
        // Spatial headphones keep Atmos.
        let spatial = PlaybackPlanner.plan(facts, environment: with(Environments.all[5].environment) { $0.audio.rendersSpatialAudio = true })
        #expect(spatial.audio?.mode == .passthrough(.eac3))
        #expect(!spatial.notes.contains { if case .atmosNotPassedThrough = $0 { true } else { false } })

        let off = PlaybackPlanner.plan(facts, environment: tv, preferences: PlaybackPreferences(allowsPassthrough: false))
        #expect(off.audio?.mode == .decode(channels: 6))
        #expect(off.notes.contains(.atmosNotPassedThrough(codec: "eac3", .passthroughTurnedOff)))

        let mpv = PlaybackPlanner.plan(facts, environment: with(tv) { $0.device.engines = [.mpv] })
        #expect(mpv.audio?.mode == .decode(channels: 6))
        #expect(mpv.notes.contains(.atmosNotPassedThrough(codec: "eac3", .engineCannotPassthrough)))

        // A receiver that takes AC3 only: EAC3 still goes to the system, which decodes it to PCM.
        let ac3Only = PlaybackPlanner.plan(facts, environment: with(tv) { $0.audio.passthrough = [.ac3] })
        #expect(ac3Only.audio?.mode == .passthrough(.eac3))
        #expect(ac3Only.notes.contains(.atmosNotPassedThrough(codec: "eac3", .routeCannotPassthrough)))
    }

    @Test func ac3IsPassedThroughOnAVPlayerToo() {
        let facts = Make.facts("mp4", [Make.video("h264", bitDepth: 8), Make.audio("a", "ac3")])
        let plan = PlaybackPlanner.plan(facts, environment: with(tv) { $0.device.engines = [.avPlayer, .mpv] })
        #expect(plan.engine == .avPlayer)
        #expect(plan.audio?.mode == .passthrough(.ac3))
    }

    @Test func noAudioStream() {
        let plan = PlaybackPlanner.plan(Make.facts("mkv", [Make.video("hevc")]), environment: tv)
        #expect(plan.audio == nil)
    }

    @Test func missingChannelCountIsTreatedAsStereo() {
        var stream = Make.audio("a", "flac")
        stream.channels = nil
        let plan = PlaybackPlanner.plan(Make.facts("mkv", [Make.video("hevc"), stream]), environment: tv)
        #expect(plan.audio?.mode == .decode(channels: 2))
    }

    // Track selection: choice, then the preferred language (its selected/default track first), then
    // the file's selected, default, first.
    static let tracks = Make.facts("mkv", [
        Make.video("hevc"),
        Make.audio("en-commentary", "aac", language: "en"),
        Make.audio("en-main", "truehd", language: "en", isDefault: true),
        Make.audio("fr", "ac3", language: "fr"),
        Make.audio("de", "ac3", language: "de", selected: true),
    ])

    @Test(arguments: [
        (nil, nil, "de"),
        (nil, "en", "en-main"),
        (nil, "fre", "fr"),
        (nil, "ja", "de"),
        ("fr", "en", "fr"),
        ("missing", nil, "de"),
    ] as [(String?, String?, String)])
    func trackSelection(choice: String?, language: String?, expected: String) {
        let plan = PlaybackPlanner.plan(Self.tracks, environment: tv, preferences: PlaybackPreferences(audioLanguage: language),
                                        choice: TrackSelection(audio: choice))
        #expect(plan.audio?.streamID == expected)
    }

    @Test func defaultBeatsFirstWithoutASelectedTrack() {
        var facts = Self.tracks
        facts.streams.removeLast()
        #expect(PlaybackPlanner.plan(facts, environment: tv).audio?.streamID == "en-main")
    }
}

@Suite struct SubtitleTests {
    static let facts = Make.facts("mkv", [
        Make.video("hevc"), Make.audio("a", "eac3"),
        Make.subtitle("forced", "pgs", forced: true),
        Make.subtitle("full", "pgs"),
        Make.subtitle("ass", "ass", language: "ja"),
        Make.subtitle("srt", "srt", language: "fr", external: true),
        Make.subtitle("smi", "smi", language: "ko", external: true),
    ])

    @Test func nativeOffersBitmapsASSAndText() {
        let plan = PlaybackPlanner.plan(Self.facts, environment: tv)
        #expect(plan.engine == .native)
        #expect(plan.subtitles.offered == ["forced", "full", "ass", "srt"])
    }

    @Test func automaticPrefersTheFullTrackOverForced() {
        let plan = PlaybackPlanner.plan(Self.facts, environment: tv, preferences: PlaybackPreferences(subtitleLanguage: "eng"))
        #expect(plan.subtitles.streamID == "full")
        #expect(plan.subtitles.renderer == .overlayBitmap)
    }

    @Test func forcedIsUsedWhenItsTheOnlyTrack() {
        var facts = Self.facts
        facts.streams.removeAll { $0.id == "full" }
        let plan = PlaybackPlanner.plan(facts, environment: tv, preferences: PlaybackPreferences(subtitleLanguage: "en"))
        #expect(plan.subtitles.streamID == "forced")
    }

    @Test(arguments: [("ass", SubtitlePlan.Renderer.libass), ("srt", .overlayText), ("full", .overlayBitmap)])
    func nativeRenderers(id: String, renderer: SubtitlePlan.Renderer) {
        let plan = PlaybackPlanner.plan(Self.facts, environment: tv, choice: TrackSelection(subtitle: .stream(id)))
        #expect(plan.subtitles.streamID == id)
        #expect(plan.subtitles.renderer == renderer)
    }

    @Test func aStreamTheEngineCantShowIsntSelected() {
        let plan = PlaybackPlanner.plan(Self.facts, environment: tv, choice: TrackSelection(subtitle: .stream("smi")))
        #expect(plan.subtitles.streamID == nil)
        #expect(plan.subtitles.renderer == nil)
    }

    @Test func offAndNoPreferenceMeanNoSubtitle() {
        #expect(PlaybackPlanner.plan(Self.facts, environment: tv).subtitles.streamID == nil)
        let off = PlaybackPlanner.plan(Self.facts, environment: tv, preferences: PlaybackPreferences(subtitleLanguage: "en"),
                                       choice: TrackSelection(subtitle: .off))
        #expect(off.subtitles.streamID == nil)
    }

    @Test func mpvRendersEverythingItself() {
        let plan = PlaybackPlanner.plan(Self.facts, environment: with(tv) { $0.device.engines = [.mpv] },
                                        choice: TrackSelection(subtitle: .stream("smi")))
        #expect(plan.subtitles.offered.count == 5)
        #expect(plan.subtitles.renderer == .engine)
    }

    // The AVPlayer subtitle policy.
    @Test(arguments: [("srt", true, true), ("vtt", true, true), ("ass", true, false), ("ssa", true, false), ("smi", true, false),
                      ("mov_text", false, true), ("eia_608", false, true), ("pgs", false, false), ("vobsub", false, false),
                      ("dvd_subtitle", false, false), ("ass", false, false), ("srt", false, false)])
    func avPlayer(codec: String, external: Bool, offered: Bool) {
        #expect(SubtitlePolicy.isOffered(Make.subtitle(codec, codec, external: external), on: .avPlayer) == offered)
    }

    @Test(arguments: [("srt", true, true), ("ass", true, true), ("smi", true, false), ("pgs", false, true), ("hdmv_pgs_subtitle", false, true),
                      ("dvd_subtitle", false, true), ("ass", false, true), ("subrip", false, true), ("eia_608", false, false)])
    func native(codec: String, external: Bool, offered: Bool) {
        #expect(SubtitlePolicy.isOffered(Make.subtitle(codec, codec, external: external), on: .native,
                                         features: Set(NativeFeature.allCases)) == offered)
    }

    @Test(arguments: ["srt", "ass", "pgs", "vobsub", "mov_text", "smi"])
    func mpvOffersEverything(codec: String) {
        #expect(SubtitlePolicy.isOffered(Make.subtitle(codec, codec), on: .mpv))
        #expect(SubtitlePolicy.isOffered(Make.subtitle(codec, codec, external: true), on: .mpv))
    }

    @Test func onlySubtitleStreams() {
        #expect(!SubtitlePolicy.isOffered(MediaStream(id: "a", kind: .audio), on: .mpv))
    }

    @Test func sidecarWithoutAFormatOnlyOnMPV() {
        var stream = MediaStream(id: "x", kind: .subtitle)
        stream.key = "/sidecar/x"
        #expect(SubtitlePolicy.isOffered(stream, on: .mpv))
        #expect(!SubtitlePolicy.isOffered(stream, on: .native))
        #expect(!SubtitlePolicy.isOffered(stream, on: .avPlayer))
    }
}

@Suite struct DisplayCriteriaTests {
    @Test func tvMatchesFrameRateAndRange() throws {
        let plan = PlaybackPlanner.plan(try Make.canonical("detail-dv-p7-truehd-atmos"), environment: tv)
        #expect(plan.display == DisplayCriteria(frameRate: 60, signal: .dolbyVision))
    }

    @Test func onlyWhatMatchContentAsksFor() throws {
        let facts = try Make.canonical("detail-dv-p5-mkv")
        let rateOnly = with(tv) { $0.display.matchesDynamicRange = false }
        #expect(PlaybackPlanner.plan(facts, environment: rateOnly).display == DisplayCriteria(frameRate: 23.976, signal: nil))
        let neither = with(rateOnly) { $0.display.matchesFrameRate = false }
        #expect(PlaybackPlanner.plan(facts, environment: neither).display == nil)
    }

    @Test func notOnMacOrIPhone() throws {
        let facts = try Make.canonical("detail-dv-p5-mkv")
        #expect(PlaybackPlanner.plan(facts, environment: Environments.all[6].environment).display == nil)
        #expect(PlaybackPlanner.plan(facts, environment: Environments.all[8].environment).display == nil)
    }

    @Test func unknownFrameRateMatchesRangeOnly() {
        var video = Make.video("hevc", range: .hdr10, transfer: "smpte2084")
        video.frameRate = nil
        let plan = PlaybackPlanner.plan(Make.facts("mkv", [video]), environment: tv)
        #expect(plan.display == DisplayCriteria(frameRate: nil, signal: .hdr10, matchesFrameRate: true))
    }

    @Test func rateLeftAloneWhenNotMatched() throws {
        let rangeOnly = with(tv) { $0.display.matchesFrameRate = false }
        let plan = PlaybackPlanner.plan(try Make.canonical("detail-dv-p5-mkv"), environment: rangeOnly)
        #expect(plan.display?.matchesFrameRate == false)
        #expect(plan.display?.frameRate == nil)
    }
}

@Suite struct NoteTests {
    @Test func everyNoteHasAMessage() {
        let notes: [PlanNote] = [
            .dolbyVisionNotShown(.displayLacksDolbyVision, showing: .hdr10), .dolbyVisionNotShown(.deviceLacksDolbyVision, showing: .sdr),
            .dolbyVisionNotShown(.engineCannotOutputDolbyVision, showing: .hdr10), .dolbyVisionNotShown(.userPrefersBaseLayer, showing: .hdr10),
            .dolbyVisionNotShown(.profileNotSupported, showing: .hdr10),
            .enhancementLayerDropped(full: true), .enhancementLayerDropped(full: false), .enhancementLayerDropped(full: nil),
            .toneMapped(from: .hdr10, to: .sdr), .hdr10PlusShownAsHDR10,
            .atmosNotPassedThrough(codec: "truehd", .platformCannotPassthrough), .atmosNotPassedThrough(codec: "eac3", .routeCannotPassthrough),
            .atmosNotPassedThrough(codec: "eac3", .engineCannotPassthrough), .atmosNotPassedThrough(codec: "eac3", .passthroughTurnedOff),
            .downmixed(from: 8, to: 6), .mayNotPlay(reason: "x"),
        ]
        for note in notes {
            #expect(note.message.hasSuffix("."))
            #expect(note.message.count > 20)
        }
        #expect(Set(notes.map(\.message)).count == notes.count)
    }
}

/// Until a native feature is built, the planner doesn't plan it.
@Suite struct NativeFeatureTests {
    static let built = with(tv) { $0.device.nativeFeatures = NativeFeature.built }

    @Test func passthroughIsBuilt() throws {
        #expect(NativeFeature.built.contains(.passthrough))
        let plan = PlaybackPlanner.plan(try Make.canonical("detail-dv-p5-mkv"), environment: Self.built)
        #expect(plan.audio?.mode == .passthrough(.eac3))
        #expect(plan.compressedAudio == [.ac3, .eac3])
    }

    @Test func withoutPassthroughTheNativeEngineDecodes() throws {
        let plan = PlaybackPlanner.plan(try Make.canonical("detail-dv-p5-mkv"), environment: with(tv) { $0.device.nativeFeatures = [] })
        #expect(plan.engine == .native)
        #expect(plan.audio?.mode == .decode(channels: 6))
        #expect(plan.compressedAudio.isEmpty)
        #expect(plan.notes.contains(.atmosNotPassedThrough(codec: "eac3", .engineCannotPassthrough)))
    }

    @Test func compressedAudioFollowsTheEngineAndThePreference() throws {
        let facts = try Make.canonical("detail-dv-p5-mkv")
        #expect(PlaybackPlanner.plan(facts, environment: with(tv) { $0.device.engines = [.mpv] }).compressedAudio.isEmpty)
        #expect(PlaybackPlanner.plan(facts, environment: tv, preferences: PlaybackPreferences(allowsPassthrough: false)).compressedAudio.isEmpty)
        // A TrueHD track is decoded, but EAC3 tracks would still be handed over compressed.
        let art = PlaybackPlanner.plan(try Make.canonical("detail-dv-p7-truehd-atmos"), environment: tv)
        #expect(art.audio?.mode == .decode(channels: 6))
        #expect(art.compressedAudio == [.ac3, .eac3])
    }

    @Test func profile7ConversionIsBuilt() {
        #expect(NativeFeature.built.contains(.profile7Conversion))
        let plan = PlaybackPlanner.plan(p7(), environment: Self.built)
        #expect(plan.engine == .native)
        #expect(plan.video?.dolbyVision == .convertToProfile8)
    }

    @Test func withoutConversionProfile7PlaysItsBaseLayer() {
        let plan = PlaybackPlanner.plan(p7(), environment: with(tv) { $0.device.nativeFeatures = [.passthrough] })
        #expect(plan.engine == .native)
        #expect(plan.video?.dolbyVision == .baseLayer)
        #expect(plan.notes.contains(.dolbyVisionNotShown(.profile7ConversionUnavailable, showing: .hdr10)))
    }

    @Test func bitmapSubtitlesAreBuilt() {
        #expect(NativeFeature.built.contains(.bitmapSubtitles))
        let plan = PlaybackPlanner.plan(SubtitleTests.facts, environment: Self.built, choice: TrackSelection(subtitle: .stream("full")))
        #expect(plan.subtitles.offered == ["forced", "full", "ass", "srt"])
        #expect(plan.subtitles.renderer == .overlayBitmap)
    }

    @Test func withoutBitmapsPGSIsHidden() {
        let plan = PlaybackPlanner.plan(SubtitleTests.facts, environment: with(tv) { $0.device.nativeFeatures = [] })
        #expect(plan.engine == .native)
        #expect(plan.subtitles.offered == ["ass", "srt"])
    }

    @Test func styledASSIsBuilt() {
        #expect(NativeFeature.built.contains(.styledASS))
        let plan = PlaybackPlanner.plan(SubtitleTests.facts, environment: Self.built, choice: TrackSelection(subtitle: .stream("ass")))
        #expect(plan.subtitles.renderer == .libass)
        #expect(SubtitlePolicy.isOffered(sidecarFormat: "ass", on: .native))
    }

    @Test func assWithoutLibassIsPlainText() {
        let withoutLibass = with(tv) { $0.device.nativeFeatures = NativeFeature.built.subtracting([.styledASS]) }
        let plan = PlaybackPlanner.plan(SubtitleTests.facts, environment: withoutLibass, choice: TrackSelection(subtitle: .stream("ass")))
        #expect(plan.subtitles.renderer == .overlayText, "ASS shown as plain text")
        #expect(!SubtitlePolicy.isOffered(sidecarFormat: "ass", on: .native, features: []))
        #expect(SubtitlePolicy.isOffered(sidecarFormat: "ass", on: .native, features: [.styledASS]))
    }

    @Test func transportStreamsGoToMPVUntilSupported() {
        let ts = Make.facts("ts", [Make.video("h264", bitDepth: 8), Make.audio("a", "ac3")])
        #expect(PlaybackPlanner.plan(ts, environment: Self.built).engine == .mpv)
        #expect(PlaybackPlanner.plan(ts, environment: tv).engine == .native)
    }
}


/// `SubtitleMode`: which subtitle comes on by itself, given the audio's language.
@Suite struct SubtitleModeTests {
    /// English and Japanese audio; English forced + full, Japanese full.
    static func facts(audio: String?) -> MediaFacts {
        Make.facts("mkv", [
            Make.video("hevc"), Make.audio("a", "eac3", language: audio),
            Make.subtitle("en-forced", "srt", language: "en", forced: true),
            Make.subtitle("en-full", "srt", language: "en"),
            Make.subtitle("ja-full", "srt", language: "ja"),
            Make.subtitle("ja-forced", "srt", language: "ja", forced: true),
        ])
    }

    static func pick(_ mode: SubtitleMode, audio: String?, subtitles: String? = "en") -> String? {
        PlaybackPlanner.plan(facts(audio: audio), environment: tv,
                             preferences: PlaybackPreferences(subtitleLanguage: subtitles, subtitleMode: mode)).subtitles.streamID
    }

    @Test(arguments: [
        // mode, audio, subtitle language, expected
        (SubtitleMode.off, "ja", "en", nil),
        (.always, "en", "en", "en-full"),
        (.always, "ja", "en", "en-full"),
        (.forcedOnly, "ja", "en", "en-forced"),
        (.forcedOnly, "en", "en", "en-forced"),
        (.automatic, "ja", "en", "en-full"),    // foreign audio: full subtitles
        (.automatic, "eng", "en", "en-forced"), // own language: forced lines only
        (.automatic, nil, "en", "en-forced"),   // unknown audio language: treated as own
        (.automatic, "und", "en", "en-forced"),
        (.automatic, "ja", nil, "ja-forced"),   // no subtitle language: forced in the audio's language
        (.forcedOnly, "ja", "de", "ja-forced"), // none in German: forced in the audio's language
        (.always, "ja", "de", nil),
    ] as [(SubtitleMode, String?, String?, String?)])
    func picks(mode: SubtitleMode, audio: String?, subtitles: String?, expected: String?) {
        #expect(Self.pick(mode, audio: audio, subtitles: subtitles) == expected)
    }

    @Test func automaticWithoutAForcedTrackShowsNothingForOwnLanguage() {
        var facts = Self.facts(audio: "en")
        facts.streams.removeAll { $0.forced }
        let plan = PlaybackPlanner.plan(facts, environment: tv, preferences: PlaybackPreferences(subtitleLanguage: "en", subtitleMode: .automatic))
        #expect(plan.subtitles.streamID == nil)
    }

    /// Same language: PGS, then text, then DVD pictures, whatever the file's order.
    @Test func pgsThenTextThenVobSub() {
        var streams = [Make.video("hevc"), Make.audio("a", "eac3", language: "ja"),
                       Make.subtitle("vob", "dvd_subtitle", language: "en"),
                       Make.subtitle("srt", "srt", language: "en"),
                       Make.subtitle("pgs", "pgs", language: "en")]
        func pick() -> String? {
            PlaybackPlanner.plan(Make.facts("mkv", streams), environment: tv,
                                 preferences: PlaybackPreferences(subtitleLanguage: "en", subtitleMode: .always)).subtitles.streamID
        }
        #expect(pick() == "pgs")
        streams.removeLast()
        #expect(pick() == "srt")
        streams.removeLast()
        #expect(pick() == "vob")
    }

    @Test func anExplicitChoiceBeatsTheMode() {
        let plan = PlaybackPlanner.plan(Self.facts(audio: "en"), environment: tv,
                                        preferences: PlaybackPreferences(subtitleLanguage: "en", subtitleMode: .off),
                                        choice: TrackSelection(subtitle: .stream("ja-full")))
        #expect(plan.subtitles.streamID == "ja-full")
    }
}
