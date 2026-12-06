import Foundation
import MediaCore
import Testing
@testable import LibraryStore

@Suite struct DownloadStoreTests {
    static func record(_ key: String, at seconds: TimeInterval, status: DownloadStatus = .queued) -> DownloadRecord {
        var item = MediaItem(id: ItemID(serverID: "s1", key: key), type: .movie, title: "Movie \(key)")
        var version = MediaVersion(id: "v\(key)")
        version.parts = [MediaPart(id: "p\(key)", key: "/parts/\(key)")]
        item.media = [version]
        return DownloadRecord(id: "d\(key)", detail: MediaItemDetail(item: item), partID: "p\(key)", status: status,
                              createdAt: Date(timeIntervalSince1970: seconds))
    }

    @Test func savesAndReadsBackOldestFirst() async throws {
        let store = try DownloadStore.inMemory()
        try await store.save([Self.record("2", at: 20), Self.record("1", at: 10)])
        let all = try await store.all()
        #expect(all.map(\.id) == ["d1", "d2"])
        #expect(all.first?.part?.key == "/parts/1")
    }

    @Test func savingAgainReplacesTheRecord() async throws {
        let store = try DownloadStore.inMemory()
        var record = Self.record("1", at: 10)
        try await store.save(record)
        record.status = .failed(DownloadFailure(code: "DL-404", message: "Gone"))
        record.bytesWritten = 42
        try await store.save(record)
        let all = try await store.all()
        #expect(all == [record])
    }

    @Test func everyStatusRoundTrips() async throws {
        let store = try DownloadStore.inMemory()
        let statuses: [DownloadStatus] = [.queued, .converting(progress: 0.4), .downloading, .waiting(.wifi), .paused,
                                          .completed, .failed(DownloadFailure(code: "X", message: "Y")), .removed]
        try await store.save(statuses.enumerated().map { Self.record("\($0)", at: Double($0), status: $1) })
        #expect(try await store.all().map(\.status) == statuses)
    }

    @Test func deletesAndErases() async throws {
        let store = try DownloadStore.inMemory()
        try await store.save([Self.record("1", at: 1), Self.record("2", at: 2), Self.record("3", at: 3)])
        try await store.delete(["d2"])
        #expect(try await store.all().map(\.id) == ["d1", "d3"])
        try await store.eraseAll()
        #expect(try await store.all().isEmpty)
    }

    @Test func survivesReopeningFromDisk() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("downloads-\(UUID().uuidString)/downloads.sqlite")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try await DownloadStore.open(at: url).save(Self.record("1", at: 1))
        #expect(try await DownloadStore.open(at: url).all().map(\.id) == ["d1"])
    }
}
