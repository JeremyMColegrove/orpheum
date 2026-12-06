import Foundation
import MediaCore
import os

/// Chooses how to reach a server: probe every connection's `/identity` in parallel, then prefer
/// local, then remote by measured latency, with relay last.
///
/// A connection counts only if it answers with the server's own machine identifier, so a reused
/// LAN address can't connect us to the wrong server by accident. That check is not
/// authentication: `/identity` needs no token and the identifier isn't secret. So plain-HTTP
/// connections are skipped unless `allowInsecure` is set; over HTTPS (`*.plex.direct`) the
/// certificate proves who answered before any token is sent.
///
/// Local connections advertised by Plex are not always reachable (e.g. a server in Docker
/// advertising its container address), so nothing is assumed: everything is probed. Once a
/// remote connection answers, the others get `grace` longer to do better, rather than the whole
/// timeout.
struct ServerConnector: Sendable {
    let session: URLSession
    let client: ClientInfo
    let timeout: TimeInterval
    let grace: Duration
    let allowInsecure: Bool

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "PlexKit.Connect")

    init(client: ClientInfo, session: URLSession = .shared, timeout: TimeInterval = 3,
         grace: Duration = .milliseconds(300), allowInsecure: Bool = false) {
        self.client = client
        self.session = session
        self.timeout = timeout
        self.grace = grace
        self.allowInsecure = allowInsecure
    }

    private enum Event: Sendable {
        case probed(Result<ServerConnection, MediaError>)
        case graceOver
    }

    func connect(to server: MediaServer) async throws -> ServerConnection {
        let candidates = server.connections.filter { allowInsecure || !$0.isInsecure }
        let (reachable, failures) = await withTaskGroup(of: Event.self) { group -> ([ServerConnection], [MediaError]) in
            for connection in candidates {
                group.addTask { .probed(await probe(connection, of: server)) }
            }
            var pending = candidates.count
            var results: [ServerConnection] = []
            var failures: [MediaError] = []
            var graceStarted = false
            defer { group.cancelAll() }
            while pending > 0, let event = await group.next() {
                switch event {
                case .graceOver:
                    return (results, failures)
                case let .probed(.failure(error)):
                    pending -= 1
                    failures.append(error)
                case let .probed(.success(result)):
                    pending -= 1
                    // Nothing beats a working local connection.
                    if result.kind == .local { return ([result], failures) }
                    results.append(result)
                    if result.kind == .remote, !graceStarted {
                        graceStarted = true
                        group.addTask { [grace] in
                            try? await Task.sleep(for: grace)
                            return .graceOver
                        }
                    }
                }
            }
            return (results, failures)
        }
        // Cancelled by the caller: say so, rather than blaming the server.
        try Task.checkCancellation()
        guard let best = Self.best(of: reachable) else {
            let error = Self.unreachable(failures)
            Self.logger.info("""
                No reachable connection (\(candidates.count) of \(server.connections.count) tried): \
                \(failures.map(\.diagnosticCode).joined(separator: ","), privacy: .public) → \(error.diagnosticCode, privacy: .public)
                """)
            throw error
        }
        Self.logger.debug("Connected via \(String(describing: best.kind), privacy: .public) in \(best.latency, privacy: .public)")
        return best
    }

    /// Local, then remote, then relay; within a kind, the fastest.
    static func best(of candidates: [ServerConnection]) -> ServerConnection? {
        candidates.min { ($0.kind, $0.latency) < ($1.kind, $1.latency) }
    }

    /// Why no connection worked, as precisely as every attempt agrees on. When every address
    /// failed the same way (all offline, all timed out, all TLS) that's the cause the user can act
    /// on; mixed or other failures stay `serverUnreachable`. No candidates at all (only insecure
    /// ones, skipped) is also unreachable.
    static func unreachable(_ failures: [MediaError]) -> MediaError {
        guard let first = failures.first, first.isConnectivity, failures.allSatisfy({ $0 == first }) else {
            return .serverUnreachable
        }
        return first
    }

    func probe(_ connection: MediaServer.Connection, of server: MediaServer) async -> Result<ServerConnection, MediaError> {
        let http = PlexHTTPClient(session: session, client: client)
        let request = PlexRequest(baseURL: connection.uri, path: "identity", timeout: timeout)
        let clock = ContinuousClock()
        let start = clock.now
        do {
            let identity = try await http.decode(ContainerResponse<IdentityDTO>.self, from: request, using: JSONDecoder())
            // Another server answered at this address (a reused LAN address): not ours to use.
            guard identity.MediaContainer.machineIdentifier == server.id else { return .failure(.serverUnreachable) }
            let kind: ServerConnection.Kind = connection.relay ? .relay : connection.local ? .local : .remote
            return .success(ServerConnection(server: server, baseURL: connection.uri, kind: kind, latency: clock.now - start))
        } catch {
            return .failure(error as? MediaError ?? .serverUnreachable)
        }
    }
}
