import Foundation
import Synchronization
import Testing
@testable import PlaybackKit

/// A server that answers subtitle requests the way a test asks: at once, never, or with an error.
final class SubtitleServer: URLProtocol, @unchecked Sendable {
    enum Reply { case file(Data), never, status(Int) }
    static let replies = Mutex<[String: Reply]>([:])

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return replies.withLock { $0[host] != nil }
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let reply = Self.replies.withLock({ $0[url.host ?? ""] }) else { return }
        switch reply {
        case .never:
            return   // a server that stopped answering
        case let .status(code):
            if let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil) {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            client?.urlProtocolDidFinishLoading(self)
        case let .file(data):
            if let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubtitleServer.self]
        return URLSession(configuration: configuration)
    }
}

/// Subtitle downloads end, one way or another: a server that never answers can't leave a
/// subtitle choice (or mpv's load, which downloads sidecars first) waiting.
@Suite struct SidecarDownloadTests {
    @Test func aServerThatNeverAnswersTimesOut() async {
        SubtitleServer.replies.withLock { $0["never.test"] = .never }
        let started = ContinuousClock.now
        await #expect(throws: PlaybackError.cannotOpen("subtitle download timed out")) {
            _ = try await SidecarLoader.download(URL(string: "http://never.test/sub.srt")!, session: SubtitleServer.session(),
                                                 deadline: .milliseconds(300))
        }
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func anHTTPErrorFailsAtOnce() async {
        SubtitleServer.replies.withLock { $0["missing.test"] = .status(404) }
        await #expect(throws: PlaybackError.cannotOpen("subtitle download failed (HTTP 404)")) {
            _ = try await SidecarLoader.download(URL(string: "http://missing.test/sub.srt")!, session: SubtitleServer.session())
        }
    }

    @Test func aFileArrives() async throws {
        let srt = Data("1\n00:00:01,000 --> 00:00:02,000\nHello\n".utf8)
        SubtitleServer.replies.withLock { $0["ok.test"] = .file(srt) }
        let data = try await SidecarLoader.download(URL(string: "http://ok.test/sub.srt")!, session: SubtitleServer.session())
        #expect(data == srt)
    }

    @Test func cancellingEndsTheDownload() async {
        SubtitleServer.replies.withLock { $0["slow.test"] = .never }
        let task = Task {
            try await SidecarLoader.download(URL(string: "http://slow.test/sub.srt")!, session: SubtitleServer.session(),
                                             deadline: .seconds(60))
        }
        try? await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test func mpvGetsAFileExtensionItKnows() {
        #expect(MPVEngine.fileExtension(for: "srt") == "srt")
        #expect(MPVEngine.fileExtension(for: "SubRip") == "srt")
        #expect(MPVEngine.fileExtension(for: "ass") == "ass")
        #expect(MPVEngine.fileExtension(for: "webvtt") == "vtt")
        #expect(MPVEngine.fileExtension(for: "") == "srt")
        #expect(MPVEngine.fileExtension(for: "../../etc") == "etc")
    }
}
