import Observation
import Foundation
import MediaCore
import MediaCoreTestSupport
import Testing
@testable import PlaybackKit

@MainActor
extension PlaybackSessionTests {
    /// Plays, then runs dry for `seconds` at clock time `at`.
    func stall(_ session: PlaybackSession, at time: TimeInterval, for seconds: TimeInterval) async {
        clock.time = time
        await session.handle(.state(.playing))
        await session.handle(.state(.buffering))
        clock.time = time + seconds
        await session.handle(.state(.playing))
    }

    func bitrateDetail(_ kbps: Int) -> MediaItemDetail {
        var detail = Episode.detail()
        detail.item.media[0].bitrate = kbps
        return detail
    }

    @Test func twoLongStallsInAMinuteOfferALowerQuality() async throws {
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        await stall(session, at: 100, for: 2.5)
        #expect(session.suggestedQuality == nil, "one stall is not enough")
        await stall(session, at: 130, for: 3)
        #expect(session.suggestedQuality == StreamQuality(maxBitrate: 8_000, maxHeight: 1080))
    }

    @Test func aServerWithoutATranscoderIsNeverAskedToConvert() async throws {
        server.hasTranscoder = false
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        for _ in 0..<100 where session.serverConverts { await Task.yield() }
        #expect(!session.serverConverts)
        #expect(session.qualityChoices == [.original])
        await stall(session, at: 100, for: 2.5)
        await stall(session, at: 130, for: 3)
        #expect(session.suggestedQuality == nil, "nothing to offer")
        #expect(server.transcodes.isEmpty)
    }

    @Test func aServerThatCantConvertStopsOfferingAfterItsFirstRefusal() async throws {
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        await stall(session, at: 100, for: 2.5)
        await stall(session, at: 130, for: 3)
        let offered = try #require(session.suggestedQuality)
        server.refusesTranscode = true
        server.transcodeRefusal = .unsupported
        await #expect(throws: PlaybackSession.SessionError.server(.unsupported)) { try await session.selectQuality(offered) }
        #expect(!session.serverConverts)
        #expect(session.qualityChoices == [.original])
        #expect(session.suggestedQuality == nil)
        await stall(session, at: 200, for: 2.5)
        await stall(session, at: 230, for: 3)
        #expect(session.suggestedQuality == nil, "not offered again")
    }

    @Test func aOneOffConversionFailureKeepsConversionsOn() async throws {
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        server.refusesTranscode = true
        await #expect(throws: PlaybackSession.SessionError.server(.http(status: 400))) {
            try await session.selectQuality(StreamQuality(maxBitrate: 4_000, maxHeight: 720))
        }
        #expect(session.serverConverts)
        #expect(session.qualityChoices.count > 1)
    }

    @Test func inAutoOneStallOnASlowConnectionStepsDown() async throws {
        let (session, _) = try await autoSession()
        let old = try player(session)
        old.networkSpeed = 6_000_000   // a 10 Mbps file
        clock.time = 400
        await session.handle(.state(.buffering))
        clock.time = 402.5
        session.switcher.checkStalls()
        await session.switcher.finishedSwitch()
        #expect(session.player !== old)
        #expect(session.quality == StreamQuality(maxBitrate: 4_000, maxHeight: 720), "the best within 70 % of 6 Mbps")
    }

    @Test func inAutoOneStallWithSpeedToSpareWaitsForAnother() async throws {
        let (session, _) = try await autoSession()
        try player(session).networkSpeed = 40_000_000   // a server hiccup, not the connection
        clock.time = 400
        await session.handle(.state(.buffering))
        clock.time = 402.5
        session.switcher.checkStalls()
        await session.switcher.finishedSwitch()
        #expect(server.transcodes.isEmpty)
        #expect(session.quality == .original)
    }

    @Test func turningAutoOnWhileStalledStepsDownAtOnce() async throws {
        // Auto's samples only judge a playing stream, and one stall isn't enough for the
        // detector: a stream already dry when Auto came on stayed stuck buffering.
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000), startAt: 300)
        await session.handle(.state(.playing))
        let old = try player(session)
        old.networkSpeed = 6_000_000
        clock.time = 400
        await session.handle(.state(.buffering))
        clock.time = 405
        session.switcher.checkStalls()
        #expect(server.transcodes.isEmpty, "Auto off: nothing yet")
        session.setAutoQuality(true)
        await session.switcher.finishedSwitch()
        #expect(session.player !== old)
        #expect(session.quality == StreamQuality(maxBitrate: 4_000, maxHeight: 720))
    }

    @Test func shortOrDistantStallsDontCount() async throws {
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        await stall(session, at: 100, for: 1.5)
        await stall(session, at: 110, for: 1.9)
        await stall(session, at: 200, for: 3)
        await stall(session, at: 300, for: 3)
        #expect(session.suggestedQuality == nil)
    }

    @Test func bufferingAfterASeekIsNotAStall() async throws {
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        for start in [100.0, 120] {
            clock.time = start
            await session.handle(.state(.playing))
            await session.seek(to: 500)
            await session.handle(.state(.buffering))
            clock.time = start + 5
            await session.handle(.state(.playing))
        }
        #expect(session.suggestedQuality == nil)
    }

    @Test func aStallStillGoingOnCounts() async throws {
        let (session, _) = session()
        try await session.start(bitrateDetail(10_000))
        await stall(session, at: 100, for: 3)
        clock.time = 120
        await session.handle(.state(.playing))
        await session.handle(.state(.buffering))
        clock.time = 122.5
        session.switcher.checkStalls()
        #expect(session.suggestedQuality != nil)
    }

    @Test func choosingAQualityPlaysTheConversionWithTheSameTracks() async throws {
        let (session, players) = session()
        try await session.start(Episode.detail(), startAt: 300)
        let subtitle = try #require(session.subtitleStreams.first { $0.id == "s-en" })
        try await session.selectSubtitle(subtitle)
        let quality = StreamQuality(maxBitrate: 4_000, maxHeight: 720)
        try await session.selectQuality(quality)
        let request = try #require(server.transcodes.last)
        #expect(request.quality == quality)
        #expect(request.audioStreamID == "a-en")
        #expect(request.subtitleStreamID == "s-en", "burned in")
        #expect(request.offset == 300, "converted from where playback is")
        #expect(session.quality == quality)
        #expect(session.engine == .avPlayer)
        let player = try player(session)
        #expect(player.loaded?.startAt == 300)
        #expect(player.loaded?.source.source.url.absoluteString == "https://server.test/transcode/1.m3u8")
        try await waitUntil("the original stops once the conversion has taken over", timeout: 2) {
            players().first?.calls.last == "stop"
        }
        // Changing audio while converted asks the server again; back to Original stops the conversion.
        try await session.selectAudio(try #require(session.audioStreams.first { $0.id == "a-fr" }))
        #expect(server.transcodes.last?.audioStreamID == "a-fr")
        #expect(session.selectedAudio?.id == "a-fr")
        #expect(server.stoppedTranscodes == ["t1"])
        try await session.selectQuality(.original)
        #expect(session.quality == .original)
        #expect(server.stoppedTranscodes == ["t1", "t2"])
        #expect(try self.player(session).loaded?.source.source.url.absoluteString.contains("/library/parts/1") == true)
    }
}
