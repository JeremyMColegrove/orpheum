import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import os

/// Loads artwork: memory cache, then a disk cache, then the source. Images are decoded and
/// downsampled off the main thread, so a scrolling grid of thousands of posters only ever holds
/// screen-sized bitmaps. Requests for the same URL share one load.
///
/// A URL is the image's identity in both caches. A scheme with a resolver (`setResolver`) is a
/// stable address that the resolver turns into where to fetch from, only on a miss: a server's
/// fetch URL changes with the connection and holds a credential, so it is never a cache key.
/// A file source (a download's own copy) is read in place, never copied into the cache.
///
/// Image URLs may carry a server credential in their query: they are never logged.
public actor ImagePipeline {
    public static let shared = ImagePipeline()

    /// Where to fetch an address from; nil when it can't be fetched now.
    public typealias Resolver = @Sendable (URL) async -> URL?

    private let session: URLSession
    private let disk: ImageDiskCache
    private let resolvers = Mutex<[String: Resolver]>([:])
    // NSCache is thread-safe.
    private nonisolated(unsafe) let memory = NSCache<NSString, CGImageBox>()
    /// A download and decode, shared by everyone asking for the same image. Cancelled when the
    /// last of them stops waiting (a poster scrolled away), so a fast scroll through a grid doesn't
    /// leave a queue of loads ahead of the posters now on screen.
    private struct Load {
        let task: Task<CGImage?, Never>
        var waiters: Int
    }
    private var inFlight: [String: Load] = [:]
    private static let logger = Logger(subsystem: "app.orpheum", category: "DesignSystem.Images")

    public init(diskCapacity: Int = 512 * 1024 * 1024, memoryCostLimit: Int = 256 * 1024 * 1024) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.init(folder: caches.appendingPathComponent("Images", isDirectory: true), diskCapacity: diskCapacity,
                  memoryCostLimit: memoryCostLimit, protocolClasses: nil)
        // An HTTP cache keyed by fetch URLs, credentials included, that nothing reads.
        let legacy = caches.appendingPathComponent("Artwork", isDirectory: true)
        Task.detached(priority: .background) { try? FileManager.default.removeItem(at: legacy) }
    }

    /// `protocolClasses` stand in for the network in tests.
    init(folder: URL, diskCapacity: Int, memoryCostLimit: Int, protocolClasses: [AnyClass]?) {
        let configuration = URLSessionConfiguration.default
        // The disk cache below keeps the bytes; an HTTP cache would key them by fetch URL.
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 6
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        session = URLSession(configuration: configuration)
        disk = ImageDiskCache(folder: folder, capacity: diskCapacity)
        memory.totalCostLimit = memoryCostLimit
        let disk = disk
        Task.detached(priority: .background) { disk.trim() }
    }

    /// Makes URLs with `scheme` addresses that `resolver` turns into where to fetch from (nil
    /// removes it: those addresses then load from the caches only).
    public nonisolated func setResolver(forScheme scheme: String, _ resolver: Resolver?) {
        resolvers.withLock { $0[scheme.lowercased()] = resolver }
    }

    /// Forgets every cached image (sign-out).
    public func removeAll() async {
        memory.removeAllObjects()
        let disk = disk
        await Task.detached(priority: .utility) { disk.removeAll() }.value
    }

    /// The image at `url`, scaled so its longer side is at most `maxPixelSize`; nil if it can't be loaded.
    public func image(for url: URL, maxPixelSize: Int) async -> CGImage? {
        await image(for: url, maxPixelSize: maxPixelSize, priority: .userInitiated)
    }

    private func image(for url: URL, maxPixelSize: Int, priority: TaskPriority) async -> CGImage? {
        let key = Self.key(url, maxPixelSize)
        if let cached = memory.object(forKey: key as NSString) { return cached.image }
        let task: Task<CGImage?, Never>
        if var load = inFlight[key] {
            load.waiters += 1
            inFlight[key] = load
            task = load.task
        } else {
            let session = session, disk = disk
            let resolver = url.scheme.flatMap { scheme in resolvers.withLock { $0[scheme.lowercased()] } }
            // Waiting on it from a higher priority (a poster on screen after its prefetch) raises it.
            task = Task.detached(priority: priority) { () -> CGImage? in
                do {
                    guard let data = try await Self.data(for: url, session: session, disk: disk, resolver: resolver) else { return nil }
                    try Task.checkCancellation()
                    // ImageIO makes concurrent decodes wait on each other: a prefetch decoding at
                    // utility would hold up an on-screen poster waiting behind it (a priority
                    // inversion). So every decode runs at one priority; only the download is low.
                    if priority >= .userInitiated { return Self.decode(data, maxPixelSize: maxPixelSize) }
                    return await Task.detached(priority: .userInitiated) {
                        Self.decode(data, maxPixelSize: maxPixelSize)
                    }.value
                } catch {
                    return nil
                }
            }
            inFlight[key] = Load(task: task, waiters: 1)
        }
        let image = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.stopWaiting(key, task) }
        }
        if inFlight[key]?.task == task { inFlight[key] = nil }
        if let image { memory.setObject(CGImageBox(image), forKey: key as NSString, cost: image.bytesPerRow * image.height) }
        return image
    }

    /// One waiter for `task` was cancelled; the last one cancels the load.
    private func stopWaiting(_ key: String, _ task: Task<CGImage?, Never>) {
        guard var load = inFlight[key], load.task == task else { return }
        load.waiters -= 1
        if load.waiters > 0 { return inFlight[key] = load }
        inFlight[key] = nil
        task.cancel()
    }

    /// Starts loading `url` into the memory cache (hero artwork before it shows). Low priority: it
    /// never holds up an image that is on screen.
    public nonisolated func prefetch(_ url: URL, maxPixelSize: Int) {
        guard cachedImage(for: url, maxPixelSize: maxPixelSize) == nil else { return }
        Task(priority: .utility) { _ = await self.image(for: url, maxPixelSize: maxPixelSize, priority: .utility) }
    }

    /// The memory-cached image, without waiting (to draw a cached poster in the first frame).
    public nonisolated func cachedImage(for url: URL, maxPixelSize: Int) -> CGImage? {
        memory.object(forKey: Self.key(url, maxPixelSize) as NSString)?.image
    }

    /// The image's bytes: from the disk cache, else from its source (kept for next time).
    private static func data(for url: URL, session: URLSession, disk: ImageDiskCache, resolver: Resolver?) async throws -> Data? {
        if url.isFileURL { return try Data(contentsOf: url) }
        let key = url.absoluteString
        if let cached = disk.data(for: key) { return cached }
        let source: URL
        switch url.scheme?.lowercased() {
        case "http", "https":
            source = url
        default:
            guard let resolver, let resolved = await resolver(url) else { return nil }
            try Task.checkCancellation()
            if resolved.isFileURL { return try Data(contentsOf: resolved) }
            source = resolved
        }
        let (data, response) = try await session.data(from: source)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        disk.store(data, for: key)
        return data
    }

    /// Cheap enough for view bodies, which ask for cached images on every redraw.
    private nonisolated static func key(_ url: URL, _ maxPixelSize: Int) -> String {
        "\(maxPixelSize)|\(url.absoluteString)"
    }

    static func decode(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// NSCache needs a class.
final class CGImageBox: @unchecked Sendable {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}
