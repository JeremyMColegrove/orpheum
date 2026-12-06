import Foundation
import Testing
@testable import PlaybackKit

/// The behaviour every `PlayerAdapter` must have, run against both engines on the fixture clips
/// (2 s each, real time, no sound, no video output).
@MainActor
@Suite("Player contract", .serialized)
struct PlayerContractTests {
    /// Which fixtures each engine plays. AVPlayer can't open MKV, so it gets the MP4 equivalents.
    struct Engine: CustomTestStringConvertible, Sendable {
        let choice: EngineChoice
        let basic: String
        let multiTrack: String
        /// Text of the two embedded subtitle tracks in `multiTrack`.
        let subtitleTexts: [String]
        var testDescription: String { choice.rawValue }

        @MainActor func make() throws -> any PlayerAdapter {
            switch choice {
            case .avPlayer: AVPlayerEngine(muted: true)
            case .mpv: try MPVEngine(muted: true)
            case .native: NativeEngine(muted: true)
            }
        }
    }

    nonisolated static let engines = [
        Engine(choice: .avPlayer, basic: "h264_aac.mp4", multiTrack: "multi_track.mp4",
               subtitleTexts: ["Sidecar SRT subtitle", "Sous-titre SRT"]),
        Engine(choice: .mpv, basic: "audio_flac.mkv", multiTrack: "multi_track.mkv",
               subtitleTexts: ["Styled ASS subtitle", "Sous-titre SRT"]),
        // The ASS track is drawn by libass: a picture, not text (empty string: any picture).
        Engine(choice: .native, basic: "audio_flac.mkv", multiTrack: "multi_track.mkv",
               subtitleTexts: ["", "Sous-titre SRT"]),
    ]

    nonisolated static let srt = SidecarSubtitle(id: "srt", url: Fixtures.media("sidecar.en.srt"), format: "srt", language: "en", title: "English")
    nonisolated static let ass = SidecarSubtitle(id: "ass", url: Fixtures.media("sidecar.en.ass"), format: "ass", language: "en", title: "English (ASS)")

    func loaded(_ engine: Engine, _ file: String, sidecars: [SidecarSubtitle] = [], startAt: TimeInterval = 0) async throws -> any PlayerAdapter {
        try #require(Fixtures.exists(file), "Missing \(file). Run scripts/make-fixtures.sh first.")
        let player = try engine.make()
        try await player.load(PlayerSource(url: Fixtures.media(file), sidecarSubtitles: sidecars), startAt: startAt)
        return player
    }

    @Test(arguments: engines)
    func loadsPausedAndPlaysPastOneSecond(_ engine: Engine) async throws {
        let player = try await loaded(engine, engine.basic)
        #expect(player.state == .paused)
        #expect(abs((player.duration ?? 0) - 2) < 0.2)
        player.play()
        try await waitUntil("playing past 1 s") { player.currentTime >= 1 }
        #expect(player.state == .playing)
    }

    /// The file's own chapter names: the server lists chapters without them.
    @Test(arguments: engines)
    func readsTheFilesChapterNames(_ engine: Engine) async throws {
        let player = try await loaded(engine, engine.choice == .avPlayer ? "chapters.mp4" : "chapters.mkv")
        #expect(player.chapters.map(\.title) == ["Opening", "Middle", "Ending"])
        #expect(player.chapters.map(\.start).enumerated().allSatisfy { abs($1 - [0, 0.7, 1.4][$0]) < 0.05 })
    }

    @Test(arguments: engines)
    func startsAtTheResumePosition(_ engine: Engine) async throws {
        let player = try await loaded(engine, engine.basic, startAt: 1.2)
        #expect(abs(player.currentTime - 1.2) < 0.15)
    }

    @Test(arguments: engines)
    func seeks(_ engine: Engine) async throws {
        let player = try await loaded(engine, engine.basic)
        await player.seek(to: 1.5)
        #expect(abs(player.currentTime - 1.5) < 0.15)
        await player.seek(to: 0.25)
        #expect(abs(player.currentTime - 0.25) < 0.15)
    }

    @Test(arguments: engines)
    func pausesAndResumes(_ engine: Engine) async throws {
        let player = try await loaded(engine, engine.basic)
        player.play()
        try await waitUntil("playing") { player.currentTime >= 0.4 }
        player.pause()
        try await waitUntil("paused") { player.state == .paused }
        let pausedAt = player.currentTime
        try await Task.sleep(for: .milliseconds(300))
        #expect(abs(player.currentTime - pausedAt) < 0.05, "time moved while paused")
        player.play()
        try await waitUntil("resumed") { player.currentTime > pausedAt + 0.2 }
    }

    @Test(arguments: engines)
    func switchesAudio(_ engine: Engine) async throws {
        let player = try await loaded(engine, engine.multiTrack)
        let tracks = player.availableAudioTracks
        try #require(tracks.count == 2)
        player.selectAudioTrack(tracks[1].id)
        try await waitUntil("second audio track selected") { player.selectedAudioTrack == tracks[1].id }
        player.selectAudioTrack(tracks[0].id)
        try await waitUntil("first audio track selected") { player.selectedAudioTrack == tracks[0].id }
        player.play()
        try await waitUntil("still plays") { player.currentTime >= 0.5 }
    }

    @Test(arguments: engines)
    func switchesAndTurnsOffSubtitles(_ engine: Engine) async throws {
        let player = try await loaded(engine, engine.multiTrack)
        let tracks = player.availableSubtitleTracks
        try #require(tracks.count == 2)
        #expect(player.selectedSubtitleTrack == nil, "subtitles start off")

        try await player.selectSubtitleTrack(tracks[0].id)
        player.play()
        try await waitUntil("first subtitle shown") { Self.shows(engine.subtitleTexts[0], player.currentSubtitle) }
        #expect(player.selectedSubtitleTrack == tracks[0].id)

        try await player.selectSubtitleTrack(tracks[1].id)
        try await waitUntil("second subtitle shown") { Self.shows(engine.subtitleTexts[1], player.currentSubtitle) }

        try await player.selectSubtitleTrack(nil)
        try await waitUntil("subtitles off") { player.currentSubtitle == nil }
        #expect(player.selectedSubtitleTrack == nil)
    }

    /// `text` in the subtitle; an empty `text`: a subtitle picture.
    static func shows(_ text: String, _ subtitle: SubtitleText?) -> Bool {
        guard let subtitle else { return false }
        return text.isEmpty ? !subtitle.images.isEmpty : subtitle.plain.contains(text)
    }

    /// The sidecar cue runs 0.2–1.8 s. With a +1 s offset it shows 1.2–2.8 s.
    @Test(arguments: engines)
    func appliesASubtitleOffset(_ engine: Engine) async throws {
        let player = try await loaded(engine, "sidecar.mp4", sidecars: [Self.srt])
        let sidecar = try #require(player.availableSubtitleTracks.first { $0.isExternal })
        try await player.selectSubtitleTrack(sidecar.id)
        await player.seek(to: 0.5)
        try await waitUntil("cue shown at 0.5 s") { player.currentSubtitle?.plain == "Sidecar SRT subtitle" }

        player.setSubtitleOffset(1)
        #expect(player.subtitleOffset == 1)
        await player.seek(to: 0.6)
        try await waitUntil("hidden at 0.6 s with +1 s") { player.currentSubtitle == nil }
        await player.seek(to: 1.5)
        try await waitUntil("shown at 1.5 s with +1 s") { player.currentSubtitle?.plain == "Sidecar SRT subtitle" }
    }

    @Test(arguments: engines)
    func finishes(_ engine: Engine) async throws {
        let player = try await loaded(engine, engine.basic, startAt: 1.4)
        player.play()
        try await waitUntil("ended", timeout: 5) { player.state == .ended }
        // Play again from the end restarts.
        player.play()
        try await waitUntil("restarted") { player.state == .playing && player.currentTime < 1.5 }
    }

    @Test(arguments: engines)
    func missingFileIsATypedErrorAndThePlayerRecovers(_ engine: Engine) async throws {
        let player = try engine.make()
        await #expect {
            try await player.load(PlayerSource(url: Fixtures.media("does-not-exist.mp4")), startAt: 0)
        } throws: { error in
            if case .cannotOpen = error as? PlaybackError { return true }
            return false
        }
        if case .failed(.cannotOpen) = player.state {} else { Issue.record("state is \(player.state)") }

        try await player.load(PlayerSource(url: Fixtures.media(engine.basic)), startAt: 0)
        #expect(player.state == .paused)
        player.play()
        try await waitUntil("plays after recovering") { player.currentTime >= 0.5 }
    }

    /// AVPlayer files never offer subtitles that would need MPV.
    @Test func avPlayerOffersOnlySubtitlesTheAppDraws() async throws {
        let avPlayer = try await loaded(Self.engines[0], "sidecar.mp4", sidecars: [Self.srt, Self.ass])
        #expect(avPlayer.availableSubtitleTracks.map(\.id) == [Self.srt.trackID])
        #expect(!avPlayer.drawsSubtitles)

        let mpv = try await loaded(Self.engines[1], "sidecar.mp4", sidecars: [Self.srt, Self.ass])
        #expect(Set(mpv.availableSubtitleTracks.map(\.id)) == [Self.srt.trackID, Self.ass.trackID])
        #expect(mpv.drawsSubtitles)
    }

    @Test func mpvAppliesAudioDelay() async throws {
        let player = try await loaded(Self.engines[1], "multi_track.mkv")
        #expect(player.supportsAudioDelay)
        player.setAudioDelay(0.25)
        player.play()
        try await waitUntil("plays with an audio delay") { player.currentTime >= 0.5 }
    }
}

/// Polls `condition` on the main actor until it holds or `timeout` passes.
@MainActor
func waitUntil(_ what: String, timeout: TimeInterval = 4, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else {
            Issue.record("Timed out waiting for: \(what)")
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}
