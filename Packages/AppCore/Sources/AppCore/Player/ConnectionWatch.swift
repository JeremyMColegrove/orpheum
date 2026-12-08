import Foundation
import MediaCore
import os

/// Keeps one server's connection current in the background while something needs it: a short
/// download now and then measures the speed (into `NetworkEstimates`), and a server that can't be
/// reached is tried again. Streams measure themselves while they play; this is for when nothing
/// does (a downloaded copy playing, say).
///
/// Probes back off while nothing changes (`Schedule`) and start over at once when the device's
/// network changes, the likeliest moment for things to get better. Nothing is downloaded in Low
/// Data Mode, and on cellular only when allowed, half as often.
@MainActor
final class ConnectionWatch {
    struct Schedule: Equatable {
        /// The first probe, and after each change of network.
        var first: TimeInterval = 30
        /// Doubling each time, up to this.
        var longest: TimeInterval = 300
    }

    /// What the watcher needs, asked before each round.
    struct Needs {
        /// The server should be reached (it is wanted and the play started without it).
        var server: @MainActor () -> Bool
        /// A current speed is wanted.
        var speed: @MainActor () -> Bool
    }

    let serverID: String
    private let estimates: NetworkEstimates
    private let schedule: Schedule
    private let measure: @Sendable (PlaybackSource) async -> Double?
    private let allowsCellular: @MainActor () -> Bool
    private var task: Task<Void, Never>?
    private var nap: Task<Void, Never>?
    private var listener: UUID?
    private var delay: TimeInterval
    /// Probes made (for tests and the log).
    private(set) var probes = 0

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.Network")

    init(serverID: String, estimates: NetworkEstimates, schedule: Schedule = Schedule(),
         allowsCellular: @escaping @MainActor () -> Bool,
         measure: @escaping @Sendable (PlaybackSource) async -> Double?) {
        self.serverID = serverID
        self.estimates = estimates
        self.schedule = schedule
        self.allowsCellular = allowsCellular
        self.measure = measure
        delay = schedule.first
    }

    /// Runs until `stop`.
    /// - Parameters:
    ///   - reconnect: tries to reach the server; true once it can be streamed from.
    ///   - source: what to download a piece of, to measure.
    func start(needs: Needs, reconnect: @escaping @MainActor () async -> Bool,
               source: @escaping @MainActor () async throws -> PlaybackSource) {
        stop()
        delay = schedule.first
        listener = estimates.addListener { [weak self] in self?.networkChanged() }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.sleep()
                guard !Task.isCancelled else { return }
                await self.round(needs: needs, reconnect: reconnect, source: source)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        nap?.cancel()
        if let listener { estimates.removeListener(listener) }
        listener = nil
    }

    /// Another network: the next round now, and the backing off starts over.
    func networkChanged() {
        delay = schedule.first
        nap?.cancel()
    }

    private func sleep() async {
        let seconds = delay * (estimates.isExpensive ? 2 : 1)
        let nap = Task<Void, Never> { try? await Task.sleep(for: .seconds(seconds)) }
        self.nap = nap
        await nap.value
    }

    /// One round: reach the server if it's wanted and missing, then measure if a speed is wanted
    /// and the network allows. Nothing wanted: look again after the first interval.
    func round(needs: Needs, reconnect: @MainActor () async -> Bool,
               source: @MainActor () async throws -> PlaybackSource) async {
        let wantsServer = needs.server(), wantsSpeed = needs.speed()
        guard wantsServer || wantsSpeed else {
            delay = schedule.first
            return
        }
        defer { delay = min(schedule.longest, delay * 2) }
        if wantsServer {
            guard await reconnect() else { return }
            Self.logger.info("The server can be reached again")
        }
        guard needs.speed(), mayDownload else { return }
        guard let source = try? await source(), let speed = await measure(source) else { return }
        probes += 1
        estimates.record(speed, for: serverID)
        Self.logger.info("Connection measured in the background: \(String(format: "%.1f Mbps", speed / 1_000_000), privacy: .public)")
    }

    /// Low Data Mode: never. Cellular: only when allowed.
    var mayDownload: Bool {
        !estimates.isConstrained && (!estimates.isExpensive || allowsCellular())
    }
}
