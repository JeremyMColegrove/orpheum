import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
@testable import DesignSystem

/// Answers every request with a small PNG, counting them.
final class StubImageServer: URLProtocol {
    static let requests = Mutex<[URL]>([])
    static let png = makePNG()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.requests.withLock { $0.append(url) }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
        client?.urlProtocol(self, didLoad: Self.png)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func count(_ host: String) -> Int { requests.withLock { $0.filter { $0.host == host }.count } }
}

func makePNG(width: Int = 8, height: Int = 8) -> Data {
    let data = NSMutableData()
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return Data() }
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

@Suite struct ImagePipelineTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("images-\(UUID().uuidString)")

    func pipeline() -> ImagePipeline {
        ImagePipeline(folder: folder, diskCapacity: 1 << 20, memoryCostLimit: 1 << 20, protocolClasses: [StubImageServer.self])
    }

    /// The fetch URL changes with the connection (and holds a credential); the address doesn't, so
    /// what was fetched once loads from disk with the server gone.
    @Test func anAddressIsFetchedOnceThenLoadsFromDiskWithoutItsSource() async throws {
        let host = "server-\(UUID().uuidString).test"
        let address = try #require(URL(string: "test-image:/?image=poster"))
        let first = pipeline()
        first.setResolver(forScheme: "test-image") { _ in URL(string: "https://\(host)/photo?token=secret") }
        #expect(await first.image(for: address, maxPixelSize: 8) != nil)
        #expect(StubImageServer.count(host) == 1)

        let relaunched = pipeline()
        relaunched.setResolver(forScheme: "test-image") { _ in nil }
        #expect(await relaunched.image(for: address, maxPixelSize: 4) != nil)
        #expect(StubImageServer.count(host) == 1)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(names == [ImageDiskCache.fileName(address.absoluteString)])
    }

    @Test func anAddressNothingResolvesIsNoImage() async throws {
        let pipeline = pipeline()
        #expect(await pipeline.image(for: try #require(URL(string: "unknown-image:/?image=a")), maxPixelSize: 8) == nil)
        pipeline.setResolver(forScheme: "test-image") { _ in nil }
        #expect(await pipeline.image(for: try #require(URL(string: "test-image:/?image=a")), maxPixelSize: 8) == nil)
    }

    /// A download's own copy is read where it is, not copied into the cache.
    @Test func aFileSourceIsReadInPlace() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("kept.png")
        try makePNG().write(to: file)
        let pipeline = pipeline()
        pipeline.setResolver(forScheme: "test-image") { _ in file }
        #expect(await pipeline.image(for: try #require(URL(string: "test-image:/?image=kept")), maxPixelSize: 8) != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["kept.png"])
    }

    @Test func removeAllForgetsEveryImage() async throws {
        let host = "server-\(UUID().uuidString).test"
        let address = try #require(URL(string: "test-image:/?image=gone"))
        let pipeline = pipeline()
        pipeline.setResolver(forScheme: "test-image") { _ in URL(string: "https://\(host)/photo") }
        #expect(await pipeline.image(for: address, maxPixelSize: 8) != nil)
        await pipeline.removeAll()
        #expect(pipeline.cachedImage(for: address, maxPixelSize: 8) == nil)
        #expect(await pipeline.image(for: address, maxPixelSize: 8) != nil)
        #expect(StubImageServer.count(host) == 2)
    }
}

@Suite struct ImageDiskCacheTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("disk-\(UUID().uuidString)")

    @Test func keepsBytesByKey() {
        let cache = ImageDiskCache(folder: folder, capacity: 1 << 20)
        #expect(cache.data(for: "a") == nil)
        cache.store(Data([1, 2, 3]), for: "a")
        #expect(cache.data(for: "a") == Data([1, 2, 3]))
        #expect(cache.data(for: "b") == nil)
    }

    /// Over capacity, the least recently used go first, down to three quarters of it.
    @Test func trimmingDropsTheOldestFirst() throws {
        let cache = ImageDiskCache(folder: folder, capacity: 100 * 1024)
        let chunk = Data(repeating: 7, count: 30 * 1024)
        for (index, key) in ["old", "middle", "new", "newest"].enumerated() {
            cache.store(chunk, for: key)
            let date = Date(timeIntervalSinceNow: Double(index - 10) * 3600)
            try FileManager.default.setAttributes([.modificationDate: date],
                                                  ofItemAtPath: folder.appendingPathComponent(ImageDiskCache.fileName(key)).path)
        }
        cache.trim()
        #expect(cache.data(for: "old") == nil)
        #expect(cache.data(for: "newest") != nil)
        #expect(cache.data(for: "new") != nil)
    }
}
