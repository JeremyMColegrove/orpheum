import Foundation
import MediaCore
import Testing
@testable import PlaybackKit

/// Auto with a downloaded step: it needs no connection, so it is the floor Auto falls back to,
/// and Auto climbs from it when the connection allows.
@Suite struct AutoQualityDownloadTests {
    static let file = 10_000
    static let q8 = StreamQuality(maxBitrate: 8_000, maxHeight: 1080)
    static let q4 = StreamQuality(maxBitrate: 4_000, maxHeight: 720)
    /// 4 Mbps downloaded: nothing below it.
    static let choices = StreamQuality.playChoices(fileBitrate: file, serverConverts: true, canStream: true, downloaded: q4)

    static func run(_ auto: inout AutoQuality, seconds: Int, current: StreamQuality, mbps: Double) -> (at: Int, decision: AutoQuality.Decision)? {
        for second in 0..<seconds {
            // A file on the device never runs dry (the switcher reports it so).
            let sample = AutoQuality.Sample(time: Double(second), isPlaying: true, bufferedAhead: .infinity,
                                            networkSpeed: mbps * 1_000_000)
            let decision = auto.decide(sample, current: current, choices: choices, fileBitrate: file)
            if decision != .stay { return (second, decision) }
        }
        return nil
    }

    @Test func theDownloadedStepNeedsNoConnection() {
        #expect(Self.choices == [.original, Self.q8, Self.q4])
        #expect(AutoQuality.needed(Self.q4, fileBitrate: Self.file, downloaded: Self.q4) == 0)
        #expect(AutoQuality.needed(Self.q4, fileBitrate: Self.file) == 4_000_000)
    }

    @Test func climbsFromTheDownloadWhenTheConnectionAllows() throws {
        var auto = AutoQuality()
        auto.downloaded = Self.q4
        let result = try #require(Self.run(&auto, seconds: 30, current: Self.q4, mbps: 20))
        #expect(result.decision == .switchTo(.original, urgent: false), "10 Mbps × 1.6 fits 20 Mbps")
        #expect(result.at == Int(auto.upHold))
    }

    @Test func neverStepsDownFromTheDownload() {
        var auto = AutoQuality()
        auto.downloaded = Self.q4
        #expect(Self.run(&auto, seconds: 120, current: Self.q4, mbps: 0.5) == nil)
    }

    @Test func aStallFallsBackToTheDownloadWhenNothingAboveFits() {
        var auto = AutoQuality()
        auto.downloaded = Self.q4
        #expect(auto.stalled(at: 0, current: .original, choices: Self.choices, fileBitrate: Self.file, speed: 3_000_000) == Self.q4)
        #expect(auto.stalled(at: 0, current: .original, choices: Self.choices, fileBitrate: Self.file, speed: 12_000_000) == Self.q8)
    }

    @Test func startsOnTheBestTheConnectionCarriesElseTheDownload() {
        #expect(AutoQuality.startQuality(estimate: 20_000_000, choices: Self.choices, fileBitrate: Self.file, downloaded: Self.q4) == .original)
        #expect(AutoQuality.startQuality(estimate: 3_000_000, choices: Self.choices, fileBitrate: Self.file, downloaded: Self.q4) == Self.q4)
        #expect(AutoQuality.startQuality(estimate: 0, choices: Self.choices, fileBitrate: Self.file, downloaded: Self.q4) == Self.q4)
    }
}
