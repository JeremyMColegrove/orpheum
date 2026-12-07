#if os(macOS)
import CoreVideo
import Foundation
import Testing
@testable import PlaybackKit

/// The native engine on half-second clips cut from real Dolby Vision files on the test server (what the
/// generated fixtures can't make): profile 5 with parameter sets only in-band, 8.1 in an hev1
/// MP4, profile 7 FEL converted to 8.1 or played as its base layer, TrueHD 7.1, and a demo with
/// five audio tracks. Offline, muted, in an offscreen window.
///
/// The clips are git-ignored; make them once with
/// `RECORD_CLIPS=1 swift test --filter ServerClipRecorder` in Packages/AppCore. Skipped without them.
@MainActor
@Suite("Server clips", .serialized, .enabled(if: ServerClips.available, "No clips in Fixtures/clips"))
struct ServerClipTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let file: String
        let dolbyVision: DolbyVisionHandling
        let usesDolbyVisionDecoder: Bool
        /// EAC3 (Atmos) handed to the system compressed; TrueHD decoded.
        let compressedAudio: Bool
        var testDescription: String { "\(file) (\(dolbyVision))" }
    }

    nonisolated static let cases = [
        Case(file: "dv-p5-inband-parameter-sets.mkv", dolbyVision: .native(profile: 5), usesDolbyVisionDecoder: true, compressedAudio: true),
        Case(file: "dv-p8-hev1.mp4", dolbyVision: .native(profile: 8), usesDolbyVisionDecoder: true, compressedAudio: true),
        Case(file: "dv-p7-fel.mkv", dolbyVision: .convertToProfile8, usesDolbyVisionDecoder: true, compressedAudio: false),
        Case(file: "dv-p7-truehd-7_1.mkv", dolbyVision: .convertToProfile8, usesDolbyVisionDecoder: true, compressedAudio: false),
        Case(file: "dv-p7-fel.mkv", dolbyVision: .baseLayer, usesDolbyVisionDecoder: false, compressedAudio: false),
    ]

    /// What the planner chooses on a Mac with an HDR display (PlaybackPlannerTests check that choice).
    static func plan(_ dolbyVision: DolbyVisionHandling) -> PlaybackPlan {
        PlaybackPlan(engine: .native,
                     video: VideoPlan(streamID: "1", dolbyVision: dolbyVision, output: dolbyVision == .baseLayer ? .hdr10 : .dolbyVision),
                     compressedAudio: [.ac3, .eac3])
    }

    @Test(arguments: cases)
    func playsDolbyVision(_ testCase: Case) async throws {
        let engine = NativeEngine(muted: true)
        let window = OffscreenWindow.hosting(engine.displayLayer, size: CGSize(width: 480, height: 270))
        defer {
            engine.stop()
            window.close()
        }
        try await engine.load(PlayerSource(url: ServerClips.url(testCase.file), plan: Self.plan(testCase.dolbyVision)), startAt: 0)
        #expect(engine.openInfo?.isDolbyVision == testCase.usesDolbyVisionDecoder)
        #expect(engine.openInfo?.convertsProfile7 == (testCase.dolbyVision == .convertToProfile8))
        #expect(engine.audioIsCompressed == testCase.compressedAudio)

        engine.play()
        let renderer = engine.displayLayer.sampleBufferRenderer
        try await waitUntil("a frame is shown", timeout: 10) { renderer.displayedPixelBuffer() != nil }
        try await waitUntil("plays on", timeout: 10) { engine.currentTime >= 0.1 || engine.state == .ended }
        #expect(renderer.status != .failed, "\(renderer.error.map { "\($0)" } ?? "")")
        let frame = try #require(renderer.displayedPixelBuffer())
        if testCase.usesDolbyVisionDecoder {
            let attachments = CVBufferCopyAttachments(frame, .shouldPropagate) as? [String: Any] ?? [:]
            #expect(attachments["DolbyVisionRPUData"] != nil, "frames carry Dolby Vision metadata")
        }
        #expect(!engine.diagnostics.contains { $0.label == "RPUs dropped" }, "every RPU converted")
    }

    /// Every audio track of a Dolby demo (TrueHD 7.1 Atmos, EAC3, AC3 5.1 ×3) plays: switching to
    /// each one, the audio renderer keeps going.
    @Test func everyAudioTrackPlays() async throws {
        let engine = NativeEngine(muted: true)
        let window = OffscreenWindow.hosting(engine.displayLayer, size: CGSize(width: 480, height: 270))
        defer {
            engine.stop()
            window.close()
        }
        try await engine.load(PlayerSource(url: ServerClips.url("multi-audio-atmos.mkv"), plan: Self.plan(.convertToProfile8)), startAt: 0)
        let tracks = engine.availableAudioTracks
        #expect(tracks.count == 5)
        for track in tracks {
            await engine.seek(to: 0)
            engine.selectAudioTrack(track.id)
            engine.play()
            try await waitUntil("plays on \(track.id.rawValue) (\(track.codec ?? "?"))", timeout: 10) {
                engine.currentTime >= 0.2 || engine.state == .ended
            }
            engine.pause()
            #expect(engine.audioRenderer.status != .failed, "\(track.id.rawValue): \(engine.audioRenderer.error.map { "\($0)" } ?? "")")
        }
    }
}

enum ServerClips {
    static let directory = Fixtures.mediaDirectory.deletingLastPathComponent().appendingPathComponent("clips", isDirectory: true)
    static func url(_ name: String) -> URL { directory.appendingPathComponent(name) }
    static var available: Bool {
        ["dv-p5-inband-parameter-sets.mkv", "dv-p8-hev1.mp4", "dv-p7-fel.mkv", "dv-p7-truehd-7_1.mkv", "multi-audio-atmos.mkv"]
            .allSatisfy { FileManager.default.fileExists(atPath: url($0).path) }
    }
}
#endif
