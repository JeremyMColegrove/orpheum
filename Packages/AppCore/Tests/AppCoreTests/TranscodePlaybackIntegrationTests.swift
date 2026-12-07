#if os(macOS)
import Foundation
import MediaCore
import PlaybackKit
import Testing
@testable import AppCore

/// The app's quality switch on the test server: `PlaybackSession` asks Plex for a conversion and
/// AVPlayer plays and seeks in it, then back to the original. Starts and stops a conversion on the
/// server; progress reports are dropped, so no watch history.
@MainActor
@Suite(.serialized, .enabled(if: LiveSync.session != nil && ProcessInfo.processInfo.environment["PLEX_TEST_TRANSCODE"] == "1",
                             "Set PLEX_TEST_TRANSCODE=1 with the Debug Mac app signed in"))
struct TranscodePlaybackIntegrationTests {
    func waitUntil(_ what: String, timeout: TimeInterval = 30, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { Issue.record("timed out waiting for \(what)"); return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func makeSession(_ backend: any MediaServerBackend) -> PlaybackSession {
        PlaybackSession(backend: backend, environment: NativePlaybackIntegrationTests.environment) { engine in
            switch engine {
            case .avPlayer:
                let engine = AVPlayerEngine()
                engine.player.isMuted = true
                return engine
            case .mpv: return try MPVEngine(muted: true)
            case .native: return NativeEngine(muted: true)
            }
        }
    }

    /// Auto on a slow connection: the title opens straight on a conversion at the resume point.
    @Test func startsStraightOnAConversion() async throws {
        let backend = MPVSwiftUIHostingTests.ReadOnlyBackend(try await NativePlaybackIntegrationTests.backend())
        let session = makeSession(backend)
        let key = ProcessInfo.processInfo.environment["PLEX_TEST_ITEM"] ?? "4100"
        let detail = try await backend.item(ItemID(serverID: backend.serverID, key: key))
        let opened = Date()
        try await session.start(detail, startAt: 900, preferences: .init(autoQuality: true,
                                startQuality: StreamQuality(maxBitrate: 2_000, maxHeight: 720)))
        print("TRANSCODE start opened in \(String(format: "%.1f", Date().timeIntervalSince(opened))) s")
        #expect(session.engine == .avPlayer)
        #expect(session.quality.maxBitrate == 2_000)
        try await waitUntil("playing from 900 s") { session.currentTime > 901 }
        #expect(session.currentTime < 920)
        await session.stop()
    }

    @Test func switchesToAConversionAndBack() async throws {
        let backend = MPVSwiftUIHostingTests.ReadOnlyBackend(try await NativePlaybackIntegrationTests.backend())
        let session = PlaybackSession(backend: backend, environment: NativePlaybackIntegrationTests.environment) { engine in
            switch engine {
            case .avPlayer:
                let engine = AVPlayerEngine()
                engine.player.isMuted = true
                return engine
            case .mpv: return try MPVEngine(muted: true)
            case .native: return NativeEngine(muted: true)
            }
        }
        let key = ProcessInfo.processInfo.environment["PLEX_TEST_ITEM"] ?? "4100"
        let detail = try await backend.item(ItemID(serverID: backend.serverID, key: key))
        try await session.start(detail, startAt: 60)
        try await waitUntil("the original plays") { session.currentTime > 61 }

        let opened = Date()
        try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        let openSeconds = Date().timeIntervalSince(opened)
        print("TRANSCODE opened in \(String(format: "%.1f", openSeconds)) s")
        #expect(session.engine == .avPlayer)
        #expect(session.quality.maxBitrate == 4_000)
        let switchedAt = session.currentTime
        #expect(abs(switchedAt - 61) < 5, "resumed where the original was (\(switchedAt))")
        try await waitUntil("the conversion plays") { session.currentTime > switchedAt + 2 }

        await session.seek(to: 600)
        try await waitUntil("playing after the seek", timeout: 40) { session.currentTime > 601 }
        #expect(session.currentTime < 640, "time stays file time after a seek (\(session.currentTime))")

        try await session.selectQuality(.original)
        #expect(session.quality == .original)
        try await waitUntil("the original plays again") { session.currentTime > 603 }
        await session.stop()
    }
}
#endif
