import CoreMedia
import Foundation
import Testing
@testable import PlaybackKit

/// Music plays gapless. The fixtures are one continuous 441 Hz sine (3 s, 44.1 kHz) cut at
/// sample 60,417 and encoded in two halves (FLAC, MP3, AAC): played back to back they must give
/// back the original wave, every sample in place.
@MainActor
@Suite("Music engine", .serialized)
struct MusicEngineTests {
    nonisolated static let cut = 60_417
    nonisolated static let total = 132_300
    nonisolated static let formats = ["flac", "mp3", "m4a"]

    func track(_ name: String, id: String? = nil) throws -> MusicTrack {
        try #require(Fixtures.exists(name), "Missing \(name). Run scripts/make-fixtures.sh first.")
        return MusicTrack(id: id ?? name, url: Fixtures.media(name))
    }

    /// Collects every buffer the renderer gets.
    final class Tap: @unchecked Sendable {   // Guarded by `lock`.
        private let lock = NSLock()
        private var buffers: [(buffer: CMSampleBuffer, track: String)] = []
        func add(_ buffer: CMSampleBuffer, _ track: String) { lock.withLock { buffers.append((buffer, track)) } }
        var all: [CMSampleBuffer] { lock.withLock { buffers.map(\.buffer) } }
        func of(_ tracks: Set<String>) -> [CMSampleBuffer] { lock.withLock { buffers.filter { tracks.contains($0.track) }.map(\.buffer) } }
    }

    /// Channel 0 of interleaved float buffers.
    nonisolated static func leftChannel(_ buffers: [CMSampleBuffer]) -> [Float] {
        buffers.flatMap { buffer -> [Float] in
            guard let block = CMSampleBufferGetDataBuffer(buffer),
                  let format = CMSampleBufferGetFormatDescription(buffer),
                  let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return [] }
            let channels = Int(description.mChannelsPerFrame)
            var samples = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
            _ = samples.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            return stride(from: 0, to: samples.count, by: channels).map { samples[$0] }
        }
    }

    nonisolated static func ideal(_ index: Int) -> Float { Float(0.5 * sin(2 * Double.pi * 441 * Double(index) / 44_100)) }

    // MARK: Files

    /// FFmpeg trims encoder delay and padding: each half decodes to exactly its own samples.
    @Test(arguments: formats)
    func eachHalfDecodesToItsExactLength(_ ext: String) throws {
        for (name, expected) in [("gapless_1.\(ext)", Self.cut), ("gapless_2.\(ext)", Self.total - Self.cut)] {
            let reader = try TrackReader(track: track(name))
            defer { reader.close() }
            var samples = 0
            while let buffers = try reader.read(from: nil) {
                samples += buffers.reduce(0) { $0 + CMSampleBufferGetNumSamples($1) }
            }
            #expect(samples == expected, "\(name)")
            #expect(reader.format.sampleRate == 44_100)
        }
    }

    @Test func readsTheFileFormat() throws {
        let reader = try TrackReader(track: track("gapless_1.flac"))
        defer { reader.close() }
        #expect(reader.format.codec == "flac")
        #expect(reader.format.isLossless)
        #expect(reader.format.channels == 2)
        #expect(abs((reader.duration ?? 0) - 1.37) < 0.001)
    }

    // MARK: Playing

    /// Both halves through the engine in real time: the buffers line up end to end, the wave is
    /// the original one across the join (a lost or doubled sample would shift its phase), the
    /// engine reports the second track starting and then the end.
    @Test(arguments: formats)
    func joinsTwoHalvesWithoutAGap(_ ext: String) async throws {
        let engine = MusicEngine(muted: true, sampleRate: nil)
        let tap = Tap()
        engine.pipeline.onEnqueue = { tap.add($0, $1) }
        var started: [String] = []
        let listener = Task { @MainActor in
            for await event in engine.events { if case let .trackStarted(id) = event { started.append(id) } }
        }
        defer { listener.cancel() }

        engine.load(try track("gapless_1.\(ext)", id: "A"), startAt: 0, play: true)
        engine.setNext(try track("gapless_2.\(ext)", id: "B"))
        try await waitUntil("playing", timeout: 5) { engine.state == .playing }
        try await waitUntil("the second half", timeout: 5) { engine.currentTrackID == "B" }
        try await waitUntil("the end", timeout: 5) { engine.state == .ended }
        #expect(started == ["B"])
        #expect(abs(engine.currentTime - 1.63) < 0.05)
        #expect(abs((engine.duration ?? 0) - 1.63) < 0.01)

        // End to end on the timeline.
        let buffers = tap.all
        var expected = CMTime.zero
        for buffer in buffers {
            let start = CMSampleBufferGetPresentationTimeStamp(buffer)
            #expect(abs((start - expected).seconds) < 1e-6, "gap or overlap at \(start.seconds)")
            expected = start + CMTime(value: CMTimeValue(CMSampleBufferGetNumSamples(buffer)), timescale: 44_100)
        }
        let samples = Self.leftChannel(buffers)
        #expect(samples.count == Self.total)

        // The original wave, sample for sample. FLAC: exact, right across the join. MP3/AAC: each
        // half has the codec's own artefacts at its edges (FFmpeg's standalone decode has the same,
        // up to 0.1), so the phase is checked inside the second half instead: there the error is
        // under 0.016, and a sample lost or added at the join would make it 0.034 or more.
        let tolerance: Float = ext == "flac" ? 1e-4 : 0.02
        let window = ext == "flac" ? (Self.cut - 2_000)..<(Self.cut + 2_000) : (Self.cut + 20_000)..<(Self.cut + 50_000)
        let worst = window.map { abs(samples[$0] - Self.ideal($0)) }.max() ?? 1
        #expect(worst < tolerance, "error \(worst) at the join")
    }

    @Test func seeksWhilePaused() async throws {
        let engine = MusicEngine(muted: true, sampleRate: nil)
        engine.load(try track("gapless_2.flac"), startAt: 0, play: false)
        try await waitUntil("paused, ready") { engine.state == .paused }
        engine.seek(to: 1.0)
        try await waitUntil("paused again") { engine.state == .paused }
        #expect(abs(engine.currentTime - 1.0) < 0.01)
        engine.play()
        try await waitUntil("playing on to the end", timeout: 3) { engine.state == .ended }
        #expect(abs(engine.currentTime - 1.63) < 0.05)
    }

    /// The next track is changed after the engine has already queued the old one: the old one's
    /// audio is dropped and the new one follows on without a gap.
    @Test func replacesANextTrackAlreadyQueued() async throws {
        let engine = MusicEngine(muted: true, sampleRate: nil)
        let tap = Tap()
        engine.pipeline.onEnqueue = { tap.add($0, $1) }
        engine.load(try track("gapless_1.flac", id: "A"), startAt: 0, play: true)
        engine.setNext(try track("gapless_2.mp3", id: "old"))
        // The renderer takes about 1.2 s ahead: the old next goes in early in the first track.
        try await waitUntil("the old next is queued") { engine.pipeline.snapshot().segments.contains { $0.trackID == "old" } }
        #expect(engine.currentTrackID == "A")
        engine.setNext(try track("gapless_2.flac", id: "new"))
        try await waitUntil("the old next is gone") {
            engine.pipeline.snapshot().segments.map(\.trackID) == ["A", "new"]
        }
        try await waitUntil("the end", timeout: 5) { engine.state == .ended }
        #expect(engine.currentTrackID == "new")
        let rebuilt = Self.leftChannel(tap.of(["A", "new"]))
        #expect(rebuilt.count == Self.total)
        let worst = (Self.cut - 500..<Self.cut + 500).map { abs(rebuilt[$0] - Self.ideal($0)) }.max() ?? 1
        #expect(worst < 1e-4, "the new next (FLAC) didn't join exactly: \(worst)")
    }

    @Test func skipsANextTrackThatCantOpen() async throws {
        let engine = MusicEngine(muted: true, sampleRate: nil)
        var failed: [String] = []
        let listener = Task { @MainActor in
            for await event in engine.events { if case let .trackFailed(id, _) = event { failed.append(id) } }
        }
        defer { listener.cancel() }
        engine.load(try track("gapless_2.flac", id: "A"), startAt: 1.2, play: true)
        engine.setNext(MusicTrack(id: "missing", url: Fixtures.media("no-such-file.flac")))
        try await waitUntil("the end", timeout: 4) { engine.state == .ended }
        try await waitUntil("the failure reported") { failed == ["missing"] }
        #expect(engine.currentTrackID == "A")
    }

    // MARK: Output rate

    /// An output that takes as long to change rate as the test says (`finish`).
    @MainActor
    final class SlowOutputRate: OutputSampleRateControl {
        var matched: [Int] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private(set) var isSwitching = false
        func match(_ hertz: Double) {
            matched.append(Int(hertz))
            isSwitching = true
        }
        func restore() {}
        func settled() async {
            guard isSwitching else { return }
            await withCheckedContinuation { waiting.append($0) }
        }
        func finish() {
            isSwitching = false
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    /// The clock doesn't start while the output is still changing to the track's rate (heard as a
    /// pop or a stutter at the very start); it starts once the output is ready.
    @Test func waitsForTheOutputRateBeforePlaying() async throws {
        let output = SlowOutputRate()
        let engine = MusicEngine(muted: true, sampleRate: output)
        engine.load(try track("gapless_1.flac"), startAt: 0, play: true)
        try await waitUntil("prerolled") { output.matched == [44_100] }
        try await Task.sleep(for: .milliseconds(300))
        #expect(engine.currentTime < 0.01, "the clock ran during the switch")
        output.finish()
        try await waitUntil("playing") { engine.currentTime > 0.1 }
        #expect(engine.state == .playing)
    }

    /// The output changing (headphones plugged in) sends the audio again from where it is, at the
    /// new device's rate, and plays on.
    @Test func resendsTheAudioWhenTheOutputChanges() async throws {
        let output = SlowOutputRate()
        let engine = MusicEngine(muted: true, sampleRate: output)
        engine.load(try track("gapless_2.flac"), startAt: 0, play: true)
        try await waitUntil("prerolled") { output.matched.count == 1 }
        output.finish()
        try await waitUntil("playing") { engine.currentTime > 0.3 }
        NotificationCenter.default.post(name: AudioOutputMonitor.didChange, object: nil)
        try await waitUntil("matched again") { output.matched.count == 2 }
        let at = engine.currentTime
        #expect(engine.currentTime >= 0.3)
        output.finish()
        try await waitUntil("playing on") { engine.state == .playing && engine.currentTime > at + 0.2 }
    }
}
