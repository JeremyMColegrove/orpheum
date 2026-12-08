import Foundation
import LibraryStore
import MediaCore
import Synchronization
import Testing
@testable import AppCore

/// A transport that serves pieces of `file` when the test says (or at once with `autoServe`).
final class FakeTransport: DownloadTransport, @unchecked Sendable {
    struct State {
        var started: [TransferRequest] = []
        var cancelled: [String] = []
        var running: [(downloadID: String, offset: Int64)] = []
        var autoServe = false
        /// The server sends the whole file whatever the range (status 200).
        var ignoresRange = false
    }

    let events: AsyncStream<TransferEvent>
    private let continuation: AsyncStream<TransferEvent>.Continuation
    let state = Mutex(State())
    let file: Data
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fake-transport-\(UUID().uuidString)")

    init(file: Data, autoServe: Bool = false) {
        self.file = file
        (events, continuation) = AsyncStream.makeStream()
        state.withLock { $0.autoServe = autoServe }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    var started: [TransferRequest] { state.withLock { $0.started } }
    var last: TransferRequest? { started.last }

    func start(_ request: TransferRequest) {
        let auto = state.withLock { state in
            state.started.append(request)
            return state.autoServe
        }
        if auto { serve(request) }
    }

    func cancel(downloadID: String) {
        let offset = state.withLock { state in
            state.cancelled.append(downloadID)
            return state.started.last { $0.downloadID == downloadID }?.offset ?? 0
        }
        continuation.yield(.failed(downloadID: downloadID, offset: offset, .cancelled))
    }

    func running() async -> [(downloadID: String, offset: Int64)] { state.withLock { $0.running } }

    /// Answers `request` with its bytes of `file`.
    func serve(_ request: TransferRequest? = nil) {
        guard let request = request ?? last else { return }
        let whole = state.withLock { $0.ignoresRange }
        let start = whole ? 0 : Int(request.offset)
        let end = whole ? file.count : min(file.count, start + Int(request.length ?? Int64(file.count)))
        let piece = folder.appendingPathComponent(UUID().uuidString)
        try? file.subdata(in: start..<end).write(to: piece)
        continuation.yield(.progress(downloadID: request.downloadID, offset: request.offset, received: Int64(end - start),
                                     total: Int64(file.count)))
        continuation.yield(.finished(downloadID: request.downloadID, offset: request.offset, file: piece,
                                     total: Int64(file.count), ignoredRange: whole && request.offset > 0))
    }

    /// Reports `received` bytes of the request in flight, without finishing it.
    func report(received: Int64, total: Int64?, _ request: TransferRequest? = nil) {
        guard let request = request ?? last else { return }
        continuation.yield(.progress(downloadID: request.downloadID, offset: request.offset, received: received, total: total))
    }

    func fail(_ failure: TransferFailure, _ request: TransferRequest? = nil) {
        guard let request = request ?? last else { return }
        continuation.yield(.failed(downloadID: request.downloadID, offset: request.offset, failure))
    }
}

@MainActor
final class FakeNetwork: NetworkConditions {
    var state: NetworkState
    var onChange: (@MainActor (NetworkState) -> Void)?

    init(_ state: NetworkState = .wifi) { self.state = state }

    func set(_ state: NetworkState) {
        self.state = state
        onChange?(state)
    }
}

@MainActor
@Suite struct DownloadManagerTests {
    let file = Data((0..<1000).map { UInt8($0 % 251) })
    let server = FakeLibraryServer(id: "s1", movies: ["Alien", "Brazil"])
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("downloads-\(UUID().uuidString)")

    var alien: MediaItem { server.state.withLock { $0.items["1"]![0] } }
    var brazil: MediaItem { server.state.withLock { $0.items["1"]![1] } }

    static var policy: DownloadManager.Policy {
        var policy = DownloadManager.Policy()
        policy.pieceSize = 300
        policy.storageMargin = 0
        policy.retryDelay = 0.01
        policy.maxRetryDelay = 0.02
        return policy
    }

    func manager(_ transport: FakeTransport, network: FakeNetwork = FakeNetwork(), store: DownloadStore? = nil,
                 cellular: Bool = false, policy: DownloadManager.Policy = Self.policy) throws -> DownloadManager {
        let server = server
        return DownloadManager(store: try store ?? DownloadStore.inMemory(), files: DownloadFiles(folder: folder),
                               transport: transport, network: network, policy: policy, allowsCellular: { cellular },
                               backend: { id in
                                   guard id == server.serverID else { throw MediaError.serverUnreachable }
                                   return server
                               })
    }

    func status(_ manager: DownloadManager, _ item: MediaItem) -> DownloadStatus? {
        manager.records.last { $0.itemID == item.id }?.status
    }

    @Test func downloadsInPiecesAndKeepsTheWholeFile() async throws {
        let transport = FakeTransport(file: file, autoServe: true)
        let manager = try manager(transport)
        await manager.start()
        manager.download([alien])
        #expect(await eventually { status(manager, alien) == .completed })
        #expect(transport.started.map(\.offset) == [0, 300, 600, 900])
        #expect(transport.started.allSatisfy { $0.source.headers["X-Token"] == "t" })
        let url = try #require(manager.localFile(for: alien.id))
        #expect(try Data(contentsOf: url) == file)
        #expect(url.pathExtension == "mp4")
        #expect(manager.record(for: alien.id)?.bytesExpected == 1000)
        #expect(manager.downloadedDetail(alien.id)?.item.title == "Alien")
    }

    @Test func aDroppedConnectionResumesFromTheBytesKept() async throws {
        let transport = FakeTransport(file: file)
        let manager = try manager(transport)
        await manager.start()
        manager.download([alien])
        #expect(await eventually { transport.started.count == 1 })
        transport.serve()
        #expect(await eventually { transport.started.count == 2 })
        transport.fail(.network(offline: false))
        // Retried after the back-off, from the same place.
        #expect(await eventually { transport.started.count == 3 })
        #expect(transport.last?.offset == 300)
        transport.state.withLock { $0.autoServe = true }
        transport.serve()
        #expect(await eventually { status(manager, alien) == .completed })
        #expect(try Data(contentsOf: #require(manager.localFile(for: alien.id))) == file)
    }

    @Test func waitsForTheNetworkAndCarriesOnWhereItStopped() async throws {
        let transport = FakeTransport(file: file)
        let network = FakeNetwork()
        let manager = try manager(transport, network: network)
        await manager.start()
        manager.download([alien])
        #expect(await eventually { transport.started.count == 1 })
        transport.serve()
        #expect(await eventually { transport.started.count == 2 })
        network.set(.offline)
        #expect(status(manager, alien) == .waiting(.network))
        #expect(transport.state.withLock { $0.cancelled } == [manager.records[0].id])
        network.set(.wifi)
        #expect(await eventually { transport.started.count == 3 })
        #expect(transport.last?.offset == 300)
        #expect(status(manager, alien) == .downloading)
    }

    @Test func waitsForWiFiUnlessCellularIsAllowed() async throws {
        let transport = FakeTransport(file: file, autoServe: true)
        let manager = try manager(transport, network: FakeNetwork(.cellular))
        await manager.start()
        manager.download([alien])
        #expect(status(manager, alien) == .waiting(.wifi))
        #expect(transport.started.isEmpty)

        let allowed = try self.manager(FakeTransport(file: file, autoServe: true), network: FakeNetwork(.cellular), cellular: true)
        await allowed.start()
        allowed.download([alien])
        #expect(await eventually { status(allowed, alien) == .completed })
    }

    @Test func aTitleGoneFromTheServerFailsAndCanBeRetried() async throws {
        let transport = FakeTransport(file: file)
        let manager = try manager(transport)
        await manager.start()
        manager.download([alien])
        #expect(await eventually { transport.started.count == 1 })
        transport.fail(.http(status: 404))
        #expect(await eventually { status(manager, alien) == .failed(DownloadFailure(code: "DL-404", message: "This title is no longer on its server.")) })
        #expect(manager.record(for: alien.id) == nil, "a failed download isn't the title's download")
        manager.resume(manager.records[0].id)
        #expect(await eventually { transport.started.count == 2 })
        #expect(transport.last?.offset == 0)
    }

    @Test func serverErrorsStopAfterTheLastAttempt() async throws {
        var policy = Self.policy
        policy.maxAttempts = 3
        let transport = FakeTransport(file: file)
        let manager = try manager(transport, policy: policy)
        await manager.start()
        manager.download([alien])
        for attempt in 1...3 {
            #expect(await eventually { transport.started.count == attempt })
            transport.fail(.http(status: 500))
        }
        #expect(await eventually { status(manager, alien)?.isFailed == true })
        #expect(transport.started.count == 3)
    }

    @Test func anUnreachableServerIsWaitedForNotFailed() async throws {
        var policy = Self.policy
        policy.maxAttempts = 2
        let transport = FakeTransport(file: file)
        let manager = try manager(transport, policy: policy)
        await manager.start()
        var elsewhere = alien
        elsewhere = MediaItem(id: ItemID(serverID: "asleep", key: "9"), type: .movie, title: "Elsewhere")
        manager.download([elsewhere])
        #expect(await eventually { (manager.records.first?.attempts ?? 0) >= 4 })
        #expect(manager.records.first?.status == .waiting(.server))
    }

    @Test func pauseStopsAndResumeContinues() async throws {
        let transport = FakeTransport(file: file)
        let manager = try manager(transport)
        await manager.start()
        manager.download([alien])
        #expect(await eventually { transport.started.count == 1 })
        transport.serve()
        #expect(await eventually { transport.started.count == 2 })
        let id = manager.records[0].id
        manager.pause(id)
        #expect(status(manager, alien) == .paused)
        // The piece that was out arrives anyway: not kept.
        transport.serve()
        try await Task.sleep(for: .milliseconds(50))
        #expect(manager.records[0].bytesWritten == 300)
        manager.resume(id)
        #expect(await eventually { transport.started.count == 3 })
        #expect(transport.last?.offset == 300)
    }

    @Test func removingDeletesTheFileAndKeepsHistoryUntilCleared() async throws {
        let transport = FakeTransport(file: file, autoServe: true)
        let manager = try manager(transport)
        await manager.start()
        manager.download([alien])
        #expect(await eventually { status(manager, alien) == .completed })
        let url = try #require(manager.localFile(for: alien.id))
        manager.remove(manager.records[0].id)
        #expect(manager.localFile(for: alien.id) == nil)
        #expect(manager.history.map(\.status) == [.removed])
        #expect(await eventually { !FileManager.default.fileExists(atPath: url.path) })
        manager.clearHistory()
        #expect(manager.records.isEmpty)
        // And it can be downloaded again.
        manager.download([alien])
        #expect(await eventually { status(manager, alien) == .completed })
    }

    @Test func doesNotDownloadTheSameTitleTwice() async throws {
        let transport = FakeTransport(file: file)
        let manager = try manager(transport)
        await manager.start()
        manager.download([alien, alien])
        manager.download([alien])
        #expect(manager.records.count == 1)
    }

    @Test func aServerThatIgnoresRangesStillGivesTheWholeFile() async throws {
        let transport = FakeTransport(file: file, autoServe: true)
        transport.state.withLock { $0.ignoresRange = true }
        let manager = try manager(transport)
        await manager.start()
        manager.download([alien])
        #expect(await eventually { status(manager, alien) == .completed })
        #expect(try Data(contentsOf: #require(manager.localFile(for: alien.id))) == file)
    }

    @Test func aRelaunchCarriesOnFromTheListNotFromStrayBytes() async throws {
        let store = try DownloadStore.inMemory()
        let first = FakeTransport(file: file)
        let before = try manager(first, store: store)
        await before.start()
        before.download([alien])
        #expect(await eventually { first.started.count == 1 })
        first.serve()
        #expect(await eventually { first.started.count == 2 })
        let id = before.records[0].id
        await before.saving?.value
        // The app dies with junk past the list's 300 bytes in the partial file.
        let partial = DownloadFiles(folder: folder).partialURL(id)
        let handle = try FileHandle(forWritingTo: partial)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0xFF, count: 50))
        try handle.close()

        let second = FakeTransport(file: file, autoServe: true)
        let after = try manager(second, store: store)
        await after.start()
        #expect(await eventually { status(after, alien) == .completed })
        #expect(second.started.first?.offset == 300)
        #expect(try Data(contentsOf: #require(after.localFile(for: alien.id))) == file)
    }

    @Test func aRelaunchKeepsARequestTheSystemIsStillRunning() async throws {
        let store = try DownloadStore.inMemory()
        let first = FakeTransport(file: file)
        let before = try manager(first, store: store)
        await before.start()
        before.download([alien])
        #expect(await eventually { first.started.count == 1 })
        await before.saving?.value
        let id = before.records[0].id

        let second = FakeTransport(file: file)
        second.state.withLock { $0.running = [(id, 0)] }
        let after = try manager(second, store: store)
        await after.start()
        #expect(second.started.isEmpty, "not asked for again")
        second.state.withLock { $0.autoServe = true }
        second.serve(first.started[0])
        #expect(await eventually { status(after, alien) == .completed })
    }

    @Test func aFinishedFileThatVanishedIsReportedNotPlayed() async throws {
        let store = try DownloadStore.inMemory()
        let before = try manager(FakeTransport(file: file, autoServe: true), store: store)
        await before.start()
        before.download([alien])
        #expect(await eventually { status(before, alien) == .completed })
        await before.saving?.value
        try FileManager.default.removeItem(at: #require(before.localFile(for: alien.id)))

        let after = try manager(FakeTransport(file: file), store: store)
        await after.start()
        #expect(after.localFile(for: alien.id) == nil)
        #expect(after.records[0].status.isFailed)
    }

    @Test func runsAtMostTwoVideosAtOnce() async throws {
        let transport = FakeTransport(file: file)
        let manager = try manager(transport)
        await manager.start()
        let third = FakeLibraryServer.movie("Casablanca", key: "3")
        server.state.withLock { $0.items["1"]!.append(third) }
        manager.download([alien, brazil, third])
        #expect(await eventually { transport.started.count == 2 })
        try await Task.sleep(for: .milliseconds(30))
        #expect(transport.started.count == 2)
        #expect(status(manager, third) == .queued)
    }

    @Test func eraseAllDeletesFilesAndList() async throws {
        let store = try DownloadStore.inMemory()
        let manager = try manager(FakeTransport(file: file, autoServe: true), store: store)
        await manager.start()
        manager.download([alien])
        #expect(await eventually { status(manager, alien) == .completed })
        let url = try #require(manager.localFile(for: alien.id))
        await manager.eraseAll()
        #expect(manager.records.isEmpty)
        #expect(try await store.all().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func retryPausesDoubleUpToTheCap() {
        var policy = DownloadManager.Policy()
        policy.retryDelay = 2
        policy.maxRetryDelay = 300
        #expect((1...10).map { DownloadManager.retryDelay(attempt: $0, policy: policy) } == [2, 4, 8, 16, 32, 64, 128, 256, 300, 300])
    }

    @Test func rangesAreInclusiveAndCarryTheHeaders() {
        let source = PlaybackSource(url: URL(string: "https://s.test/f")!, headers: ["X-Token": "t"])
        let request = TransferRequest(downloadID: "d", source: source, offset: 300, length: 300, allowsCellular: false).urlRequest
        #expect(request.value(forHTTPHeaderField: "Range") == "bytes=300-599")
        #expect(request.value(forHTTPHeaderField: "X-Token") == "t")
        #expect(!request.allowsCellularAccess)
        #expect(TransferRequest.parse(taskName: "abc-1|300")! == ("abc-1", 300))
    }
}
