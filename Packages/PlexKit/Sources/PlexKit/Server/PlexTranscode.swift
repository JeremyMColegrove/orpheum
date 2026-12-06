import Foundation
import MediaCore
import os

private let transcodeLogger = Logger(subsystem: AppLog.subsystem, category: "PlexKit.Transcode")

/// Plex's universal transcoder as the bandwidth fallback: HLS with H.264 video.
///
/// Verified on the owner's server (2026-11-28): the decision and start calls with this query.
/// Verified too: `offset` (whole-file playlist, conversion starts there), seeking in the playlist
/// (player time stays file time), stop. Still unverified: `subtitles=burn` with `subtitleStreamID`,
/// and the stream selection on the part (`selectStreams`) and audio profile (`profileExtra`): the
/// log line "Conversion audio: …" shows what the server decided.
extension PlexServerAPI {
    func transcodedSource(_ request: TranscodeRequest) async throws -> PlaybackSource {
        let session = UUID().uuidString
        await selectStreams(for: request)
        let query = Self.transcodeQuery(request, session: session, client: http.client, local: connection.kind == .local)
        // The decision call refuses up front (with a status) what the start call would fail on silently.
        let decision = try await http.data(for: Endpoint.request(self, "/video/:/transcode/universal/decision", query))
        if let audio = Self.decidedAudio(in: decision) {
            transcodeLogger.info("Conversion audio: \(audio, privacy: .public)")
        }
        // "copy" means the file's own video goes into the conversion as it is: AVPlayer can't
        // play HEVC (or 10-bit H.264) in the HLS MPEG-TS Plex sends, and the session falls back to MPV.
        if let video = Self.decidedStream(in: decision, type: 1) {
            transcodeLogger.info("Conversion video at \(request.quality.maxBitrate.map { "\($0) kbps" } ?? "?", privacy: .public): \(video, privacy: .public)")
        }
        return PlaybackSource(url: url(path: "/video/:/transcode/universal/start.m3u8", query: query), playSessionID: session)
    }

    /// The transcoder converts the streams *selected on the part* (the server's per-user choice,
    /// as Plex's own clients set it), not an `audioStreamID` in the query: without this the
    /// conversion plays whatever track the server has selected (often the file's first, another
    /// language or a stereo commentary) instead of the one playing. Best effort: a failure is
    /// logged and the conversion goes ahead.
    func selectStreams(for request: TranscodeRequest) async {
        guard let partID = request.partID, let query = Self.streamSelectionQuery(request) else { return }
        var put = Endpoint.request(self, "/library/parts/\(partID)", query)
        put.method = .put
        do {
            _ = try await http.data(for: put)
        } catch {
            transcodeLogger.error("Couldn't select the conversion's streams: \(String(describing: error), privacy: .public)")
        }
    }

    static func streamSelectionQuery(_ request: TranscodeRequest) -> [URLQueryItem]? {
        var items: [URLQueryItem] = []
        if let audio = request.audioStreamID { items.append(URLQueryItem(name: "audioStreamID", value: audio)) }
        if let subtitle = request.subtitleStreamID { items.append(URLQueryItem(name: "subtitleStreamID", value: subtitle)) }
        guard !items.isEmpty else { return nil }
        return items + [URLQueryItem(name: "allParts", value: "1")]
    }

    /// The audio stream the decision settled on ("eac3 6ch copy"), for the log: how to check that
    /// a conversion keeps the original's channels.
    static func decidedAudio(in data: Data) -> String? { decidedStream(in: data, type: 2) }

    /// The stream of `type` (1 video, 2 audio) the decision settled on: "stream 12 hevc ? copy".
    static func decidedStream(in data: Data, type: Int) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let container = root["MediaContainer"] as? [String: Any],
              let metadata = (container["Metadata"] as? [[String: Any]])?.first,
              let media = (metadata["Media"] as? [[String: Any]])?.first,
              let part = (media["Part"] as? [[String: Any]])?.first,
              let streams = part["Stream"] as? [[String: Any]],
              let audio = streams.first(where: { ($0["streamType"] as? Int) == type }) else { return nil }
        let codec = audio["codec"] as? String ?? "?"
        let channels = (audio["channels"] as? Int).map { "\($0)ch" } ?? "?ch"
        let decision = audio["decision"] as? String ?? "?"
        let id = (audio["id"] as? Int).map(String.init) ?? "?"
        return "stream \(id) \(codec) \(channels) \(decision)"
    }

    /// From the server root's `transcoderVideo`; nil when the root couldn't be read or doesn't say.
    func convertsVideo() async -> Bool? {
        do {
            let root = try await http.decode(ContainerResponse<ServerRootDTO>.self, from: Endpoint.request(self, "/"),
                                             using: JSONDecoder())
            return root.MediaContainer.transcoderVideo
        } catch {
            transcodeLogger.error("Couldn't read whether the server converts: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    func stopTranscode(_ source: PlaybackSource) async {
        guard let session = source.playSessionID else { return }
        _ = try? await http.data(for: Endpoint.request(self, "/video/:/transcode/universal/stop",
                                                       [URLQueryItem(name: "session", value: session)]))
    }

    /// The query for both decision and start. Carries the client identity, because AVPlayer can't
    /// send headers (the token is added by `url(path:query:)`).
    static func transcodeQuery(_ request: TranscodeRequest, session: String, client: ClientInfo, local: Bool) -> [URLQueryItem] {
        var items: [(String, String?)] = [
            ("path", "/library/metadata/\(request.item.key)"),
            ("mediaIndex", String(request.versionIndex)),
            ("partIndex", String(request.partIndex)),
            ("protocol", "hls"),
            ("fastSeek", "1"),
            ("directPlay", "0"),
            ("directStream", "1"),
            ("directStreamAudio", "1"),
            ("videoQuality", "100"),
            ("maxVideoBitrate", request.quality.maxBitrate.map(String.init)),
            ("videoResolution", request.quality.maxWidth.flatMap { width in request.quality.maxHeight.map { "\(width)x\($0)" } }),
            ("audioBoost", "100"),
            ("subtitleSize", "100"),
            ("location", local ? "lan" : "wan"),
            ("audioStreamID", request.audioStreamID),
            ("subtitleStreamID", request.subtitleStreamID),
            ("subtitles", request.subtitleStreamID == nil ? "none" : "burn"),
            // Verified: the playlist still covers the whole file; conversion just starts here
            // (without it Plex converted from 0:00 and sometimes ran forward to the position: 25 s opens).
            ("offset", request.offset >= 1 ? SafeMath.int(request.offset, rounding: .towardZero).map(String.init) : nil),
            ("session", session),
            ("X-Plex-Session-Identifier", session),
            ("X-Plex-Client-Identifier", client.clientIdentifier),
            ("X-Plex-Product", client.product),
            ("X-Plex-Version", client.version),
            ("X-Plex-Platform", client.platform),
            ("X-Plex-Platform-Version", client.platformVersion),
            ("X-Plex-Device", client.device),
            // Verified 2026-11-28 (PMS 1.43.6): without a profile Plex knows for this client (it has none
            // for "Orpheum" on "macOS"), every decision and start request is refused with HTTP 400.
            ("X-Plex-Client-Profile-Name", "Generic"),
            // Audio: Dolby Digital Plus only (`profileExtra`).
            ("X-Plex-Client-Profile-Extra", Self.profileExtra),
        ]
        items.removeAll { $0.1 == nil }
        return items.map { URLQueryItem(name: $0.0, value: $0.1) }
    }

    /// The conversion's audio is Dolby Digital Plus, with the file's channels (up to 5.1).
    ///
    /// Verified on the owner's server (2026-11-29, EAC3 5.1 file): with `audioCodec=aac,ac3,eac3`
    /// (and with eac3 listed first, or added by `append-transcode-target-codec`) Plex re-encoded the
    /// audio to AAC 6ch, so a quality switch went from a Dolby bitstream (decoded by the receiver,
    /// with the track's dialogue normalisation) to multichannel PCM: another format on the
    /// receiver and another loudness. Whenever AAC is listed Plex picks it; with eac3 alone it
    /// converts to EAC3 6ch, the original's format. A 7.1 track still becomes 5.1 (EAC3's most).
    static let profileExtra =
        "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=mpegts&videoCodec=h264&audioCodec=eac3)"
}
