import Foundation
import MediaCore
import os

/// Downloads an HTTP file ahead of the reader into a bounded ring file on disk, so the native
/// engine has minutes of buffer instead of seconds (as mpv's cache does), and measures the real
/// download speed for quality decisions.
///
/// One contiguous window of the file is kept: `[windowStart, windowEnd)`. Downloading pauses when
/// it is `capacity - backReserve` bytes ahead of the reader and resumes as the reader catches up;
/// what is behind the reader stays until overwritten, so short seeks back are instant. A read
/// outside the window (a seek) restarts the download there with a `Range` request.
///
/// Thread-safe. `read`/`seek` block (the demux thread); downloads arrive on URLSession's queue.
final class ReadAheadCache: NSObject, @unchecked Sendable {
    enum CacheError: Error, Equatable {
        case network(String)
        /// The cache file couldn't be written (usually: the device is out of space).
        case diskWrite(String)
        case stopped
    }

    let url: URL
    let capacity: Int
    /// Kept behind the reader before the download pauses (for seeks back).
    let backReserve: Int
    /// A read this far past the downloaded end waits for the download instead of restarting it.
    let waitGap: Int
    /// No progress this long while a read waits → a network error.
    let stallTimeout: TimeInterval
    /// While held, downloading stops this far ahead of the reader.
    let heldLead: Int

    private let headers: [String: String]
    private let condition = NSCondition()
    private var session: URLSession!
    private let fd: Int32
    private let fileURL: URL

    // All below: with `condition` held.
    private var windowStart: Int64 = 0
    private var windowEnd: Int64 = 0
    /// Where the next read starts (AVIO's position).
    private var position: Int64 = 0
    private(set) var contentLength: Int64?
    private var task: URLSessionDataTask?
    /// Bumped on every new request; data from an older task is dropped.
    private var generation = 0
    private var paused = false
    /// Reading ahead is held (another stream is opening and needs the bandwidth); reads that
    /// need data still download it.
    private var held = false
    private var failure: CacheError?
    private var stopped = false
    private var retries = 0
    private var lastProgress = Date()
    // Speed: bytes over the current one-second bucket, smoothed.
    private var bucketStart = Date()
    private var bucketBytes = 0
    private var smoothedSpeed: Double?
    private var totalBytes = 0

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "PlaybackKit.Cache")

    /// Ring files live here; each cache removes its own on `close`.
    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("PlaybackCache", isDirectory: true)
    }

    /// A disk budget per platform: 1 GB on the Mac, 512 MB elsewhere (tvOS storage is small and purgeable).
    static var defaultCapacity: Int {
        #if os(macOS)
        1 << 30
        #else
        512 << 20
        #endif
    }

    init(url: URL, headers: [String: String] = [:], capacity: Int = ReadAheadCache.defaultCapacity,
         configuration: URLSessionConfiguration = .default, stallTimeout: TimeInterval = 20,
         heldLead: Int? = nil) throws {
        self.url = url
        self.headers = headers
        self.capacity = max(capacity, 4 << 20)
        backReserve = min(self.capacity / 8, 64 << 20)
        waitGap = min(self.capacity / 4, 8 << 20)
        self.stallTimeout = stallTimeout
        self.heldLead = heldLead ?? waitGap
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        fileURL = Self.directory.appendingPathComponent(UUID().uuidString)
        fd = Darwin.open(fileURL.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw CacheError.network("can't create the cache file") }
        super.init()
        let configuration = configuration
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    deinit {
        Darwin.close(fd)
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Stops downloading and wakes any waiting read (which then fails with `.stopped`).
    func close() {
        condition.withLock {
            stopped = true
            task?.cancel()
            task = nil
            condition.broadcast()
        }
        session.invalidateAndCancel()
    }

    // MARK: Reading (AVIO)

    /// Fills `buffer` from the current position; 0 means the end of the file. Blocks until data
    /// arrives. `shouldStop` is polled (the engine's interrupt).
    func read(into buffer: UnsafeMutableRawPointer, count: Int, shouldStop: () -> Bool = { false }) throws -> Int {
        condition.lock()
        defer { condition.unlock() }
        if stopped { throw CacheError.stopped }
        if task == nil, !paused, failure == nil, windowStart == windowEnd { startDownload(at: position) }
        lastProgress = Date()
        while true {
            if stopped || shouldStop() { throw CacheError.stopped }
            if let failure { throw failure }
            if let length = contentLength, position >= length { return 0 }
            if position >= windowStart, position < windowEnd {
                let available = Int(min(Int64(count), windowEnd - position))
                try copy(from: position, count: available, into: buffer)
                position += Int64(available)
                resumeIfNeeded()
                return available
            }
            let ahead = position - windowEnd
            if position < windowStart || ahead > Int64(waitGap) || (task == nil && !paused && !held) {
                startDownload(at: position)
            } else if paused || (held && task == nil) {
                paused = false
                startDownload(at: windowEnd, keepingWindow: true)
            }
            if Date().timeIntervalSince(lastProgress) > stallTimeout {
                throw CacheError.network("no data for \(Int(stallTimeout)) s")
            }
            condition.wait(until: Date().addingTimeInterval(0.1))
        }
    }

    /// AVIO seek. `whence` SEEK_SET/SEEK_CUR/SEEK_END; returns the new position, or -1.
    func seek(to offset: Int64, whence: Int32) -> Int64 {
        condition.withLock {
            let target: Int64
            switch whence {
            case SEEK_SET: target = offset
            case SEEK_CUR: target = position + offset
            case SEEK_END:
                guard let length = contentLength else { return -1 }
                target = length + offset
            default: return -1
            }
            guard target >= 0 else { return -1 }
            position = target
            return target
        }
    }

    /// The file's size: known once the first response arrived (waits up to `timeout` for it).
    func size(timeout: TimeInterval = 15) -> Int64? {
        condition.lock()
        defer { condition.unlock() }
        if task == nil, contentLength == nil, failure == nil { startDownload(at: position) }
        let deadline = Date().addingTimeInterval(timeout)
        while contentLength == nil, failure == nil, !stopped, Date() < deadline {
            condition.wait(until: Date().addingTimeInterval(0.1))
        }
        return contentLength
    }

    /// Holds or resumes reading ahead.
    func setHeld(_ held: Bool) {
        condition.withLock {
            guard self.held != held else { return }
            self.held = held
            if held {
                task?.cancel()
                task = nil
                generation += 1
            } else if task == nil, !paused, failure == nil, !stopped {
                startDownload(at: windowEnd, keepingWindow: true)
            }
        }
    }

    // MARK: State for the engine

    /// Downloaded bytes ahead of the reader.
    var bytesAhead: Int64 {
        condition.withLock { position >= windowStart && position <= windowEnd ? windowEnd - position : 0 }
    }

    /// Bits per second the download runs at (smoothed); nil before a second of data.
    var downloadSpeed: Double? { condition.withLock { smoothedSpeed } }

    /// Downloading is paused because the cache holds all it may ahead of the reader.
    var isFull: Bool { condition.withLock { paused } }

    /// The whole file is downloaded up to its end.
    var reachedEnd: Bool { condition.withLock { contentLength.map { windowEnd >= $0 } ?? false } }

    var bytesDownloaded: Int { condition.withLock { totalBytes } }

    /// At the current download speed, the rest of the file arrives before playback (at the file's
    /// average rate over `duration`) catches up with the download, with a fifth of the time and
    /// `margin` seconds to spare. If both rates held, the download would then stay ahead to the
    /// end. True when the file is downloaded, or its size or duration is unknown; false until a
    /// speed is measured.
    func keepsUp(duration: TimeInterval?, margin: TimeInterval) -> Bool {
        condition.withLock {
            guard let length = contentLength, length > 0, let duration, duration > 0 else { return true }
            if windowEnd >= length { return true }
            // The reader is outside the window (a seek): it waits for a new download.
            guard position >= windowStart, position <= windowEnd else { return false }
            guard let speed = smoothedSpeed ?? measuredSpeed(), speed > 0 else { return false }
            let downloadTime = Double(length - windowEnd) * 8 / speed
            // From the reader's position, which is a little ahead of playback: errs on waiting.
            let playTime = Double(length - position) / (Double(length) / duration)
            return downloadTime * 1.2 + margin <= playTime
        }
    }

    // MARK: Ring file (with the lock held)

    private func copy(from offset: Int64, count: Int, into buffer: UnsafeMutableRawPointer) throws {
        var done = 0
        while done < count {
            let ring = Int((offset + Int64(done)) % Int64(capacity))
            let chunk = min(count - done, capacity - ring)
            let result = pread(fd, buffer + done, chunk, off_t(ring))
            guard result > 0 else { throw CacheError.network("cache read failed") }
            done += result
        }
    }

    /// Writes `data` into the ring; nil when all of it went in, else why not (errno's text).
    private func write(_ data: Data, at offset: Int64) -> String? {
        data.withUnsafeBytes { raw -> String? in
            guard let base = raw.baseAddress else { return nil }
            var done = 0
            while done < data.count {
                let ring = Int((offset + Int64(done)) % Int64(capacity))
                let chunk = min(data.count - done, capacity - ring)
                let result = pwrite(fd, base + done, chunk, off_t(ring))
                guard result > 0 else { return result < 0 ? String(cString: strerror(errno)) : "nothing written" }
                done += result
            }
            return nil
        }
    }

    // MARK: Downloading (with the lock held)

    private func startDownload(at offset: Int64, keepingWindow: Bool = false) {
        // A closed cache's session is invalidated: making a task there would raise an exception.
        guard !stopped else { return }
        task?.cancel()
        generation += 1
        paused = false
        if !keepingWindow {
            windowStart = offset
            windowEnd = offset
        }
        if let length = contentLength, windowEnd >= length {
            task = nil
            return
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("bytes=\(windowEnd)-", forHTTPHeaderField: "Range")
        let task = session.dataTask(with: request)
        task.taskDescription = String(generation)
        self.task = task
        lastProgress = Date()
        task.resume()
    }

    private func pauseIfFull() {
        guard windowEnd - position >= Int64(capacity - backReserve), let task else { return }
        task.cancel()
        self.task = nil
        generation += 1
        paused = true
        smoothedSpeed = smoothedSpeed ?? measuredSpeed()
    }

    private func resumeIfNeeded() {
        guard paused, windowEnd - position < Int64(capacity - backReserve - capacity / 16) else { return }
        paused = false
        startDownload(at: windowEnd, keepingWindow: true)
    }

    private func measuredSpeed() -> Double? {
        let elapsed = Date().timeIntervalSince(bucketStart)
        return elapsed > 0.2 ? Double(bucketBytes) * 8 / elapsed : nil
    }

    private func record(_ bytes: Int) {
        totalBytes += bytes
        bucketBytes += bytes
        let elapsed = Date().timeIntervalSince(bucketStart)
        if elapsed >= 1 {
            let speed = Double(bucketBytes) * 8 / elapsed
            smoothedSpeed = smoothedSpeed.map { $0 * 0.7 + speed * 0.3 } ?? speed
            bucketStart = Date()
            bucketBytes = 0
        }
    }
}

extension ReadAheadCache: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        condition.lock()
        defer { condition.unlock() }
        guard dataTask.taskDescription == String(generation), let http = response as? HTTPURLResponse else {
            return completionHandler(.cancel)
        }
        switch http.statusCode {
        case 206:
            if let range = http.value(forHTTPHeaderField: "Content-Range"), let total = range.split(separator: "/").last.flatMap({ Int64($0) }) {
                contentLength = total
            }
        case 200:
            // The whole file from 0: only usable when we asked from the start.
            if windowEnd != 0 {
                failure = .network("the server doesn't support range requests")
                condition.broadcast()
                return completionHandler(.cancel)
            }
            if http.expectedContentLength > 0 { contentLength = http.expectedContentLength }
        case 416:
            contentLength = contentLength ?? windowEnd
            condition.broadcast()
            return completionHandler(.cancel)
        default:
            failure = .network("HTTP \(http.statusCode)")
            condition.broadcast()
            return completionHandler(.cancel)
        }
        bucketStart = Date()
        bucketBytes = 0
        retries = 0
        condition.broadcast()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        condition.withLock {
            guard dataTask.taskDescription == String(generation), !stopped else { return }
            // A failed write must not move the window on: the reader would get whatever stale bytes
            // were in the ring there. Stop instead; playback fails and can be tried again.
            if let problem = write(data, at: windowEnd) {
                Self.logger.error("Read-ahead cache write failed: \(problem, privacy: .public)")
                if failure == nil { failure = .diskWrite(problem) }
                task?.cancel()
                task = nil
                generation += 1
                condition.broadcast()
                return
            }
            windowEnd += Int64(data.count)
            windowStart = max(windowStart, windowEnd - Int64(capacity))
            lastProgress = Date()
            record(data.count)
            pauseIfFull()
            if held, windowEnd - position >= Int64(heldLead), let task {
                task.cancel()
                self.task = nil
                generation += 1
            }
            condition.broadcast()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        condition.withLock {
            guard task.taskDescription == String(generation), !stopped else { return }
            self.task = nil
            if let length = contentLength, windowEnd >= length {
                condition.broadcast()
                return
            }
            // Dropped mid-file: reconnect where we stopped, a few times. The first time at once (some
            // proxies cut long streams routinely, and a reader near the edge can't wait); then back off.
            if retries < 4, failure == nil {
                retries += 1
                Self.logger.info("Download interrupted (\(error.map { String(describing: $0) } ?? "ended early", privacy: .public)); reconnecting")
                let delay = Double(retries - 1) * 0.5
                let generation = generation
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self else { return }
                    self.condition.withLock {
                        guard self.generation == generation, !self.stopped, self.task == nil, !self.paused, !self.held else { return }
                        self.startDownload(at: self.windowEnd, keepingWindow: true)
                    }
                }
            } else if failure == nil {
                failure = .network(error.map { String(describing: $0) } ?? "the download ended early")
            }
            condition.broadcast()
        }
    }
}
