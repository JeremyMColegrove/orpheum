import Foundation
import MediaCore

/// Decides how a file plays. A pure, deterministic function: same inputs, same plan.
///
/// Order of decisions, each independent of the ones after it:
/// 1. the audio track (choice, then preferences, then the file's flags),
/// 2. for every engine that plays the file with that track: its video handling, output and audio
///    mode; the best wins (never looking at the subtitle),
/// 3. subtitles for that engine.
///
/// Rules (each is tested, see PlaybackPlannerTests): every input gives a plan; subtitles never
/// change the engine, video or audio; more capability never gives a worse plan; every compromise
/// has a note. Re-run it whenever an input changes: facts confirmed from the file, a track picked,
/// the audio route or display changed.
public enum PlaybackPlanner {
    public static func plan(_ facts: MediaFacts, environment: PlaybackEnvironment,
                            preferences: PlaybackPreferences = PlaybackPreferences(),
                            choice: TrackSelection = TrackSelection()) -> PlaybackPlan {
        let audioStream = selectAudio(facts, preferences: preferences, choice: choice)
        let device = environment.device

        // Every engine that plays the file gets a plan; the best one wins, ties going to the
        // preference order. (Preferring the native engine outright would be worse in one case: Dolby
        // Vision with an SDR base layer on an HDR display, where only MPV can show HDR.)
        let playable = EngineChoice.preferenceOrder.filter {
            EngineSupport.canPlay($0, facts: facts, audio: audioStream, device: device)
        }
        var notes: [PlanNote] = []
        var candidates = playable
        if candidates.isEmpty {
            // Only when MPV isn't in this build: try the best engine there is anyway.
            candidates = EngineChoice.preferenceOrder.filter(device.engines.contains)
            notes.append(.mayNotPlay(reason: "no engine in this build supports its format"))
        }
        let options = (candidates.isEmpty ? [.mpv] : candidates).map { engine in
            EngineOption(engine: engine, facts: facts, audio: audioStream, environment: environment, preferences: preferences)
        }
        // Stable: among equals, the earlier (preferred) engine stays first.
        let ranked = options.enumerated().sorted { lhs, rhs in
            lhs.element.quality != rhs.element.quality ? lhs.element.quality > rhs.element.quality : lhs.offset < rhs.offset
        }.map(\.element)
        let best = ranked[0]
        notes.append(contentsOf: best.notes)

        let subtitles = planSubtitles(facts, engine: best.engine, features: device.nativeFeatures, preferences: preferences,
                                      choice: choice, audio: audioStream)
        let display = displayCriteria(video: best.video, stream: facts.videoStreams.first, environment: environment)
        let compressed: [PassthroughFormat] = enginePassesThrough(best.engine, features: device.nativeFeatures) && preferences.allowsPassthrough
            ? [.ac3, .eac3] : []

        return PlaybackPlan(engine: best.engine, fallbacks: ranked.dropFirst().map(\.engine), video: best.video,
                            audio: best.audio, subtitles: subtitles, display: display, compressedAudio: compressed, notes: notes)
    }

    /// One engine's video and audio plan for a file, and how good it is.
    struct EngineOption {
        let engine: EngineChoice
        let video: VideoPlan?
        let audio: AudioPlan?
        let notes: [PlanNote]
        let quality: Quality

        init(engine: EngineChoice, facts: MediaFacts, audio audioStream: MediaStream?, environment: PlaybackEnvironment,
             preferences: PlaybackPreferences) {
            self.engine = engine
            var notes: [PlanNote] = []
            var video: VideoPlan?
            if let stream = facts.videoStreams.first {
                let (plan, videoNotes) = planVideo(stream, facts: facts, engine: engine, environment: environment, preferences: preferences)
                video = plan
                notes += videoNotes
            }
            var audio: AudioPlan?
            if let audioStream {
                let (plan, audioNotes) = planAudio(audioStream, engine: engine, route: environment.audio, preferences: preferences,
                                                   features: environment.device.nativeFeatures)
                audio = plan
                notes += audioNotes
            }
            self.video = video
            self.audio = audio
            self.notes = notes
            quality = Quality(video: video, audio: audio, audioStream: audioStream, route: environment.audio)
        }
    }

    /// Picture first, then keeping Atmos, then channels.
    struct Quality: Comparable {
        let picture: Int
        let atmos: Int
        let channels: Int

        init(video: VideoPlan?, audio: AudioPlan?, audioStream: MediaStream?, route: AudioRoute) {
            picture = video?.output.rank ?? 0
            switch audio?.mode {
            case let .passthrough(format)?:
                let source = max(1, audioStream?.channels ?? 2)
                let bitstreamed = route.passthrough.contains(format)
                atmos = audioStream?.isAtmos == true && (bitstreamed || route.rendersSpatialAudio) ? 1 : 0
                channels = bitstreamed ? source : min(source, route.maxPCMChannels)
            case let .decode(channels)?:
                atmos = 0
                self.channels = channels
            case nil:
                atmos = 0
                channels = 0
            }
        }

        static func < (lhs: Quality, rhs: Quality) -> Bool {
            (lhs.picture, lhs.atmos, lhs.channels) < (rhs.picture, rhs.atmos, rhs.channels)
        }
    }

    /// Whether `engine` can play the audio stream `streamID` of this file. Choosing a track the
    /// current engine can't play means reopening the file in the engine a new plan picks.
    public static func engine(_ engine: EngineChoice, plays streamID: String, in facts: MediaFacts) -> Bool {
        guard let stream = facts.audioStreams.first(where: { $0.id == streamID }) else { return false }
        return EngineSupport.engine(engine, plays: stream)
    }

    // MARK: Audio track

    static func selectAudio(_ facts: MediaFacts, preferences: PlaybackPreferences, choice: TrackSelection) -> MediaStream? {
        let streams = facts.audioStreams
        if let id = choice.audio, let chosen = streams.first(where: { $0.id == id }) { return chosen }
        // The server's own pick (the user chose it in another Plex app) stands, whatever it is.
        if let language = preferences.audioLanguage {
            let matching = streams.filter { Language.same($0.languageTag ?? $0.languageCode, language) }
            if let chosen = matching.first(where: \.selected) { return chosen }
            if let best = accessibleAudio(matching, preferences: preferences) { return best }
        }
        if let chosen = streams.first(where: \.selected) { return chosen }
        return accessibleAudio(streams, preferences: preferences)
    }

    /// The file's default (else first) track among `streams`, with audio description as the
    /// system asks: wanted, the description track in that track's language; not wanted, never a
    /// description track while there's another.
    static func accessibleAudio(_ streams: [MediaStream], preferences: PlaybackPreferences) -> MediaStream? {
        let plain = streams.filter { !$0.describesVideo }
        let pool = plain.isEmpty ? streams : plain
        guard let main = pool.first(where: \.isDefault) ?? pool.first else { return nil }
        if preferences.prefersAudioDescription {
            let language = main.languageTag ?? main.languageCode
            let described = streams.filter { $0.describesVideo && (language == nil || Language.same($0.languageTag ?? $0.languageCode, language)) }
            if let track = described.first(where: \.isDefault) ?? described.first { return track }
        }
        return main
    }

    // MARK: Video

    static func planVideo(_ stream: MediaStream, facts: MediaFacts, engine: EngineChoice, environment: PlaybackEnvironment,
                          preferences: PlaybackPreferences) -> (VideoPlan, [PlanNote]) {
        let display = environment.display
        var notes: [PlanNote] = []
        var handling = DolbyVisionHandling.none
        var loss: PlanNote.DolbyVisionLoss?
        let dolbyVision = DolbyVisionFacts(stream)

        if let dolbyVision {
            switch engine {
            case .mpv:
                handling = .mpvToneMapped
                loss = .engineCannotOutputDolbyVision
            case .native, .avPlayer:
                (handling, loss) = dolbyVisionHandling(dolbyVision, engine: engine, device: environment.device,
                                                       display: display, preferences: preferences)
            }
        }

        // What the picture is before it meets the display.
        let presented: VideoSignal = switch handling {
        case .native, .convertToProfile8, .mpvToneMapped: .dolbyVision
        case .baseLayer: dolbyVision?.baseLayer ?? .sdr
        case .none: contentSignal(stream)
        }
        // MPV never outputs Dolby Vision or HDR10+ metadata; it tone-maps to what the display takes.
        let output = fit(presented, to: display, excluding: engine == .mpv ? [.dolbyVision, .hdr10Plus] : [])

        if dolbyVision != nil {
            if output != .dolbyVision {
                notes.append(.dolbyVisionNotShown(loss ?? .displayLacksDolbyVision, showing: output))
            }
            if handling == .convertToProfile8, dolbyVision?.hasEnhancementLayer == true {
                notes.append(.enhancementLayerDropped(full: facts.enhancementLayer.map { $0 == .full }))
            }
        } else if presented == .hdr10Plus, output == .hdr10 {
            notes.append(.hdr10PlusShownAsHDR10)
        } else if output.rank < presented.rank {
            notes.append(.toneMapped(from: presented, to: output))
        }

        // HDR10+ shown as HDR10 is the same picture without its dynamic metadata, not tone-mapped.
        let compressed = output.rank < presented.rank && !(presented == .hdr10Plus && output == .hdr10)
        let toneMapping: ToneMapping? = if handling == .mpvToneMapped || (engine == .mpv && compressed) {
            .mpv
        } else if compressed {
            .system
        } else {
            nil
        }

        let (processing, processingNotes) = planProcessing(preferences.frameProcessing, engine: engine, dolbyVision: handling,
                                                           features: environment.device.nativeFeatures)
        notes += processingNotes
        return (VideoPlan(streamID: stream.id, dolbyVision: handling, output: output, toneMapping: toneMapping,
                          processing: processing), notes)
    }

    /// The picture steps that apply: only the native engine processes pictures, only with a stage
    /// in this build, and never a picture it sends as Dolby Vision (the metadata would be lost).
    /// Every step left out gets a note. Processing never changes the engine choice (`Quality` ignores it).
    static func planProcessing(_ wanted: [FrameProcessing], engine: EngineChoice, dolbyVision: DolbyVisionHandling,
                               features: Set<NativeFeature>) -> ([FrameProcessing], [PlanNote]) {
        guard !wanted.isEmpty else { return ([], []) }
        let skipAll: PlanNote.ProcessingSkip? = switch (engine, dolbyVision) {
        case (.mpv, _), (.avPlayer, _): .engineCannotProcess
        case (.native, .native), (.native, .convertToProfile8): .keepsDolbyVision
        case (.native, _): nil
        }
        if let skipAll { return ([], wanted.map { .frameProcessingSkipped($0, skipAll) }) }
        let kept = wanted.filter { features.contains($0.feature) }
        let notes = wanted.filter { !features.contains($0.feature) }.map { PlanNote.frameProcessingSkipped($0, .notBuilt) }
        return (kept, notes)
    }

    /// The handling for a Dolby Vision stream on the native engine or AVPlayer, and why Dolby Vision
    /// won't be shown when that is already clear (the display check comes after).
    static func dolbyVisionHandling(_ dolbyVision: DolbyVisionFacts, engine: EngineChoice, device: DeviceCapabilities,
                                    display: DisplayCapabilities, preferences: PlaybackPreferences)
        -> (DolbyVisionHandling, PlanNote.DolbyVisionLoss?) {
        let displayShowsIt = display.signals.contains(.dolbyVision)
        switch dolbyVision.profile {
        case 5?:
            // No usable base layer: the system's decoder renders it (mapping it to the display if
            // needed). `EngineSupport` only lets profile 5 here when the device has that decoder.
            return (.native(profile: 5), nil)
        case 8?:
            if !device.decodesDolbyVision { return (.baseLayer, .deviceLacksDolbyVision) }
            return displayShowsIt ? (.native(profile: 8), nil) : (.baseLayer, .displayLacksDolbyVision)
        case 7? where engine == .native:
            if !device.decodesDolbyVision { return (.baseLayer, .deviceLacksDolbyVision) }
            if !displayShowsIt { return (.baseLayer, .displayLacksDolbyVision) }
            if preferences.profile7 == .baseLayer { return (.baseLayer, .userPrefersBaseLayer) }
            return device.nativeFeatures.contains(.profile7Conversion) ? (.convertToProfile8, nil) : (.baseLayer, .profile7ConversionUnavailable)
        default:
            // Profiles 4, 9, 10 and unknown: not verified on Apple hardware; play the base layer.
            return (.baseLayer, .profileNotSupported)
        }
    }

    static func contentSignal(_ stream: MediaStream) -> VideoSignal {
        switch stream.dynamicRange {
        case .sdr: .sdr
        case .hdr10: .hdr10
        case .hdr10Plus: .hdr10Plus
        case .hlg: .hlg
        case .dolbyVision: .dolbyVision
        }
    }

    /// The best format at or below `signal` that the display shows.
    static func fit(_ signal: VideoSignal, to display: DisplayCapabilities, excluding excluded: Set<VideoSignal> = []) -> VideoSignal {
        let chain: [VideoSignal] = switch signal {
        case .dolbyVision: [.dolbyVision, .hdr10, .sdr]
        case .hdr10Plus: [.hdr10Plus, .hdr10, .sdr]
        case .hdr10: [.hdr10, .sdr]
        case .hlg: [.hlg, .hdr10, .sdr]
        case .sdr: [.sdr]
        }
        return chain.first { display.signals.contains($0) && !excluded.contains($0) } ?? .sdr
    }

    // MARK: Audio mode

    static func planAudio(_ stream: MediaStream, engine: EngineChoice, route: AudioRoute,
                          preferences: PlaybackPreferences, features: Set<NativeFeature>) -> (AudioPlan, [PlanNote]) {
        let codec = stream.codec?.lowercased() ?? ""
        let format: PassthroughFormat? = switch codec {
        case "ac3": .ac3
        case "eac3": .eac3
        default: nil
        }
        var notes: [PlanNote] = []
        let passesThrough = enginePassesThrough(engine, features: features)
        let sourceChannels = max(1, stream.channels ?? 2)
        let channels = min(sourceChannels, route.maxPCMChannels)
        if let format, passesThrough, preferences.allowsPassthrough {
            // Compressed to the system: bitstreamed if the output takes it, otherwise the system
            // decodes it for the output (Atmos survives on spatial headphones).
            if !route.passthrough.contains(format) {
                if stream.isAtmos, !route.rendersSpatialAudio {
                    notes.append(.atmosNotPassedThrough(codec: codec, .routeCannotPassthrough))
                }
                if channels < sourceChannels { notes.append(.downmixed(from: sourceChannels, to: channels)) }
            }
            return (AudioPlan(streamID: stream.id, mode: .passthrough(format)), notes)
        }
        if stream.isAtmos {
            // The most basic reason first: the format, the output, the setting, then the engine.
            let reason: PlanNote.AtmosLoss = if format == nil {
                .platformCannotPassthrough
            } else if !route.passthrough.contains(format!), !route.rendersSpatialAudio {
                .routeCannotPassthrough
            } else if !preferences.allowsPassthrough {
                .passthroughTurnedOff
            } else {
                .engineCannotPassthrough
            }
            notes.append(.atmosNotPassedThrough(codec: codec, reason))
        }
        if channels < sourceChannels {
            notes.append(.downmixed(from: sourceChannels, to: channels))
        }
        return (AudioPlan(streamID: stream.id, mode: .decode(channels: channels)), notes)
    }

    static func enginePassesThrough(_ engine: EngineChoice, features: Set<NativeFeature>) -> Bool {
        switch engine {
        case .mpv: false
        case .avPlayer: true
        case .native: features.contains(.passthrough)
        }
    }

    // MARK: Subtitles

    static func planSubtitles(_ facts: MediaFacts, engine: EngineChoice, features: Set<NativeFeature>,
                              preferences: PlaybackPreferences, choice: TrackSelection, audio: MediaStream? = nil) -> SubtitlePlan {
        let offered = facts.subtitleStreams.filter { SubtitlePolicy.isOffered($0, on: engine, features: features) }
        let selected: MediaStream? = switch choice.subtitle {
        case .off:
            nil
        case let .stream(id):
            offered.first { $0.id == id }
        case .automatic:
            automaticSubtitle(offered, preferences: preferences, audio: audio)
        }
        return SubtitlePlan(streamID: selected?.id, renderer: selected.map { SubtitlePolicy.renderer(for: $0, on: engine, features: features) },
                            offered: offered.map(\.id))
    }

    /// The subtitle `preferences.subtitleMode` turns on by itself.
    static func automaticSubtitle(_ offered: [MediaStream], preferences: PlaybackPreferences, audio: MediaStream?) -> MediaStream? {
        func tracks(in language: String?) -> [MediaStream] {
            guard let language else { return [] }
            return captionsOrdered(preferredFirst(offered.filter { Language.same($0.languageTag ?? $0.languageCode, language) }),
                                   prefersSDH: preferences.prefersSDH)
        }
        let wanted = tracks(in: preferences.subtitleLanguage)
        let audioLanguage = audio.flatMap { $0.languageTag ?? $0.languageCode }
        let forced = wanted.first(where: \.forced) ?? tracks(in: audioLanguage).first(where: \.forced)
        switch preferences.subtitleMode {
        case .off:
            return nil
        case .forcedOnly:
            return forced
        case .automatic:
            // Audio in the wanted language (or of unknown language): only the forced lines.
            guard let subtitleLanguage = preferences.subtitleLanguage, let audioLanguage,
                  !Language.same(audioLanguage, subtitleLanguage), Language.normalized(audioLanguage) != "und" else {
                return forced
            }
            return wanted.first { !$0.forced } ?? wanted.first
        case .always:
            return wanted.first { !$0.forced } ?? wanted.first
        }
    }

    /// SDH (dialogue plus sounds) first when the system prefers it, last when it doesn't; the
    /// order is otherwise kept (stable).
    static func captionsOrdered(_ streams: [MediaStream], prefersSDH: Bool) -> [MediaStream] {
        streams.filter { $0.isSDH == prefersSDH } + streams.filter { $0.isSDH != prefersSDH }
    }

    /// Within one language: Blu-ray PGS first, then text (SRT, ASS, WebVTT…), then DVD/DVB
    /// pictures, which are low resolution. File order otherwise.
    static func preferredFirst(_ streams: [MediaStream]) -> [MediaStream] {
        func rank(_ stream: MediaStream) -> Int {
            switch (stream.format ?? stream.codec)?.lowercased() {
            case "pgs", "hdmv_pgs_subtitle": 0
            case "dvd_subtitle", "vobsub", "dvb_subtitle", "dvbsub": 2
            default: 1
            }
        }
        return streams.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    // MARK: Display

    static func displayCriteria(video: VideoPlan?, stream: MediaStream?, environment: PlaybackEnvironment) -> DisplayCriteria? {
        guard environment.device.platform == .tvOS, let video else { return nil }
        let display = environment.display
        guard display.matchesDynamicRange || display.matchesFrameRate else { return nil }
        let frameRate = display.matchesFrameRate ? stream?.frameRate.flatMap { $0 > 0 ? $0 : nil } : nil
        let signal = display.matchesDynamicRange ? video.output : nil
        guard display.matchesFrameRate || signal != nil else { return nil }
        return DisplayCriteria(frameRate: frameRate, signal: signal, matchesFrameRate: display.matchesFrameRate)
    }
}
