import Foundation
import Libavcodec
import Libavformat
import Libavutil
import MediaCore

/// One open file or HTTP stream (libavformat). Not thread-safe: after `open`, only the native
/// engine's demux thread uses it, and it closes it.
final class Demuxer {
    struct Stream {
        enum Kind { case video, audio, subtitle, other }
        let index: Int32
        let kind: Kind
        let codecID: AVCodecID
        let codecName: String
        let timeBase: AVRational
        let language: String?
        let title: String?
        let isDefault: Bool
        let isForced: Bool
        /// Not a real track: cover art and other attached pictures.
        let isAttachedPicture: Bool
    }

    private(set) var context: UnsafeMutablePointer<AVFormatContext>?
    private let interrupt: InterruptFlag
    private(set) var streams: [Stream] = []
    /// The file's own start time, subtracted from every timestamp so playback times start at 0.
    private(set) var startTime: TimeInterval = 0
    private(set) var duration: TimeInterval?
    /// The file's average bitrate (bits per second), when the container says.
    private(set) var bitRate: Int64?
    /// The container's chapters, on the playback timeline (the file's start time taken off).
    private(set) var chapters: [Chapter] = []
    /// Custom I/O over a `ReadAheadCache` (network files); freed on close.
    private var io: UnsafeMutablePointer<AVIOContext>?
    private var ioSource: CacheIOSource?

    init(interrupt: InterruptFlag) {
        self.interrupt = interrupt
        // FFmpeg logs to stderr; errors only, and never at a level that prints URLs with tokens.
        Self.quietLogging
    }

    private static let quietLogging: Void = av_log_set_level(AV_LOG_ERROR)

    deinit { close() }

    /// Opens `url` and reads the stream headers. Throws `PlaybackError.cannotOpen` (or `.network`).
    /// With `cache`, the file is read through it (network files) instead of libavformat's HTTP.
    func open(url: URL, headers: [String: String], timeout: TimeInterval, cache: ReadAheadCache? = nil) throws {
        close()
        var context = avformat_alloc_context()
        guard context != nil else { throw PlaybackError.engine("out of memory") }
        context!.pointee.interrupt_callback = AVIOInterruptCB(
            callback: InterruptFlag.callback, opaque: Unmanaged.passUnretained(interrupt).toOpaque())
        if let cache {
            let source = CacheIOSource(cache: cache, interrupt: interrupt)
            let size: Int32 = 256 * 1024
            guard let buffer = av_malloc(Int(size)),
                  let io = avio_alloc_context(buffer.assumingMemoryBound(to: UInt8.self), size, 0,
                                              Unmanaged.passUnretained(source).toOpaque(),
                                              CacheIOSource.read, nil, CacheIOSource.seek) else {
                avformat_free_context(context)
                throw PlaybackError.engine("out of memory")
            }
            self.io = io
            ioSource = source
            context!.pointee.pb = io
            context!.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
        }

        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        if !url.isFileURL, cache == nil {
            let headerLines = headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }.joined()
            if !headerLines.isEmpty { av_dict_set(&options, "headers", headerLines, 0) }
            av_dict_set(&options, "user_agent", "Orpheum", 0)
            av_dict_set(&options, "reconnect", "1", 0)
            av_dict_set(&options, "reconnect_streamed", "1", 0)
            av_dict_set(&options, "reconnect_on_network_error", "1", 0)
            av_dict_set(&options, "reconnect_delay_max", "4", 0)
            av_dict_set(&options, "rw_timeout", "15000000", 0)          // microseconds
        }
        // With custom I/O the name only hints the format (no query: it may carry a token).
        let location = url.isFileURL ? url.path : cache != nil ? url.lastPathComponent : url.absoluteString

        interrupt.setDeadline(after: timeout)
        defer { interrupt.setDeadline(after: nil) }
        var result = avformat_open_input(&context, location, nil, &options)
        guard result >= 0, let opened = context else {
            freeIO()   // avformat_open_input freed the context on failure, not custom I/O
            throw Self.openError(result, interrupted: interrupt.shouldInterrupt)
        }
        self.context = opened
        result = avformat_find_stream_info(opened, nil)
        guard result >= 0 else {
            close()
            throw Self.openError(result, interrupted: interrupt.shouldInterrupt)
        }

        let format = opened.pointee
        startTime = format.start_time == FFmpeg.noTimestamp ? 0 : Double(format.start_time) / Double(FFmpeg.timeBase)
        bitRate = format.bit_rate > 0 ? format.bit_rate : nil
        duration = format.duration == FFmpeg.noTimestamp || format.duration <= 0 ? nil : Double(format.duration) / Double(FFmpeg.timeBase)
        streams = (0..<Int(format.nb_streams)).compactMap { index in
            guard let stream = format.streams[index], let parameters = stream.pointee.codecpar else { return nil }
            let kind: Stream.Kind = switch parameters.pointee.codec_type {
            case AVMEDIA_TYPE_VIDEO: .video
            case AVMEDIA_TYPE_AUDIO: .audio
            case AVMEDIA_TYPE_SUBTITLE: .subtitle
            default: .other
            }
            let disposition = stream.pointee.disposition
            return Stream(index: Int32(index), kind: kind, codecID: parameters.pointee.codec_id,
                          codecName: FFmpeg.codecName(parameters.pointee.codec_id), timeBase: stream.pointee.time_base,
                          language: Self.metadata(stream.pointee.metadata, "language"),
                          title: Self.metadata(stream.pointee.metadata, "title"),
                          isDefault: disposition & AV_DISPOSITION_DEFAULT != 0,
                          isForced: disposition & AV_DISPOSITION_FORCED != 0,
                          isAttachedPicture: disposition & AV_DISPOSITION_ATTACHED_PIC != 0)
        }
        chapters = Self.chapters(of: format, startTime: startTime)
    }

    /// The container's chapters (Matroska `EditionEntry`, MP4 chapter track), titles from their
    /// "title" metadata.
    private static func chapters(of format: AVFormatContext, startTime: TimeInterval) -> [Chapter] {
        guard let list = format.chapters else { return [] }
        return (0..<Int(format.nb_chapters)).compactMap { index in
            guard let chapter = list[index]?.pointee, chapter.time_base.den != 0 else { return nil }
            let base = Double(chapter.time_base.num) / Double(chapter.time_base.den)
            let start = max(0, Double(chapter.start) * base - startTime)
            let end = max(start, Double(chapter.end) * base - startTime)
            return Chapter(index: index + 1, title: metadata(chapter.metadata, "title"), start: start, end: end, image: nil)
        }
    }

    /// Fonts attached to the file (Matroska attachments), for styled ASS subtitles.
    func fontAttachments() -> [(name: String, data: Data)] {
        guard let context else { return [] }
        let extensions: Set<String> = ["ttf", "otf", "ttc", "otc", "woff", "woff2"]
        var fonts: [(name: String, data: Data)] = []
        for index in 0..<Int(context.pointee.nb_streams) {
            guard let stream = context.pointee.streams[index], let parameters = stream.pointee.codecpar,
                  parameters.pointee.codec_type == AVMEDIA_TYPE_ATTACHMENT,
                  let bytes = parameters.pointee.extradata, parameters.pointee.extradata_size > 0 else { continue }
            let name = Self.metadata(stream.pointee.metadata, "filename") ?? "font\(index)"
            let mime = Self.metadata(stream.pointee.metadata, "mimetype")?.lowercased() ?? ""
            let isFont = mime.contains("font") || mime.contains("truetype") || mime.contains("opentype")
                || extensions.contains((name as NSString).pathExtension.lowercased())
                || [AV_CODEC_ID_TTF, AV_CODEC_ID_OTF].contains(parameters.pointee.codec_id)
            guard isFont else { continue }
            fonts.append((name, Data(bytes: bytes, count: Int(parameters.pointee.extradata_size))))
        }
        return fonts
    }

    /// A stream's codec private data (an ASS stream's script header).
    func extradata(of index: Int32) -> Data? {
        guard let parameters = parameters(of: index), let bytes = parameters.pointee.extradata,
              parameters.pointee.extradata_size > 0 else { return nil }
        return Data(bytes: bytes, count: Int(parameters.pointee.extradata_size))
    }

    func parameters(of index: Int32) -> UnsafeMutablePointer<AVCodecParameters>? {
        guard let context, index >= 0, index < Int32(context.pointee.nb_streams) else { return nil }
        return context.pointee.streams[Int(index)]?.pointee.codecpar
    }

    /// Reads the next packet into `packet`. Returns false at the end of the file; throws on errors.
    func read(into packet: UnsafeMutablePointer<AVPacket>) throws -> Bool {
        guard let context else { return false }
        var damaged = 0
        while true {
            let result = av_read_frame(context, packet)
            if result >= 0 { return true }
            if result == FFmpeg.endOfFile { return false }
            if interrupt.isStopped { throw CancellationError() }
            if FFmpeg.isNetworkError(result) || result == FFmpeg.exit {
                throw PlaybackError.network(FFmpeg.message(result))
            }
            // A damaged packet: libavformat moves on at the next read. The packet is blank, and
            // handing it on would look like the end of the stream to a decoder, so read again.
            if result == FFmpeg.invalidData, damaged < 1000 {
                damaged += 1
                av_packet_unref(packet)
                continue
            }
            throw PlaybackError.engine("read failed: \(FFmpeg.message(result))")
        }
    }

    /// Positions the file at the last keyframe of stream `index` at or before `time` (playback time).
    func seek(to time: TimeInterval, keyframesOf index: Int32?) throws {
        guard let context else { return }
        let fileTime = max(0, time) + startTime
        let result: Int32
        if let index, let stream = streams.first(where: { $0.index == index }) {
            result = av_seek_frame(context, index, FFmpeg.timestamp(fileTime, stream.timeBase), AVSEEK_FLAG_BACKWARD)
        } else {
            result = av_seek_frame(context, -1, SafeMath.clampedInt64(fileTime * Double(FFmpeg.timeBase), rounding: .towardZero), AVSEEK_FLAG_BACKWARD)
        }
        if result < 0 {
            if interrupt.isStopped { throw CancellationError() }
            // Some files can't seek backwards to before the first keyframe: go to the start instead.
            if av_seek_frame(context, -1, SafeMath.clampedInt64(startTime * Double(FFmpeg.timeBase), rounding: .towardZero), AVSEEK_FLAG_BACKWARD) < 0 {
                throw PlaybackError.engine("seek failed: \(FFmpeg.message(result))")
            }
        }
    }

    func close() {
        if context != nil { avformat_close_input(&context) }
        context = nil
        streams = []
        freeIO()
    }

    private func freeIO() {
        guard io != nil else { return }
        av_freep(&io!.pointee.buffer)
        avio_context_free(&io)
        io = nil
        ioSource = nil
    }

    private static func metadata(_ dictionary: OpaquePointer?, _ key: String) -> String? {
        guard let entry = av_dict_get(dictionary, key, nil, 0), let value = entry.pointee.value else { return nil }
        let string = String(cString: value)
        return string.isEmpty || string == "und" ? nil : string
    }

    private static func openError(_ code: Int32, interrupted: Bool) -> PlaybackError {
        if interrupted { return .openTimedOut }
        switch code {
        case FFmpeg.httpNotFound, -ENOENT: return .cannotOpen("not found")
        case FFmpeg.httpUnauthorized, FFmpeg.httpForbidden: return .cannotOpen("access denied (HTTP \(code == FFmpeg.httpForbidden ? 403 : 401))")
        case FFmpeg.invalidData: return .cannotOpen("not a media file")
        default:
            return FFmpeg.isNetworkError(code) ? .network(FFmpeg.message(code)) : .cannotOpen(FFmpeg.message(code))
        }
    }
}

/// FFmpeg's custom-I/O callbacks over a `ReadAheadCache`.
final class CacheIOSource {
    let cache: ReadAheadCache
    let interrupt: InterruptFlag

    init(cache: ReadAheadCache, interrupt: InterruptFlag) {
        self.cache = cache
        self.interrupt = interrupt
    }

    static let read: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32) -> Int32 = { opaque, buffer, size in
        guard let opaque, let buffer, size > 0 else { return FFmpeg.invalidData }
        let source = Unmanaged<CacheIOSource>.fromOpaque(opaque).takeUnretainedValue()
        do {
            let count = try source.cache.read(into: buffer, count: Int(size), shouldStop: { source.interrupt.shouldInterrupt })
            return count == 0 ? FFmpeg.endOfFile : Int32(count)
        } catch ReadAheadCache.CacheError.stopped {
            return FFmpeg.exit
        } catch {
            return -EIO
        }
    }

    static let seek: @convention(c) (UnsafeMutableRawPointer?, Int64, Int32) -> Int64 = { opaque, offset, whence in
        guard let opaque else { return -1 }
        let source = Unmanaged<CacheIOSource>.fromOpaque(opaque).takeUnretainedValue()
        if whence & AVSEEK_SIZE != 0 { return source.cache.size() ?? -1 }
        return source.cache.seek(to: offset, whence: whence & ~AVSEEK_FORCE)
    }
}
