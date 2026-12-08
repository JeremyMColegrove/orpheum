import Foundation
import MediaCore
import os

private let queueLogger = Logger(subsystem: AppLog.subsystem, category: "PlexKit.DownloadQueue")

/// Conversions for keeping, through Plex's download queue (`docs/plex-api-notes.md`, Downloads):
/// the server converts the whole file to MP4, then serves it with `Range`.
///
/// A conversion's ID is "queue/item", so each call can address it without asking for the queue
/// first. The queue belongs to this app's client identifier; asking for it again returns the same one.
extension PlexServerAPI {
    func startConversion(_ request: ConversionRequest) async throws -> String {
        guard !request.quality.isOriginal else { throw MediaError.unsupported }
        var create = Endpoint.request(self, "/downloadQueue")
        create.method = .post
        let queues = try await http.decode(ContainerResponse<DownloadQueueContainer>.self, from: create)
        guard let queue = queues.MediaContainer.DownloadQueue?.first?.id else {
            throw MediaError.decoding(underlying: "no download queue in the answer")
        }
        var add = Endpoint.request(self, "/downloadQueue/\(queue)/add", Self.conversionQuery(request))
        add.method = .post
        let added = try await http.decode(ContainerResponse<AddedQueueItemsContainer>.self, from: add)
        guard let item = added.MediaContainer.AddedQueueItems?.first?.id else {
            throw MediaError.decoding(underlying: "no queue item in the answer")
        }
        queueLogger.info("Asked for a conversion at \(request.quality.bitrate ?? 0) kbps")
        return "\(queue)/\(item)"
    }

    func conversionState(_ id: String) async throws -> ConversionState {
        let (queue, item) = try Self.conversionAddress(id)
        let response = try await http.decode(ContainerResponse<DownloadQueueItemsContainer>.self,
                                             from: Endpoint.request(self, "/downloadQueue/\(queue)/items/\(item)"))
        guard let dto = response.MediaContainer.DownloadQueueItem?.compactValues().first else { throw MediaError.notFound }
        return dto.state
    }

    func convertedMedia(_ id: String) async throws -> MediaVersion {
        let (queue, item) = try Self.conversionAddress(id)
        let data = try await http.data(for: Endpoint.request(self, "/downloadQueue/\(queue)/item/\(item)/decision"))
        return try Self.convertedMedia(from: data, fileKey: "/downloadQueue/\(queue)/item/\(item)/media", fallbackID: id)
    }

    /// Only `Media` is read: the title's own fields come in other shapes here than in the library
    /// (`UltraBlurColors` is a list, verified). The decision's parts have no `key` (verified), so
    /// they are read on their own, addressed by the converted file's own path.
    static func convertedMedia(from data: Data, fileKey: String, fallbackID: String) throws -> MediaVersion {
        let decoder = JSONDecoder()
        let response: ContainerResponse<DecisionMediaContainer>
        let parts: ContainerResponse<DecisionPartsContainer>
        do {
            response = try decoder.decode(ContainerResponse<DecisionMediaContainer>.self, from: data)
            parts = try decoder.decode(ContainerResponse<DecisionPartsContainer>.self, from: data)
        } catch {
            throw MediaError.decoding(underlying: String(describing: error))
        }
        guard let media = response.MediaContainer.Metadata?.first?.Media?.compactValues().first else {
            throw MediaError.decoding(underlying: "no media in the conversion's decision")
        }
        var version = media.version(fallbackID: fallbackID)
        version.parts = (parts.MediaContainer.Metadata?.first?.Media?.first?.Part ?? []).compactValues().map { dto in
            var part = MediaPart(id: dto.id?.value ?? fallbackID, key: fileKey)
            part.duration = TimeInterval(plexMilliseconds: dto.duration)
            part.container = dto.container
            part.streams = (dto.Stream ?? []).compactValues().map(\.stream)
            return part
        }
        return version
    }

    /// The token and client identity go in headers, as for originals.
    func convertedSource(_ id: String) async throws -> PlaybackSource {
        let (queue, item) = try Self.conversionAddress(id)
        let request = Endpoint.request(self, "/downloadQueue/\(queue)/item/\(item)/media")
        return PlaybackSource(url: request.url, headers: http.client.plexHeaders(token: token).filter { $0.key != "Accept" })
    }

    /// Mid-conversion this stops the conversion; afterwards it deletes the file (verified).
    func removeConversion(_ id: String) async {
        guard let (queue, item) = try? Self.conversionAddress(id) else { return }
        var delete = Endpoint.request(self, "/downloadQueue/\(queue)/items/\(item)")
        delete.method = .delete
        do {
            _ = try await http.data(for: delete)
        } catch {
            queueLogger.info("Couldn't remove a conversion: \(String(describing: error), privacy: .public)")
        }
    }

    static func conversionAddress(_ id: String) throws -> (queue: String, item: String) {
        let parts = id.split(separator: "/")
        guard parts.count == 2 else { throw MediaError.notFound }
        return (String(parts[0]), String(parts[1]))
    }

    /// The transcoder's query for a whole-file MP4. `keys` must be the full metadata path: a bare
    /// rating key is accepted but the item fails with decision error 2004 (verified).
    static func conversionQuery(_ request: ConversionRequest) -> [URLQueryItem] {
        var items: [(String, String?)] = [
            ("keys", "/library/metadata/\(request.item.key)"),
            ("mediaIndex", String(request.versionIndex)),
            ("partIndex", String(request.partIndex)),
            ("protocol", "http"),
            ("directPlay", "0"),
            ("subtitles", "none"),
            ("X-Plex-Client-Profile-Name", "Generic"),
        ]
        switch request.quality {
        case .original:
            break
        case let .video(quality):
            items += [
                ("directStream", "1"),
                ("directStreamAudio", "1"),
                ("videoQuality", "100"),
                ("maxVideoBitrate", quality.maxBitrate.map(String.init)),
                ("videoResolution", quality.maxWidth.flatMap { width in quality.maxHeight.map { "\(width)x\($0)" } }),
                ("X-Plex-Client-Profile-Extra", videoProfileExtra),
            ]
        case let .audio(bitrate):
            // `directStream=0`: otherwise a FLAC song may be passed through instead of converted.
            items += [
                ("directStream", "0"),
                ("musicBitrate", String(bitrate)),
                ("X-Plex-Client-Profile-Extra", musicProfileExtra),
            ]
        }
        return items.compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
    }

    /// H.264 in MP4, so every Apple player plays it. The audio: the original's when it can be
    /// copied, else AAC (Plex prefers AAC whenever it is listed, verified).
    static let videoProfileExtra =
        "add-transcode-target(type=videoProfile&context=static&protocol=http&container=mp4&videoCodec=h264&audioCodec=aac,ac3,eac3)"
    /// AAC in MP4 (an `m4a`): ALAC at 256 kbps came out at 241 kbps, 44.1 kHz stereo (verified).
    static let musicProfileExtra =
        "add-transcode-target(type=musicProfile&context=static&protocol=http&container=mp4&audioCodec=aac)"
}

// MARK: Wire formats

struct DownloadQueueContainer: Decodable {
    let DownloadQueue: [DownloadQueueDTO]?
}

struct DownloadQueueDTO: Decodable {
    let id: Int
}

struct AddedQueueItemsContainer: Decodable {
    let AddedQueueItems: [AddedQueueItemDTO]?
}

struct AddedQueueItemDTO: Decodable {
    let id: Int
}

struct DownloadQueueItemsContainer: Decodable {
    let DownloadQueueItem: [Failable<DownloadQueueItemDTO>]?
}

struct DownloadQueueItemDTO: Decodable {
    let id: Int
    /// `processing`, `available`, `error` (seen); `expired` is said to follow `available`.
    let status: String?
    /// `decisionError` and the like, when `status` is `error`.
    let error: String?
    let TranscodeSession: TranscodeSessionDTO?
    let DecisionResult: DecisionResultDTO?

    var state: ConversionState {
        switch status {
        case "available":
            return .ready
        case "error", "expired":
            return .failed(DecisionResult?.message ?? error)
        default:
            // `processing`, and anything new: the progress tells how far it got (0–100).
            let progress = (TranscodeSession?.progress ?? 0) / 100
            return .converting(progress: min(1, max(0, progress)))
        }
    }
}

struct DecisionMediaContainer: Decodable {
    struct Metadata: Decodable { let Media: [Failable<MediaDTO>]? }
    let Metadata: [Metadata]?
}

struct DecisionPartsContainer: Decodable {
    struct Metadata: Decodable { let Media: [Media]? }
    struct Media: Decodable { let Part: [Failable<DecisionPartDTO>]? }
    let Metadata: [Metadata]?
}

/// A part in a conversion's decision: like the library's, without `key`.
struct DecisionPartDTO: Decodable {
    let id: PlexID?
    let duration: Int?
    let container: String?
    let Stream: [Failable<StreamDTO>]?
}

struct TranscodeSessionDTO: Decodable {
    let progress: Double?
}

struct DecisionResultDTO: Decodable {
    let transcodeDecisionText: String?
    let generalDecisionText: String?

    var message: String? { transcodeDecisionText ?? generalDecisionText }
}
