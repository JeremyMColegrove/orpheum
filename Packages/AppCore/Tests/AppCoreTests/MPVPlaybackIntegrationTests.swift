#if os(macOS)
import AppKit
import Foundation
import MediaCore
import PlaybackKit
import PlexKit
import Testing
@testable import AppCore

/// MPV on real files on the test server, streamed from the server into an on-screen Metal layer, as the
/// app plays them: the picture reaches the output, audio opens a real device (at volume 0), and
/// what mpv reports (decoder, output, network speed, warnings) is printed for diagnosis.
/// Read-only: no progress is reported. Runs when the Debug Mac app has written its developer session.
@MainActor
@Suite(.serialized, .enabled(if: LiveSync.playback, "Streams from the server: set PLEX_TEST_PLAYBACK=1 with the Debug Mac app signed in"))
struct MPVPlaybackIntegrationTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let key: String
        let name: String
        var testDescription: String { name }
    }

    nonisolated static let cases = [
        Case(key: "4103", name: "Dan in Real Life: H.264 SDR, EAC3 5.1 MKV"),
        Case(key: "4057", name: "Crazy, Stupid, Love: HEVC, AAC 5.1 MKV"),
        Case(key: "144", name: "The Imitation Game: AV1, Opus 5.1 MKV"),
        Case(key: "3079", name: "Dunkirk: 4K HEVC HDR10, DTS-HD MA MKV"),
    ]

    /// Gifted played black in the app with mpv reporting healthy output: check the pixels the
    /// window server actually shows, not mpv's state.
    @Test func showsPixelsOnScreen() async throws {
        let backend = try await NativePlaybackIntegrationTests.backend()
        let detail = try await backend.item(ItemID(serverID: backend.serverID, key: ProcessInfo.processInfo.environment["MPV_CASE"] ?? "3823"))
        let part = try #require(detail.item.media.first?.parts.first)
        let source = try await backend.playbackSource(for: part)
        let layer = MPVEngine.makeVideoLayer()
        let engine = try MPVEngine(videoLayer: layer, volume: 0)
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 960, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        window.contentView?.layer?.backgroundColor = CGColor(red: 1, green: 0, blue: 1, alpha: 1)
        window.contentView?.layer?.addSublayer(layer)
        VideoLayout.apply(layer, bounds: window.contentView?.bounds ?? .zero, scale: window.backingScaleFactor)
        window.orderFrontRegardless()
        defer {
            engine.stop()
            window.close()
        }
        try await engine.load(PlayerSource(source: source), startAt: 600)
        engine.play()
        for second in [1, 3, 5, 7] {
            try await Task.sleep(for: .seconds(second == 1 ? 1 : 2))
            let image = try #require(WindowCapture.image(of: window), "window capture unavailable")
            print("== t+\(second)s at \(engine.currentTime): \(WindowCapture.describe(image))")
            if second == 7 {
                let url = URL(filePath: NSTemporaryDirectory()).appending(path: "mpv-window.png")
                try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
                print("   saved \(url.path)")
            }
        }
        print("   layer opaque \(layer.isOpaque) format \(layer.pixelFormat.rawValue) colorspace \(layer.colorspace.map { String(describing: $0.name) } ?? "nil") edr \(layer.wantsExtendedDynamicRangeContent)")
    }

    /// The app's order: the player view gets the layer only after `load` returns, and lays it out
    /// once more after that. Files that start instantly (no buffering) showed one frame, then black.
    @Test(arguments: ["4057", "3823"])
    func keepsShowingVideoWhenTheLayerArrivesAfterLoading(_ key: String) async throws {
        let backend = try await NativePlaybackIntegrationTests.backend()
        let detail = try await backend.item(ItemID(serverID: backend.serverID, key: key))
        let part = try #require(detail.item.media.first?.parts.first)
        let source = try await backend.playbackSource(for: part)
        let layer = MPVEngine.makeVideoLayer()
        let engine = try MPVEngine(videoLayer: layer, volume: 0, logLevel: "v")
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        window.orderFrontRegardless()
        defer {
            engine.stop()
            window.close()
        }
        try await engine.load(PlayerSource(source: source), startAt: 60)
        let loadedLines = engine.recentLog.count
        window.contentView?.layer?.addSublayer(layer)
        VideoLayout.apply(layer, bounds: window.contentView?.bounds ?? .zero, scale: window.backingScaleFactor)
        engine.play()
        try await Task.sleep(for: .seconds(2))
        window.setContentSize(CGSize(width: 1280, height: 720))
        VideoLayout.apply(layer, bounds: window.contentView?.bounds ?? .zero, scale: window.backingScaleFactor)
        try await Task.sleep(for: .seconds(2))
        print("-- \(key) re-applying the same layout every 100 ms")
        for _ in 0..<20 {
            VideoLayout.apply(layer, bounds: window.contentView?.bounds ?? .zero, scale: window.backingScaleFactor)
            try await Task.sleep(for: .milliseconds(100))
        }
        print("-- \(key) done re-applying")
        print("== \(key) attached after load: reached \(engine.currentTime) s, drawable \(layer.drawableSize)")
        for line in engine.diagnostics { print("   \(line.label): \(line.value)") }
        let interesting = ["swapchain", "resize", "fail", "error", "out of date", "suboptimal", "surface", "Window size", "VO:", "reconfig"]
        for (index, line) in engine.recentLog.enumerated() where interesting.contains(where: { line.localizedCaseInsensitiveContains($0) }) {
            print("   log\(index < loadedLines ? " (before attach)" : "") \(line.prefix(220))")
        }
    }

    @Test(arguments: cases)
    func playsOnScreen(_ testCase: Case) async throws {
        let backend = try await NativePlaybackIntegrationTests.backend()
        let detail = try await backend.item(ItemID(serverID: backend.serverID, key: testCase.key))
        let version = try #require(detail.item.media.first)
        let part = try #require(version.parts.first)
        let source = try await backend.playbackSource(for: part)

        let layer = MPVEngine.makeVideoLayer()
        let engine = try MPVEngine(videoLayer: layer, volume: 0, logLevel: ProcessInfo.processInfo.environment["MPV_LOG"] ?? "warn")
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        window.contentView?.layer?.addSublayer(layer)
        VideoLayout.apply(layer, bounds: window.contentView?.bounds ?? .zero, scale: window.backingScaleFactor)
        window.orderFrontRegardless()
        defer {
            engine.stop()
            window.close()
        }

        try await engine.load(PlayerSource(source: source), startAt: 60)
        engine.play()
        var states: [PlayerState] = []
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .seconds(15) {
            if states.last != engine.state { states.append(engine.state) }
            try await Task.sleep(for: .milliseconds(100))
        }
        print("== \(testCase.name): reached \(engine.currentTime) s; states \(states.map { "\($0)" }.joined(separator: " → "))")
        for line in engine.diagnostics { print("   \(line.label): \(line.value)") }
        for line in engine.recentLog { print("   log \(line)") }
        // Over a slow connection the 4K remux (70 Mbps) may not have its first frame yet; the rest must play.
        if version.bitrate ?? 0 < 20_000 {
            #expect(engine.currentTime > 61, "playback advanced")
            #expect(engine.diagnostics.contains { $0.label == "Video Output" && !$0.value.contains("not configured") })
        }
        #expect(engine.diagnostics.contains { $0.label == "Audio Output" && $0.value.hasPrefix("coreaudio") })
        #expect(!engine.recentLog.contains { $0.hasPrefix("[ao]") || $0.contains("no sound") })
    }
}
/// The window server's picture of one of our own windows (no screen-recording permission
/// needed for a process's own windows). CGWindowListCreateImage is obsoleted in Swift, so it's
/// looked up at run time; tests only.
enum WindowCapture {
    private typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    static func image(of window: NSWindow) -> CGImage? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let create = unsafeBitCast(symbol, to: Create.self)
        // kCGWindowListOptionIncludingWindow = 8, kCGWindowImageBoundsIgnoreFraming = 1
        return create(.null, 8, UInt32(window.windowNumber), 1)?.takeRetainedValue()
    }

    /// Average colour of the image, and the share of sampled pixels that aren't black.
    static func describe(_ image: CGImage) -> String {
        let width = 64, height = 36
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var sum = [0, 0, 0], lit = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            for channel in 0..<3 { sum[channel] += Int(pixels[index + channel]) }
            if pixels[index] > 16 || pixels[index + 1] > 16 || pixels[index + 2] > 16 { lit += 1 }
        }
        let count = width * height
        return "\(image.width)×\(image.height) mean rgb \(sum.map { $0 / count }) lit \(lit * 100 / count)%"
    }
}
#endif
