import Foundation
import MediaCore
import Testing
@testable import PlaybackKit

/// Milestone 0 guarantee: libmpv (via MPVKit) links on this platform and plays every fixture to the end.
@Suite("MPVKit smoke test", .serialized)
struct MPVSmokeTests {
    struct Case: CustomTestStringConvertible, Sendable {
        let file: String
        let video: String
        let audio: [String]
        var subtitles: [String] = []
        var chapters = 0
        var testDescription: String { file }
    }

    static let cases: [Case] = [
        Case(file: "h264_aac.mp4", video: "h264", audio: ["aac"]),
        Case(file: "hevc_hvc1.mp4", video: "hevc", audio: ["aac"]),
        Case(file: "hevc_hdr10.mkv", video: "hevc", audio: ["aac"]),
        Case(file: "av1.mkv", video: "av1", audio: ["aac"]),
        Case(file: "audio_ac3.mkv", video: "h264", audio: ["ac3"]),
        Case(file: "audio_eac3.mkv", video: "h264", audio: ["eac3"]),
        Case(file: "audio_dts.mkv", video: "h264", audio: ["dts"]),
        Case(file: "audio_truehd.mkv", video: "h264", audio: ["truehd"]),
        Case(file: "audio_flac.mkv", video: "h264", audio: ["flac"]),
        Case(file: "subs_ass.mkv", video: "h264", audio: ["aac"], subtitles: ["ass"]),
        Case(file: "subs_pgs.mkv", video: "h264", audio: ["aac"], subtitles: ["hdmv_pgs_subtitle"]),
        Case(file: "multi_track.mkv", video: "h264", audio: ["aac", "ac3"], subtitles: ["ass", "subrip"]),
        Case(file: "sidecar.mp4", video: "h264", audio: ["aac"]),
        Case(file: "chapters.mp4", video: "h264", audio: ["aac"], chapters: 3),
        Case(file: "chapters.mkv", video: "h264", audio: ["aac"], chapters: 3),
    ]

    @Test("plays to the end", arguments: cases)
    func playsToEnd(_ fixture: Case) throws {
        try #require(
            Fixtures.exists(fixture.file),
            "Missing \(fixture.file). Run scripts/make-fixtures.sh first."
        )
        let result = try MPVProbe.play(Fixtures.media(fixture.file))

        #expect(result.outcome == .finished)
        #expect(result.furthestTime >= 1.0, "never reached 1 s (furthest: \(result.furthestTime))")
        #expect(abs((result.duration ?? 0) - 2.0) < 0.2)
        #expect(result.tracks.filter { $0.type == "video" }.map(\.codec) == [fixture.video])
        #expect(result.tracks.filter { $0.type == "audio" }.map(\.codec) == fixture.audio)
        #expect(result.tracks.filter { $0.type == "sub" }.map(\.codec) == fixture.subtitles)
        #expect(result.chapterCount == fixture.chapters)
    }

    @Test func missingFileFails() throws {
        let result = try MPVProbe.play(Fixtures.media("does-not-exist.mkv"), timeout: 5)
        #expect(result.outcome != .finished)
    }
}

@Suite struct MPVLogRedactionTests {
    @Test func dropsQueryStringsFromLoggedURLs() {
        let line = "Failed to open https://example.test:443/library/streams/1?Token=secret&x=1. Retrying"
        #expect(MPVEngine.redactingQueries(line) == "Failed to open https://example.test:443/library/streams/1?… Retrying")
        #expect(MPVEngine.redactingQueries("no urls here") == "no urls here")
    }
}

/// Engines freed while mpv is busy sending events (closing the player, the next title). Teardown
/// must be clean. (It did not reproduce an EXC_BAD_ACCESS in `drainEvents`, even under
/// Address Sanitizer, before the wakeup-bridge fix.)
@MainActor
@Suite struct MPVEngineLifetimeTests {
    @Test func freeingEnginesWithWakeupsQueuedIsSafe() async throws {
        for _ in 0..<25 {
            weak var freed: MPVEngine?
            do {
                // Verbose logging: a steady stream of events, so wakeups are always in flight.
                let engine = try MPVEngine(muted: true, logLevel: "v")
                freed = engine
                try await engine.load(PlayerSource(url: Fixtures.media("multi_track.mkv")), startAt: 0)
                engine.play()
                try await Task.sleep(for: .milliseconds(30))
            }
            #expect(freed == nil, "the engine was freed")
            // Let the wakeups queued for the freed engine run.
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Every subtitle style maps to properties this libmpv accepts.
@MainActor
@Suite struct MPVSubtitleStyleTests {
    @Test func everyStyleIsAccepted() throws {
        let engine = try MPVEngine(muted: true)
        for size in SubtitleStyle.Size.allCases {
            for edge in SubtitleStyle.Edge.allCases {
                for background in SubtitleStyle.Background.allCases {
                    let style = SubtitleStyle(size: size, color: .yellow, edge: edge, background: background)
                    #expect(engine.applySubtitleStyle(style).isEmpty, "\(style)")
                }
            }
        }
    }
}
