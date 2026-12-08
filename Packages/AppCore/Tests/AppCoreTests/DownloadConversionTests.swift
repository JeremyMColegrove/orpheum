import Foundation
import LibraryStore
import MediaCore
import Testing
@testable import AppCore

/// Downloads at a lower quality: the server converts first, then the file comes down like an original.
@MainActor
@Suite struct DownloadConversionTests {
    let file = Data((0..<1000).map { UInt8($0 % 251) })
    let server = FakeLibraryServer(id: "s1", movies: ["Alien", "Brazil"])
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("conversions-\(UUID().uuidString)")
    static let hd = DownloadQuality.video(StreamQuality(maxBitrate: 4000, maxHeight: 720))

    var alien: MediaItem { server.state.withLock { $0.items["1"]![0] } }

    static var policy: DownloadManager.Policy {
        var policy = DownloadManagerTests.policy
        policy.conversionPollInterval = 0.01
        return policy
    }

    func manager(_ transport: FakeTransport, store: DownloadStore? = nil) throws -> DownloadManager {
        let server = server
        return DownloadManager(store: try store ?? DownloadStore.inMemory(), files: DownloadFiles(folder: folder),
                               transport: transport, network: FakeNetwork(), policy: Self.policy, allowsCellular: { false },
                               backend: { _ in server })
    }

    func status(_ manager: DownloadManager, _ item: MediaItem) -> DownloadStatus? {
        manager.records.last { $0.itemID == item.id }?.status
    }

    /// A song in `codec`, on the fake server's library.
    func song(_ title: String, key: String, codec: String) -> MediaItem {
        let movie = FakeLibraryServer.movie(title, key: key)
        var song = MediaItem(id: movie.id, type: .track, title: title)
        song.media = movie.media
        song.media[0].audioCodec = codec
        song.media[0].videoCodec = nil
        server.state.withLock { $0.items["1", default: []].append(song) }
        return song
    }

    @Test func showsTheConversionThenDownloadsTheConvertedFile() async throws {
        let transport = FakeTransport(file: file, autoServe: true)
        let manager = try manager(transport)
        await manager.start()
        manager.download([alien], quality: Self.hd)
        #expect(await eventually { server.state.withLock { $0.conversionRequests.count } == 1 })
        #expect(server.state.withLock { $0.conversionRequests.first } == ConversionRequest(item: alien.id, quality: Self.hd))
        server.setConversion("c1", .converting(progress: 0.4))
        #expect(await eventually { status(manager, alien) == .converting(progress: 0.4) })
        #expect(transport.started.isEmpty)

        server.setConversion("c1", .ready)
        #expect(await eventually { status(manager, alien) == .completed })
        #expect(transport.started.first?.source.url.path == "/converted/c1")
        let url = try #require(manager.localFile(for: alien.id))
        #expect(url.pathExtension == "mp4")
        #expect(try Data(contentsOf: url) == file)
        // The saved copy describes the converted file, under the original part's ID.
        let media = try #require(manager.downloadedDetail(alien.id)?.item.media.first)
        #expect(media.videoCodec == "h264" && media.bitrate == 3500)
        #expect(media.parts.map(\.id) == ["p1"])
        #expect(manager.localFile(forPart: try #require(media.parts.first), serverID: "s1") == url)
        // The server can forget the finished conversion.
        #expect(await eventually { server.state.withLock { $0.removedConversions } == ["c1"] })
        #expect(manager.record(for: alien.id)?.conversionID == nil)
    }

    /// A converted file's length isn't known before its transfer: the first answer says it, so
    /// the progress shows from the start rather than once the whole piece is in.
    @Test func theConvertedFilesLengthComesWithTheFirstAnswer() async throws {
        let transport = FakeTransport(file: file)
        let manager = try manager(transport)
        await manager.start()
        manager.download([alien], quality: Self.hd)
        #expect(await eventually { server.state.withLock { $0.conversionRequests.count } == 1 })
        server.setConversion("c1", .ready)
        #expect(await eventually { !transport.started.isEmpty })
        let record = try #require(manager.record(for: alien.id))
        #expect(record.bytesExpected == nil)

        transport.report(received: 2 << 20, total: 4 << 20)
        #expect(await eventually { manager.record(for: alien.id)?.bytesExpected == 4 << 20 })
        let downloading = try #require(manager.record(for: alien.id))
        #expect(DownloadText.status(downloading, bytesKept: manager.bytesKept(downloading)).hasPrefix("Downloading 50%"))
    }

    @Test func aTitleAlreadyAtTheChosenBitrateDownloadsTheOriginal() async throws {
        var small = alien
        small.media[0].bitrate = 3000
        server.state.withLock { $0.details[small.id] = MediaItemDetail(item: small) }
        let transport = FakeTransport(file: file, autoServe: true)
        let manager = try manager(transport)
        await manager.start()
        manager.download([alien], quality: Self.hd)
        #expect(await eventually { status(manager, alien) == .completed })
        #expect(server.state.withLock { $0.conversionRequests }.isEmpty)
        #expect(manager.record(for: alien.id)?.quality == .original)
        #expect(transport.started.first?.source.url.path == "/download/parts/1")
    }

    @Test func spaceSaverConvertsLosslessSongsOnly() async throws {
        let flac = song("Lossless", key: "10", codec: "flac")
        let mp3 = song("Lossy", key: "11", codec: "mp3")
        let transport = FakeTransport(file: file, autoServe: true)
        let manager = try manager(transport)
        await manager.start()
        manager.download([flac, mp3], quality: .spaceSaver)
        #expect(await eventually { status(manager, mp3) == .completed })
        #expect(await eventually { server.state.withLock { $0.conversionRequests.count } == 1 })
        #expect(server.state.withLock { $0.conversionRequests.first?.quality } == .audio(bitrate: 256))
        server.setConversion("c1", .ready)
        #expect(await eventually { status(manager, flac) == .completed })
        #expect(manager.localFile(for: flac.id)?.pathExtension == "m4a")
        #expect(manager.record(for: mp3.id)?.quality == .original)
    }

    @Test func aConversionTheServerCouldNotMakeFailsWithItsCode() async throws {
        let manager = try manager(FakeTransport(file: file))
        await manager.start()
        manager.download([alien], quality: Self.hd)
        #expect(await eventually { server.state.withLock { $0.conversionRequests.count } == 1 })
        server.setConversion("c1", .failed("No codec"))
        #expect(await eventually { status(manager, alien) == .failed(DownloadFailure(code: "DL-CONVERT", message: "The server couldn't convert this title (No codec).")) })
        #expect(await eventually { server.state.withLock { $0.removedConversions } == ["c1"] })
    }

    @Test func aFailedDownloadShowsOnItsTitleUntilTriedAgain() async throws {
        let (library, _) = try LibraryModel.test(servers: [.fake("s1")], backends: [server])
        let manager = try manager(FakeTransport(file: file))
        library.attachDownloads(manager)
        await manager.start()
        await library.download(alien, quality: Self.hd)
        #expect(await eventually { server.state.withLock { $0.conversionRequests.count } == 1 })
        server.setConversion("c1", .failed("Could not construct decision request"))
        #expect(await eventually { library.downloadSummary(for: alien).hasOnlyFailures })
        let summary = library.downloadSummary(for: alien)
        #expect(summary.isEmpty)
        #expect(summary.failure?.code == "DL-CONVERT")
        #expect(summary.failure?.message.contains("Could not construct decision request") == true)
        #expect(DownloadText.summary(summary) == "Download Failed")

        // A new download of the title replaces the failure.
        await library.download(alien, quality: .original)
        #expect(!library.downloadSummary(for: alien).hasOnlyFailures)
        #expect(library.downloadSummary(for: alien).total == 1)
    }

    @Test func aConversionTheServerLostIsAskedForAgain() async throws {
        let manager = try manager(FakeTransport(file: file, autoServe: true))
        await manager.start()
        manager.download([alien], quality: Self.hd)
        #expect(await eventually { server.state.withLock { $0.conversionRequests.count } == 1 })
        server.state.withLock { $0.conversions["c1"] = nil }
        #expect(await eventually { server.state.withLock { $0.conversionRequests.count } == 2 })
        server.setConversion("c2", .ready)
        #expect(await eventually { status(manager, alien) == .completed })
    }

    @Test func aConvertedFileGoneFromTheServerIsConvertedAgain() async throws {
        let transport = FakeTransport(file: file)
        let manager = try manager(transport)
        await manager.start()
        manager.download([alien], quality: Self.hd)
        #expect(await eventually { server.state.withLock { $0.conversionRequests.count } == 1 })
        server.setConversion("c1", .ready)
        #expect(await eventually { transport.started.count == 1 })
        transport.serve()
        #expect(await eventually { transport.started.count == 2 })
        transport.fail(.http(status: 404))
        #expect(await eventually { server.state.withLock { $0.conversionRequests.count } == 2 })
        #expect(manager.record(for: alien.id)?.bytesWritten == 0)
    }

    /// The saved copy describes the converted file once it is ready (720p, 3.5 Mbps): trying again
    /// after a failure must not mistake that for the title and download the original instead.
    @Test func tryingAgainAfterAFailureConvertsAgain() async throws {
        let transport = FakeTransport(file: file)
        let manager = try manager(transport)
        await manager.start()
        manager.download([alien], quality: Self.hd)
        #expect(await eventually { server.state.withLock { $0.conversionRequests.count } == 1 })
        server.setConversion("c1", .ready)
        #expect(await eventually { transport.started.count == 1 })
        transport.serve()
        #expect(await eventually { transport.started.count == 2 })
        transport.fail(.http(status: 403))
        #expect(await eventually { status(manager, alien)?.isFailed == true })

        let id = try #require(manager.records.last { $0.itemID == alien.id }?.id)
        manager.resume(id)
        #expect(await eventually { server.state.withLock { $0.conversionRequests.count } == 2 })
        #expect(manager.record(for: alien.id)?.quality == Self.hd)
        server.setConversion("c2", .ready)
        #expect(await eventually { transport.started.count == 3 })
        #expect(transport.last?.source.url.path == "/converted/c2")
        #expect(transport.last?.offset == 0)
        transport.state.withLock { $0.autoServe = true }
        transport.serve()
        #expect(await eventually { status(manager, alien) == .completed })
        #expect(try Data(contentsOf: try #require(manager.localFile(for: alien.id))) == file)
    }

    /// An answer that can't be read is tried a few times, then shown as a failure, rather than
    /// waiting for the server forever.
    @Test func anUnreadableConvertedDescriptionFailsAfterAFewTries() async throws {
        server.state.withLock { $0.convertedMediaError = .decoding(underlying: "test") }
        let manager = try manager(FakeTransport(file: file))
        await manager.start()
        manager.download([alien], quality: Self.hd)
        #expect(await eventually { server.state.withLock { $0.conversionRequests.count } == 1 })
        server.setConversion("c1", .ready)
        #expect(await eventually { status(manager, alien)?.isFailed == true })
        #expect(status(manager, alien) == .failed(DownloadFailure(code: "DL-RETRY", message: "Couldn't download this after several tries.")))
    }

    /// One copy per title: another quality replaces it once complete; the old one plays until then.
    @Test func anotherQualityReplacesTheCopyOnceComplete() async throws {
        let manager = try manager(FakeTransport(file: file, autoServe: true))
        await manager.start()
        manager.download([alien], quality: .original)
        #expect(await eventually { status(manager, alien) == .completed })
        let original = try #require(manager.localFile(for: alien.id))

        manager.download([alien], quality: .original)
        #expect(manager.records.count == 1, "already downloaded at that quality")

        manager.download([alien], quality: Self.hd)
        #expect(await eventually { status(manager, alien) == .converting(progress: 0) })
        #expect(manager.localFile(for: alien.id) == original, "the old copy plays meanwhile")
        server.setConversion("c1", .ready)
        #expect(await eventually { manager.records.filter { $0.status == .completed }.count == 1 && status(manager, alien) == .completed })
        #expect(manager.record(for: alien.id)?.quality == Self.hd)
        #expect(manager.localFile(for: alien.id) != original)
        #expect(manager.records.first?.status == .removed)
    }

    @Test func anotherQualityStopsADownloadUnderWay() async throws {
        let manager = try manager(FakeTransport(file: file))
        await manager.start()
        manager.download([alien], quality: Self.hd)
        #expect(await eventually { manager.record(for: alien.id)?.conversionID == "c1" })
        manager.download([alien], quality: .original)
        #expect(manager.records.first?.status == .removed)
        #expect(manager.record(for: alien.id)?.quality == .original)
        #expect(await eventually { server.state.withLock { $0.removedConversions } == ["c1"] })
    }

    @Test func removingAConvertingDownloadStopsTheConversion() async throws {
        let manager = try manager(FakeTransport(file: file))
        await manager.start()
        manager.download([alien], quality: Self.hd)
        #expect(await eventually { status(manager, alien) == .converting(progress: 0) })
        let id = try #require(manager.record(for: alien.id)?.id)
        manager.remove(id)
        #expect(await eventually { server.state.withLock { $0.removedConversions } == ["c1"] })
        #expect(status(manager, alien) == .removed)
    }

    @Test func signingOutTellsTheServerToDropItsConversions() async throws {
        let manager = try manager(FakeTransport(file: file))
        await manager.start()
        manager.download([alien], quality: Self.hd)
        #expect(await eventually { manager.record(for: alien.id)?.conversionID == "c1" })
        await manager.eraseAll()
        #expect(await eventually { server.state.withLock { $0.removedConversions } == ["c1"] })
    }

    @Test func aRelaunchCarriesOnWithTheSameConversion() async throws {
        let store = try DownloadStore.inMemory()
        let before = try manager(FakeTransport(file: file), store: store)
        await before.start()
        before.download([alien], quality: Self.hd)
        #expect(await eventually { before.record(for: alien.id)?.conversionID == "c1" })
        server.setConversion("c1", .converting(progress: 0.5))
        #expect(await eventually { status(before, alien) == .converting(progress: 0.5) })
        await before.saving?.value
        // The app dies: what the first one was waiting for no longer counts.
        let id = before.records[0].id
        before.generation[id, default: 0] += 1

        let after = try manager(FakeTransport(file: file, autoServe: true), store: store)
        await after.start()
        server.setConversion("c1", .ready)
        #expect(await eventually { status(after, alien) == .completed })
        #expect(server.state.withLock { $0.conversionRequests.count } == 1)
    }

    @Test func effectiveQuality() {
        var video = alien
        video.media[0].bitrate = 10_000
        #expect(Self.hd.effective(for: video) == Self.hd)
        video.media[0].bitrate = 4000
        #expect(Self.hd.effective(for: video) == .original)
        var song = alien
        song.media[0].audioCodec = "ALAC"
        #expect(DownloadQuality.spaceSaver.effective(for: song) == .spaceSaver)
        song.media[0].audioCodec = "aac"
        #expect(DownloadQuality.spaceSaver.effective(for: song) == .original)
        #expect(Self.hd.estimatedSize(duration: 3600) == 1_800_000_000)
    }

    @Test func musicFollowsTheSpaceSaverSettingAndVideoTheChoice() async throws {
        let settings = AppSettings(store: InMemorySettingsStore())
        settings.musicDownloads = .spaceSaver
        let (library, _) = try LibraryModel.test(servers: [.fake("s1")], backends: [server], settings: settings)
        let manager = try manager(FakeTransport(file: file))
        library.attachDownloads(manager)
        let flac = song("Lossless", key: "10", codec: "flac")
        await library.download(flac)
        await library.download(alien)
        #expect(manager.record(for: flac.id)?.quality == .spaceSaver)
        #expect(manager.record(for: alien.id)?.quality == .original)
        var brazil = alien
        brazil = server.state.withLock { $0.items["1"]![1] }
        await library.download(brazil, quality: Self.hd)
        #expect(manager.record(for: brazil.id)?.quality == Self.hd)
    }

    @Test func choicesAreTheStepsBelowTheFileWithTheirSizes() throws {
        let (library, _) = try LibraryModel.test(servers: [.fake("s1")], backends: [server])
        var movie = alien
        movie.duration = 3600
        movie.media[0].bitrate = 10_000
        movie.media[0].parts[0].size = 4_500_000_000
        let choices = library.downloadChoices(for: movie)
        #expect(choices.map(\.quality.bitrate) == [nil, 8000, 4000, 2000, 1000])
        #expect(choices.first?.estimatedSize == 4_500_000_000)
        #expect(choices.last?.estimatedSize == 450_000_000)
        #expect(choices.allSatisfy { !$0.perHour })

        let show = MediaItem(id: ItemID(serverID: "s1", key: "50"), type: .show, title: "Show")
        let perHour = library.downloadChoices(for: show)
        #expect(perHour.count == StreamQuality.ladder.count)
        #expect(perHour.allSatisfy { $0.perHour })
        #expect(perHour.first?.estimatedSize == nil)
    }
}
