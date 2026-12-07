#if os(macOS)
import Foundation
import MediaCore
import PlexKit
import Testing
@testable import AppCore

/// Cuts half a second from each of real files on the test server on the server, stream-copied (no
/// re-encode, so Dolby Vision RPUs, enhancement layers and in-band parameter sets survive), into
/// `Fixtures/clips/` (git-ignored). PlaybackKit's `ServerClipTests` play them offline, offscreen.
///
/// Never runs as part of the suite: `RECORD_CLIPS=1 swift test --filter ServerClipRecorder`
/// with the Debug Mac app signed in. Read-only on the server (range requests; nothing reported).
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RECORD_CLIPS"] == "1" && LiveSync.session != nil,
                             "Set RECORD_CLIPS=1 with the Debug Mac app signed in"))
struct ServerClipRecorder {
    struct Clip: Sendable, CustomTestStringConvertible {
        /// The item's key, or nil to find it by `title`.
        let key: String?
        var title: String = ""
        let file: String
        let start: Double
        /// Keep every audio track (for track switching), not just the first.
        var allAudio = false
        var testDescription: String { file }
    }

    static let clips = [
        Clip(key: "3343", file: "dv-p5-inband-parameter-sets.mkv", start: 10),
        Clip(key: "3064", file: "dv-p8-hev1.mp4", start: 10),
        Clip(key: "3342", file: "dv-p7-fel.mkv", start: 10),
        Clip(key: "3344", file: "dv-p7-truehd-7_1.mkv", start: 10),
        Clip(key: nil, title: "Leviathan", file: "multi-audio-atmos.mkv", start: 5, allAudio: true),
    ]

    /// Seconds kept per clip: 4K Dolby Vision demos run 50–100 Mbps, so this is 3–6 MB each.
    static let duration = 0.5

    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()  // AppCore
        .deletingLastPathComponent().deletingLastPathComponent()                               // repo root
        .appendingPathComponent("Fixtures/clips", isDirectory: true)

    @Test(arguments: clips)
    func record(_ clip: Clip) async throws {
        let backend = try await NativePlaybackIntegrationTests.backend()
        let id: ItemID
        if let key = clip.key {
            id = ItemID(serverID: backend.serverID, key: key)
        } else {
            var found: ItemID?
            for library in try await backend.libraries() where found == nil {
                for try await page in backend.items(in: library) {
                    if let item = page.first(where: { $0.title.localizedCaseInsensitiveContains(clip.title) }) { found = item.id; break }
                }
            }
            id = try #require(found, "no item titled \(clip.title)")
        }
        let detail = try await backend.item(id)
        let part = try #require(detail.item.media.first?.parts.first)
        let source = try await backend.playbackSource(for: part)

        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let output = Self.directory.appendingPathComponent(clip.file)
        var arguments = ["-hide_banner", "-loglevel", "error", "-y"]
        if !source.headers.isEmpty {
            arguments += ["-headers", source.headers.map { "\($0.key): \($0.value)\r\n" }.joined()]
        }
        // Start on the keyframe at or before `start` (copying can only cut there) and keep half a
        // second: `-t` alone doesn't bound copied video, so the frame count does.
        arguments += ["-noaccurate_seek", "-ss", String(clip.start), "-i", source.url.absoluteString, "-t", String(Self.duration),
                      "-frames:v", String(Int(Self.duration * 24)),
                      "-map", "0:v:0", "-map", clip.allAudio ? "0:a" : "0:a:0", "-c", "copy", "-strict", "unofficial"]
        if clip.file.hasSuffix(".mp4") { arguments += ["-tag:v", "hev1"] }
        arguments.append(output.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg"] + arguments
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "ffmpeg failed for \(clip.file)")
        let size = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int) ?? 0
        print("\(clip.file): \(detail.item.title), \(size / 1024) KB")
    }
}
#endif
