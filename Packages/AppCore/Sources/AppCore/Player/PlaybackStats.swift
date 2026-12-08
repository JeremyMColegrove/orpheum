import Foundation
import MediaCore
import PlaybackKit

/// The stats overlay: which engine, what the file is, and what the plan does with it.
enum PlaybackStats {
    @MainActor
    static func lines(session: PlaybackSession, version: MediaVersion, connection: ServerConnection.Kind?) -> [PlayerModel.StatsLine] {
        var lines: [PlayerModel.StatsLine] = []
        func add(_ label: String, _ value: String?) {
            if let value, !value.isEmpty { lines.append(.init(label: label, value: value)) }
        }
        let plan = session.plan
        add("Engine", session.engine.map(engineName))
        for failure in session.engineFailures {
            add("Fallback", "\(engineName(failure.engine)) couldn't open the file: \(failure.error)")
        }
        let source = if session.quality == session.downloadedQuality {
            "Downloaded copy (\(PlayerModel.qualityTitle(session.quality)))"
        } else if session.quality.isOriginal {
            "Direct Play"
        } else {
            "Converted by the server (\(PlayerModel.qualityTitle(session.quality)))"
        }
        add("Playback", source + (session.isAutoQuality ? " · Auto" : ""))
        if session.standbyPlayer != nil { add("Auto Quality", "preparing a switch") }
        add("Last Switch", session.lastQualityHandover)
        add("Connection", connection.map { kind -> String in
            switch kind {
            case .local: "Local"
            case .remote: "Remote"
            case .relay: "Relay"
            }
        })
        add("Container", (session.part?.container ?? version.container)?.uppercased())

        let video = session.part?.streams.first { $0.kind == .video && $0.id == plan?.video?.streamID }
            ?? session.part?.streams.first { $0.kind == .video }
        let size = [video?.width ?? version.width, video?.height ?? version.height].compactMap(\.self)
        add("Video", [
            ItemText.videoCodec(video?.codec ?? version.videoCodec),
            video?.profile ?? version.videoProfile,
            video?.codecTag,
            size.count == 2 ? "\(size[0])×\(size[1])" : nil,
            video?.frameRate.map { String(format: "%.3g fps", $0) },
            video?.bitDepth.map { "\($0)-bit" },
        ].compactMap(\.self).joined(separator: " · "))
        add("Dynamic Range", ItemText.dynamicRange(video?.dynamicRange ?? version.dynamicRange) ?? "SDR")
        if let videoPlan = plan?.video {
            add("Dolby Vision", dolbyVision(videoPlan.dolbyVision))
            add("Output", videoPlan.output.displayName + (videoPlan.toneMapping.map { $0 == .mpv ? " (tone-mapped by MPV)" : " (tone-mapped by the system)" } ?? ""))
        }

        if let audio = session.selectedAudio {
            add("Audio", [ItemText.trackTitle(audio), audio.bitrate.map { "\($0) kbps" }].compactMap(\.self).joined(separator: " · "))
        }
        if let mode = plan?.audio?.mode {
            switch mode {
            case let .passthrough(format):
                add("Audio Output", "\(format == .eac3 ? "Dolby Digital Plus" : "Dolby Digital") to the system (passthrough where the output takes it)")
            case let .decode(channels):
                add("Audio Output", "Decoded to PCM, \(ItemText.channels(channels) ?? "\(channels) channels")")
            }
        }
        // What the system made of it (Apple TV, iPhone): Dolby Atmos, Dolby Audio, multichannel PCM…
        add("System Audio", AudioRouteProbe.renderingModeName)
        add("Subtitles", session.selectedSubtitle.map(ItemText.trackTitle) ?? "Off")
        if session.selectedSubtitle != nil, let renderer = plan?.subtitles.renderer {
            let name = switch renderer {
            case .overlayText: "Orpheum (text)"
            case .libass: "libass"
            case .overlayBitmap: "Orpheum (bitmap)"
            case .engine: "MPV"
            }
            add("Subtitle Renderer", name)
        }
        add("Bitrate", version.bitrate.map { String(format: "%.1f Mbps", Double($0) / 1000) })
        for line in session.player?.diagnostics ?? [] { add(line.label, line.value) }
        add("File Size", session.part?.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) })
        for (index, note) in (plan?.notes ?? []).enumerated() {
            lines.append(.init(label: index == 0 ? "Notes" : "Note \(index + 1)", value: note.message))
        }
        return lines
    }

    static func engineName(_ engine: EngineChoice) -> String {
        switch engine {
        case .native: "Native (FFmpeg + Apple renderers)"
        case .avPlayer: "AVPlayer"
        case .mpv: "MPV"
        }
    }

    static func dolbyVision(_ handling: DolbyVisionHandling) -> String? {
        switch handling {
        case .none: nil
        case let .native(profile): "Profile \(profile), system decoder"
        case .convertToProfile8: "Profile 7 converted to 8.1"
        case .baseLayer: "Base layer only"
        case .mpvToneMapped: "Applied and tone-mapped by MPV"
        }
    }
}
