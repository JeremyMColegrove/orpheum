import Foundation
import LibraryStore
import MediaCore
import Synchronization
import Testing
@testable import AppCore

@Suite struct ArtworkAddressTests {
    /// Image paths can hold anything a query uses (`&`, `=`, `+`, `?`); none may leak into it.
    @Test func roundTripsAnyPath() throws {
        let address = ArtworkAddress(serverID: "abc 1", image: ImageRef(rawValue: "/library/metadata/1/thumb/2?a=b&c=d+e"),
                                     width: 320, height: 480)
        let url = try #require(address.url)
        #expect(url.scheme == ArtworkAddress.scheme)
        #expect(ArtworkAddress(url) == address)
    }

    @Test func otherURLsAreNotAddresses() throws {
        #expect(ArtworkAddress(try #require(URL(string: "https://example.test/a.jpg"))) == nil)
        #expect(ArtworkAddress(try #require(URL(string: "orpheum-image:/?server=s1&w=1&h=1"))) == nil)
    }
}

@MainActor
@Suite struct ArtworkTests {
    let server = FakeLibraryServer(id: "s1", movies: ["Alien"])
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("artwork-\(UUID().uuidString)")
    let poster = ImageRef(rawValue: "/library/metadata/1/thumb/1")
    let backdrop = ImageRef(rawValue: "/library/metadata/1/art/1")

    init() {
        let poster = poster, backdrop = backdrop
        server.state.withLock { state in
            state.items["1"]?[0].primaryImage = poster
            state.items["1"]?[0].backdrop = backdrop
        }
    }

    var alien: MediaItem { server.state.withLock { $0.items["1"]![0] } }

    final class Fetched: Sendable {
        let urls = Mutex<[URL]>([])
        var count: Int { urls.withLock { $0.count } }
    }

    func downloads(fetched: Fetched = Fetched()) throws -> DownloadManager {
        let server = server
        var policy = DownloadManager.Policy()
        policy.storageMargin = 0
        return DownloadManager(store: try DownloadStore.inMemory(), files: DownloadFiles(folder: folder),
                               transport: FakeTransport(file: Data(repeating: 1, count: 100), autoServe: true),
                               network: FakeNetwork(), policy: policy,
                               fetchArtwork: { url in
                                   fetched.urls.withLock { $0.append(url) }
                                   return Data("image \(url.path)".utf8)
                               },
                               allowsCellular: { false }, backend: { _ in server })
    }

    /// The address doesn't depend on a connection: views get it (and cached pictures show) offline.
    @Test func imagesHaveAnAddressBeforeTheServerConnects() throws {
        let (library, _) = try LibraryModel.test(servers: [.fake("s1")], backends: [])
        let url = try #require(library.imageURL(poster, serverID: "s1", width: 300, height: 450))
        #expect(ArtworkAddress(url) == ArtworkAddress(serverID: "s1", image: poster, width: 300, height: 450))
        #expect(library.imageURL(nil, serverID: "s1", width: 300, height: 450) == nil)
    }

    @Test func anAddressResolvesToItsServerOnceConnected() async throws {
        let (library, _) = try LibraryModel.test(servers: [.fake("s1")], backends: [server])
        await library.start()
        #expect(await eventually { library.connectedBackend(for: "s1") != nil })
        let source = await library.imageSource(for: ArtworkAddress(serverID: "s1", image: poster, width: 300, height: 450))
        #expect(source == server.imageURL(for: poster, width: 300, height: 450))
        let offline = await library.imageSource(for: ArtworkAddress(serverID: "elsewhere", image: poster, width: 300, height: 450))
        #expect(offline == nil)
    }

    /// A download keeps its pictures beside its file; they are what the address resolves to,
    /// with or without the server, until the download goes.
    @Test func aDownloadKeepsItsArtworkUntilRemoved() async throws {
        let fetched = Fetched()
        let downloads = try downloads(fetched: fetched)
        let (library, _) = try LibraryModel.test(servers: [.fake("s1")], backends: [])
        library.attachDownloads(downloads)
        await library.start()
        downloads.download([alien])
        #expect(await eventually { library.isDownloaded(alien.id) })
        #expect(await eventually { downloads.artworkFile(for: backdrop, serverID: "s1") != nil })

        let file = try #require(downloads.artworkFile(for: poster, serverID: "s1"))
        #expect(file.path.hasPrefix(folder.path))
        let resolved = await library.imageSource(for: ArtworkAddress(serverID: "s1", image: poster, width: 200, height: 300))
        #expect(resolved == file)
        // Fetched once each, though the title's file was asked for and then completed.
        #expect(fetched.count == 2)

        downloads.remove(try #require(downloads.record(for: alien.id)).id)
        #expect(await eventually { !FileManager.default.fileExists(atPath: file.path) })
        #expect(await eventually { downloads.artworkFile(for: backdrop, serverID: "s1") == nil })
    }

    /// Two titles showing one picture (an album's songs, a show's episodes) share its file; it
    /// stays while either is downloaded.
    @Test func aSharedPictureStaysWhileAnyDownloadShowsIt() async throws {
        let downloads = try downloads()
        await downloads.start()
        var other = FakeLibraryServer.movie("Alien 2", key: "2")
        other.primaryImage = poster
        server.state.withLock { $0.items["1"]?.append(other) }
        downloads.download([alien, other])
        #expect(await eventually { downloads.completed.count == 2 })
        #expect(await eventually { downloads.artworkFile(for: backdrop, serverID: "s1") != nil })

        downloads.remove(try #require(downloads.record(for: alien.id)).id)
        #expect(await eventually { downloads.artworkFile(for: backdrop, serverID: "s1") == nil })
        #expect(downloads.artworkFile(for: poster, serverID: "s1") != nil)
    }

    @Test func keptImagesAreTheOnesATitleShowsOnce() {
        var episode = MediaItem(id: ItemID(serverID: "s1", key: "9"), type: .episode, title: "Pilot")
        episode.primaryImage = ImageRef(rawValue: "/still")
        episode.grandparentImage = ImageRef(rawValue: "/show")
        episode.backdrop = ImageRef(rawValue: "/show")
        #expect(DownloadManager.keptImages(of: episode).map(\.image.rawValue) == ["/still", "/show"])
    }
}
