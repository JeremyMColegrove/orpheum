import Foundation
import MediaCore
import os

/// Sends `PlexRequest`s and maps every failure to `MediaError`.
struct PlexHTTPClient: Sendable {
    let session: URLSession
    let client: ClientInfo
    /// What HTTP 401 maps to (see `MediaError.from(status:unauthorized:)`).
    var unauthorized: MediaError = .unauthorized

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "PlexKit.HTTP")

    func data(for request: PlexRequest) async throws -> Data {
        // Log the path only: query strings and headers can carry tokens.
        Self.logger.debug("\(request.method.rawValue, privacy: .public) \(request.path, privacy: .public)")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request.urlRequest(client: client))
        } catch {
            throw MediaError.from(error)
        }
        try check(response, for: request)
        return data
    }

    /// Checks the response status without reading the body (for probing large files).
    func checkStatus(of request: PlexRequest) async throws {
        Self.logger.debug("\(request.method.rawValue, privacy: .public) \(request.path, privacy: .public) (status only)")
        do {
            let (bytes, response) = try await session.bytes(for: request.urlRequest(client: client))
            bytes.task.cancel()
            try check(response, for: request)
        } catch {
            throw MediaError.from(error)
        }
    }

    func decode<T: Decodable>(_ type: T.Type, from request: PlexRequest, using decoder: JSONDecoder = JSONDecoder()) async throws -> T {
        let data = try await data(for: request)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw MediaError.from(error)
        }
    }

    private func check(_ response: URLResponse, for request: PlexRequest) throws {
        guard let http = response as? HTTPURLResponse else { throw MediaError.serverUnreachable }
        if let error = MediaError.from(status: http.statusCode, unauthorized: unauthorized) {
            Self.logger.info("\(request.path, privacy: .public) failed: HTTP \(http.statusCode)")
            throw error
        }
    }
}
