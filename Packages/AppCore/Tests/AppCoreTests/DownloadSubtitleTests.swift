import Foundation
import LibraryStore
import MediaCore
import Synchronization
import Testing
@testable import AppCore

/// A video's sidecar subtitles are kept beside its download, and play from there offline.
@MainActor
@Suite struct DownloadSubtitleTests {
    let server = FakeLibraryServer(id: "s1", movies: ["Alien"])
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("subtitles-\(UUID().uuidString)")
    static let hd = DownloadQuality.video(StreamQuality(maxBitrate: 4000, maxHeight: 720))

    init() {
        server.state.withLock { state in
            var sidecar = MediaStream(id: "x1", kind: .subtitle)
            sidecar.key = "/library/streams/x1"
            sidecar.format = "srt"
            sidecar.languageTag = "en"
            state.items["1"]?[0].media[0].parts[0].streams.append(sidecar)
        }
    }

    var alien: MediaItem { server.state.withLock { $0.items["1"]![0] } }
    var sidecar: MediaStream { alien.media[0].parts[0].streams.last! }

    final class Fetched: Sendable {
        let urls = Mutex<[URL]>([])
        var paths: [String] { urls.withLock { $0.map(\.path) } }
    }

    func downloads(fetched: Fetched = Fetched()) throws -> DownloadManager {
        let server = server
        var policy = DownloadManager.Policy()
        policy.storageMargin = 0
        policy.conversionPollInterval = 0.01
        return DownloadManager(store: try DownloadStore.inMemory(), files: DownloadFiles(folder: folder),
                               transport: FakeTransport(file: Data(repeating: 1, count: 100), autoServe: true),
                               network: FakeNetwork(), policy: policy,
                               fetchFile: { url in
                                   fetched.urls.withLock { $0.append(url) }
                                   return Data("1\n00:00:01,000 --> 00:00:02,000\n\(url.path)\n".utf8)
                               },
                               allowsCellular: { false }, backend: { _ in server })
    }

    @Test func aDownloadKeepsItsSidecarSubtitlesAndPlaysThemOffline() async throws {
        let fetched = Fetched()
        let downloads = try downloads(fetched: fetched)
        let (library, _) = try LibraryModel.test(servers: [.fake("s1")], backends: [])
        library.attachDownloads(downloads)
        await library.start()
        downloads.download([alien])
        #expect(await eventually { library.isDownloaded(alien.id) })
        let record = try #require(downloads.record(for: alien.id))
        #expect(await eventually { downloads.subtitleFiles(of: record)["x1"] != nil })
        let file = try #require(downloads.subtitleFiles(of: record)["x1"])
        #expect(file.path.hasPrefix(folder.path) && file.pathExtension == "srt")
        #expect(try String(contentsOf: file, encoding: .utf8).contains("/library/streams/x1"))
        // Fetched once, though the title's file was asked for and then completed.
        #expect(fetched.paths == ["/library/streams/x1"])
        // Embedded subtitles are in the file itself: nothing to fetch for them.
        #expect(DownloadManager.keptSubtitles(of: record).map(\.id) == ["x1"])

        // No server: the player is given the kept file.
        let backend = try await library.playbackBackend(for: "s1")
        #expect(backend.subtitleURL(for: sidecar) == file)

        downloads.remove(record.id)
        #expect(await eventually { !FileManager.default.fileExists(atPath: file.path) })
    }

    /// The conversion carries no subtitles, though its description may list the original's (as a
    /// track without an address, which would be looked for inside the file): the converted copy
    /// lists the sidecars instead, kept as files.
    @Test func aConvertedCopyKeepsTheSidecarSubtitles() async throws {
        server.state.withLock { state in
            var listed = MediaStream(id: "x1", kind: .subtitle)
            listed.codec = "srt"
            listed.index = 2
            state.convertedStreams = [listed, { var s = MediaStream(id: "s9", kind: .subtitle); s.codec = "mov_text"; return s }()]
        }
        let downloads = try downloads()
        await downloads.start()
        downloads.download([alien], quality: Self.hd)
        #expect(await eventually { server.state.withLock { $0.conversionRequests.count } == 1 })
        server.setConversion("c1", .ready)
        #expect(await eventually { downloads.record(for: alien.id)?.status == .completed })
        let record = try #require(downloads.record(for: alien.id))
        let streams = try #require(record.part?.streams)
        #expect(streams.map(\.id) == ["cv", "x1"])
        #expect(streams.last?.isExternal == true)
        #expect(await eventually { downloads.subtitleFiles(of: record)["x1"] != nil })
    }

    @Test func aSongKeepsNoSubtitles() {
        var song = MediaItem(id: alien.id, type: .track, title: "Song")
        song.media = alien.media
        let record = DownloadRecord(detail: MediaItemDetail(item: song), partID: "p1", createdAt: Date())
        #expect(DownloadManager.keptSubtitles(of: record).isEmpty)
    }

    /// Stream IDs and formats come from the server: they can't name a file outside the folder.
    @Test func aSubtitleFileStaysInItsFolder() {
        let files = DownloadFiles(folder: folder)
        let url = files.subtitleURL("d1", stream: "../../x", format: "s/r.t")
        #expect(url.deletingLastPathComponent() == files.subtitleFolder.appendingPathComponent("d1", isDirectory: true))
        #expect(url.lastPathComponent == "x.srt")
        #expect(files.subtitleURL("d1", stream: "7", format: "").lastPathComponent == "7.srt")
    }
}
