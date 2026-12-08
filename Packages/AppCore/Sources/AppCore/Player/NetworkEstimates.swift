import Foundation
import MediaCore
import Network
import os
import Synchronization

/// How fast each server's connection is, kept between titles so a new one starts on a stream the
/// connection carries (Auto quality). Fed by what the players measure while playing; a short
/// download before playing fills a missing one. Forgotten after 30 minutes, or when this device's
/// network changes (Wi-Fi to wired, a VPN, another network).
@MainActor
final class NetworkEstimates {
    struct Entry: Equatable {
        var bitsPerSecond: Double
        var measuredAt: Date
    }

    static let lifetime: TimeInterval = 30 * 60
    private(set) var entries: [String: Entry] = [:]
    private let now: () -> Date
    private var monitor: NWPathMonitor?
    private var lastPath: String?
    nonisolated private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Network")

    init(now: @escaping () -> Date = Date.init, watchesNetwork: Bool = true) {
        self.now = now
        guard watchesNetwork else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = Self.signature(of: path)
            let reachable = path.status == .satisfied
            let expensive = path.isExpensive, constrained = path.isConstrained
            Task { @MainActor in
                self?.pathChanged(to: signature, reachable: reachable, expensive: expensive, constrained: constrained)
            }
        }
        monitor.start(queue: DispatchQueue(label: "app.orpheum.network-path"))
        self.monitor = monitor
    }

    deinit { monitor?.cancel() }

    /// Bits per second to `server`, if measured recently on this network.
    func estimate(for server: String) -> Double? {
        guard let entry = entries[server], now().timeIntervalSince(entry.measuredAt) < Self.lifetime else { return nil }
        return entry.bitsPerSecond
    }

    /// A measurement; recent ones are averaged with it, so one odd reading moves it only halfway.
    func record(_ bitsPerSecond: Double, for server: String) {
        guard bitsPerSecond.isFinite, bitsPerSecond > 0 else { return }
        let value = estimate(for: server).map { ($0 + bitsPerSecond) / 2 } ?? bitsPerSecond
        entries[server] = Entry(bitsPerSecond: value, measuredAt: now())
    }

    /// Told when the device moves to another network, or loses or regains one (not on the first
    /// reading): whether any network is left.
    var onChange: (@MainActor (_ reachable: Bool) -> Void)?

    /// The network is cellular or a personal hotspot (data may cost).
    private(set) var isExpensive = false
    /// Low Data Mode is on: nothing optional goes over the network.
    private(set) var isConstrained = false

    /// Others told of each change of network, like `onChange` (`ConnectionWatch`).
    private var listeners: [UUID: @MainActor () -> Void] = [:]

    func addListener(_ listener: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        listeners[id] = listener
        return id
    }

    func removeListener(_ id: UUID) { listeners[id] = nil }

    /// Another network: every estimate is about the old one.
    func pathChanged(to signature: String, reachable: Bool = true, expensive: Bool = false, constrained: Bool = false) {
        isExpensive = expensive
        isConstrained = constrained
        defer { lastPath = signature }
        guard let lastPath, lastPath != signature else { return }
        Self.logger.info("Network changed; forgetting connection speeds")
        entries = [:]
        onChange?(reachable)
        for listener in listeners.values { listener() }
    }

    nonisolated static func signature(of path: NWPath) -> String {
        let interfaces = path.availableInterfaces.map { "\($0.type)-\($0.name)" }.joined(separator: ",")
        return "\(path.status)|\(interfaces)"
    }

    /// Downloads the start of `source` and returns the speed (bits per second). Done after `bytes`,
    /// and never longer than `seconds` in all, connecting included: a slow or stalling connection
    /// is cut off on time, not waited for.
    ///
    /// Cut off with no more than `minimumSample` received, the connection is too slow to measure
    /// properly: the speed is what arrived over the whole time (0 when nothing did), so playback
    /// starts low. nil only when the check couldn't run (the request failed).
    nonisolated static func measure(_ source: PlaybackSource, seconds: TimeInterval = 2, bytes: Int = 8 << 20,
                                    minimumSample: Int = 65_536, session: URLSession = .shared) async -> Double? {
        var request = URLRequest(url: source.url, timeoutInterval: seconds)
        for (name, value) in source.headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("bytes=0-\(bytes - 1)", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        // Counted from the first answer, so the speed is the transfer's, not the connection setup's.
        let progress = Mutex<(started: Date?, received: Int)>((nil, 0))
        let download = Task {
            let (stream, response) = try await session.bytes(for: request)
            defer { stream.task.cancel() }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            progress.withLock { $0.started = Date() }
            var received = 0
            for try await _ in stream {
                received += 1
                // Published every KB, so a cut-off loses at most that much (it matters on a trickle).
                if received & 1_023 == 0 { progress.withLock { $0.received = received } }
                if received >= bytes { break }
            }
            progress.withLock { $0.received = received }
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(seconds))
            download.cancel()
        }
        let result = await download.result
        deadline.cancel()
        let (started, received) = progress.withLock { $0 }
        if received <= minimumSample {
            switch result {
            case .success:
                return nil   // the whole file was that small: nothing to judge by
            case let .failure(error) where !isCutOff(error):
                logger.info("Speed check failed: \(String(describing: error), privacy: .public)")
                return nil
            case .failure:
                logger.info("Speed check: only \(received) bytes in \(seconds) s")
                return Double(received) * 8 / seconds
            }
        }
        guard let started else { return nil }
        let elapsed = max(Date().timeIntervalSince(started), 0.05)
        return Double(received) * 8 / elapsed
    }

    /// The check's time ran out (our deadline, or the request's own timeout), as opposed to a failure.
    nonisolated private static func isCutOff(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        let code = (error as? URLError)?.code
        return code == .cancelled || code == .timedOut
    }
}
