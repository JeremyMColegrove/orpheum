import Foundation

/// One answer from a fake.
struct FakePlexReply {
    var status: Int
    var body: Data
    var headers: [String: String]

    static func status(_ status: Int) -> FakePlexReply {
        FakePlexReply(status: status, body: Data(), headers: [:])
    }

    static func data(_ body: Data, status: Int = 200, contentType: String = "application/json") -> FakePlexReply {
        FakePlexReply(status: status, body: body, headers: ["Content-Type": contentType])
    }

    /// `object` is built from JSON values only (dictionaries, arrays, strings, numbers, booleans).
    static func json(_ object: Any, status: Int = 200) -> FakePlexReply {
        guard JSONSerialization.isValidJSONObject(object), let body = try? JSONSerialization.data(withJSONObject: object) else {
            return .status(500)
        }
        return .data(body, status: status)
    }
}

/// A request, read the way the fakes route it.
struct FakePlexCall {
    let method: String
    /// The path's segments: `/library/metadata/1` is `["library", "metadata", "1"]`.
    let path: [String]
    let query: [String: String]
    let token: String?
    /// From a `Range: bytes=a-b` header.
    let range: ClosedRange<Int>?

    init(_ request: URLRequest) {
        method = request.httpMethod ?? "GET"
        let url = request.url
        path = (url?.path ?? "").split(separator: "/").map(String.init)
        let items = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        token = request.value(forHTTPHeaderField: "X-Plex-Token") ?? query["X-Plex-Token"]
        range = request.value(forHTTPHeaderField: "Range").flatMap(Self.byteRange)
    }

    /// The `*` segments of `pattern` if this call is `method` on it, e.g. `match("GET", "library/metadata/*")`.
    func match(_ method: String, _ pattern: String) -> [String]? {
        let parts = pattern.split(separator: "/").map(String.init)
        guard self.method == method, parts.count == path.count else { return nil }
        var captures: [String] = []
        for (part, actual) in zip(parts, path) {
            if part == "*" {
                captures.append(actual)
            } else if part != actual {
                return nil
            }
        }
        return captures
    }

    static func byteRange(_ header: String) -> ClosedRange<Int>? {
        guard header.hasPrefix("bytes=") else { return nil }
        let bounds = header.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        guard bounds.count == 2, let lower = bounds[0], let upper = bounds[1], lower <= upper else { return nil }
        return lower...upper
    }
}

/// Hands each request to the `FakePlexServer` it is for: a media server by its host, plex.tv by
/// the account token the request carries. PlexKit always calls the real plex.tv host, and tests
/// run in parallel, so the host alone can't tell two fakes' accounts apart.
final class FakePlexURLProtocol: URLProtocol, @unchecked Sendable {
    private struct Weak {
        weak var server: FakePlexServer?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var byHost: [String: Weak] = [:]
    nonisolated(unsafe) private static var byToken: [String: Weak] = [:]

    static func register(_ server: FakePlexServer) {
        lock.withLock {
            byHost[server.host] = Weak(server: server)
            byToken[server.accountToken] = Weak(server: server)
        }
    }

    static func unregister(host: String, token: String) {
        lock.withLock {
            byHost[host] = nil
            byToken[token] = nil
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let reply: FakePlexReply
        if host == FakePlexServer.plexTVHost {
            let call = FakePlexCall(request)
            let server = Self.lock.withLock { call.token.flatMap { Self.byToken[$0]?.server } }
            reply = server?.reply(to: request) ?? FakePlexServer.plexTVWithoutAccount(call)
        } else if let server = Self.lock.withLock({ Self.byHost[host]?.server }) {
            reply = server.reply(to: request)
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
