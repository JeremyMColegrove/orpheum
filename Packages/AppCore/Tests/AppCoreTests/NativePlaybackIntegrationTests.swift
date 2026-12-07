#if os(macOS)
import AppKit
import CoreImage
import CoreVideo
import Foundation
import MediaCore
import PlaybackKit
import PlexKit
import Testing
@testable import AppCore

/// The native engine on real Dolby Vision files on the test server, streamed from the server: the
/// provisional plan, FFmpeg over HTTPS, the hand-built Dolby Vision format description, and an
/// hvcC rebuilt from in-band parameter sets (Blocks). Read-only (range requests on the file; no progress is reported, so nothing
/// reaches the server's history). Opt-in (`PLEX_TEST_PLAYBACK=1`); `ServerClipTests` covers the same
/// files offline.
@MainActor
@Suite(.serialized, .enabled(if: LiveSync.playback, "Streams from the server: set PLEX_TEST_PLAYBACK=1 with the Debug Mac app signed in"))
struct NativePlaybackIntegrationTests {
    /// Mac with an HDR display, the native engine as built.
    nonisolated static let environment = PlaybackEnvironment(
        device: DeviceCapabilities(platform: .macOS, engines: [.native, .avPlayer, .mpv], decodesAV1: true),
        display: DisplayCapabilities(signals: [.sdr, .hlg, .hdr10, .dolbyVision]),
        audio: AudioRoute(maxPCMChannels: 2))

    static func backend() async throws -> any MediaServerBackend {
        let session = try #require(LiveSync.session)
        let client = ClientIdentity.make(clientIdentifier: session.clientIdentifier, deviceName: "Orpheum Integration Tests", version: "0.1.0-tests")
        let provider = PlexAccountProvider(client: client)
        let account = AccountSession(account: Account(backend: .plex, id: "tests", username: session.username), token: session.token)
        let server = try #require(try await provider.servers(for: account).first, "account has no servers")
        return try await provider.connect(to: server, session: account)
    }

    struct Case: Sendable, CustomTestStringConvertible {
        let key: String
        let name: String
        let dolbyVision: DolbyVisionHandling
        let usesDolbyVisionDecoder: Bool
        /// EAC3 (Atmos) handed to the system compressed; TrueHD decoded.
        let compressedAudio: Bool
        var preferences = PlaybackPreferences()
        var testDescription: String { name }
    }

    nonisolated static let cases = [
        Case(key: "3343", name: "Blocks: DV P5 MKV (parameter sets only in-band)", dolbyVision: .native(profile: 5), usesDolbyVisionDecoder: true, compressedAudio: true),
        Case(key: "3064", name: "GOAT: DV P8.1 MP4 (hev1)", dolbyVision: .native(profile: 8), usesDolbyVisionDecoder: true, compressedAudio: true),
        Case(key: "3342", name: "Art: DV P7 FEL MKV, converted to 8.1", dolbyVision: .convertToProfile8, usesDolbyVisionDecoder: true, compressedAudio: false),
        Case(key: "3344", name: "Chameleon: DV P7 MKV (TrueHD 7.1), converted to 8.1", dolbyVision: .convertToProfile8, usesDolbyVisionDecoder: true, compressedAudio: false),
        Case(key: "3342", name: "Art: DV P7 MKV, base layer (the hidden setting)", dolbyVision: .baseLayer, usesDolbyVisionDecoder: false, compressedAudio: false,
             preferences: PlaybackPreferences(profile7: .baseLayer)),
    ]

    @Test(arguments: cases)
    func playsTheServersDolbyVisionFile(_ testCase: Case) async throws {
        let backend = try await Self.backend()
        let detail = try await backend.item(ItemID(serverID: backend.serverID, key: testCase.key))
        let version = try #require(detail.item.media.first)
        let part = try #require(version.parts.first)
        let plan = PlaybackPlanner.plan(MediaFacts(version: version, part: part), environment: Self.environment, preferences: testCase.preferences)
        #expect(plan.engine == .native)
        #expect(plan.video?.dolbyVision == testCase.dolbyVision)

        let source = try await backend.playbackSource(for: part)
        let engine = NativeEngine(muted: true)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        engine.displayLayer.frame = window.contentView?.bounds ?? .zero
        window.contentView?.layer?.addSublayer(engine.displayLayer)
        window.orderFrontRegardless()
        defer {
            engine.stop()
            window.close()
        }

        let clock = ContinuousClock()
        let opening = try await clock.measure {
            try await engine.load(PlayerSource(source: source, plan: plan), startAt: 10)
        }
        #expect(engine.openInfo?.isDolbyVision == testCase.usesDolbyVisionDecoder)
        #expect(engine.openInfo?.convertsProfile7 == (testCase.dolbyVision == .convertToProfile8))
        #expect(engine.audioIsCompressed == testCase.compressedAudio)
        #expect(abs(engine.currentTime - 10) < 0.15)
        engine.play()
        try await waitUntil("plays two seconds from the server", timeout: 20) { engine.currentTime >= 12 }
        #expect(engine.state == .playing)
        let renderer = engine.displayLayer.sampleBufferRenderer
        #expect(renderer.status != .failed, "\(renderer.error.map { "\($0)" } ?? "")")
        let frame = try #require(renderer.displayedPixelBuffer(), "no frame displayed")
        let attachments = CVBufferCopyAttachments(frame, .shouldPropagate) as? [String: Any] ?? [:]
        if testCase.usesDolbyVisionDecoder {
            #expect(attachments["DolbyVisionRPUData"] != nil, "frames carry Dolby Vision metadata")
        }
        #expect(!engine.diagnostics.contains { $0.label == "RPUs dropped" }, "every RPU converted")
        if let folder = ProcessInfo.processInfo.environment["NATIVE_SNAPSHOT_DIR"] {
            Self.savePNG(frame, to: URL(fileURLWithPath: folder).appendingPathComponent("\(testCase.key)-\(testCase.dolbyVision).png"))
        }
        print("\(testCase.name): opened and prerolled at 10 s in \(opening); frame \(CVPixelBufferGetWidth(frame))×\(CVPixelBufferGetHeight(frame)), DV metadata: \(attachments["DolbyVisionRPUData"] != nil), audio compressed: \(engine.audioIsCompressed)")
    }
}

extension NativePlaybackIntegrationTests {
    /// The displayed frame (already mapped for the screen) as a PNG, for looking at the picture:
    /// `NATIVE_SNAPSHOT_DIR=<folder>`.
    static func savePNG(_ frame: CVPixelBuffer, to url: URL) {
        let image = CIImage(cvPixelBuffer: frame)
        let context = CIContext()
        let scaled = image.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
        try? context.writePNGRepresentation(of: scaled, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }
}

@MainActor
func waitUntil(_ what: String, timeout: TimeInterval, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else {
            Issue.record("Timed out waiting for: \(what)")
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(50))
    }
}
#endif

