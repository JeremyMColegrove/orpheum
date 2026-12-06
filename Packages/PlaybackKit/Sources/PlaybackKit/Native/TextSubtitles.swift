import Foundation
import Libavcodec
import Libavutil
import MediaCore

/// Decodes embedded text subtitles (SRT, ASS/SSA, WebVTT, mov_text) to cues. FFmpeg's decoders
/// turn all of them into ASS dialogue lines, which are reduced to text with italic and bold kept.
/// Full ASS styling (libass) and bitmap subtitles (PGS, VobSub) come in the subtitle step.
final class TextSubtitleDecoder {
    static let codecs: Set<AVCodecID> = [AV_CODEC_ID_SUBRIP, AV_CODEC_ID_SRT, AV_CODEC_ID_ASS, AV_CODEC_ID_SSA,
                                         AV_CODEC_ID_WEBVTT, AV_CODEC_ID_MOV_TEXT, AV_CODEC_ID_TEXT]

    private var context: UnsafeMutablePointer<AVCodecContext>?
    private let timeBase: AVRational
    private let startTime: TimeInterval

    init?(parameters: UnsafePointer<AVCodecParameters>, timeBase: AVRational, startTime: TimeInterval) {
        guard Self.codecs.contains(parameters.pointee.codec_id), let codec = avcodec_find_decoder(parameters.pointee.codec_id) else {
            return nil
        }
        self.timeBase = timeBase
        self.startTime = startTime
        context = avcodec_alloc_context3(codec)
        guard let context, avcodec_parameters_to_context(context, parameters) >= 0 else { return nil }
        context.pointee.pkt_timebase = timeBase
        guard avcodec_open2(context, codec, nil) >= 0 else { return nil }
    }

    deinit { avcodec_free_context(&context) }

    func flush() {
        if let context { avcodec_flush_buffers(context) }
    }

    func decode(_ packet: UnsafeMutablePointer<AVPacket>) -> SubtitleCue? {
        guard let context, let packetStart = FFmpeg.seconds(packet.pointee.pts, timeBase) else { return nil }
        var subtitle = AVSubtitle()
        var got: Int32 = 0
        guard avcodec_decode_subtitle2(context, &subtitle, &got, packet) >= 0, got != 0 else { return nil }
        defer { avsubtitle_free(&subtitle) }

        var lines: [String] = []
        for index in 0..<Int(subtitle.num_rects) {
            guard let rect = subtitle.rects[index]?.pointee else { continue }
            if let ass = rect.ass {
                lines.append(Self.dialogueText(String(cString: ass)))
            } else if let text = rect.text {
                lines.append(String(cString: text))
            }
        }
        let text = lines.filter { !$0.isEmpty }.joined(separator: "\n")
        guard !text.isEmpty else { return nil }

        let start = packetStart - startTime + Double(subtitle.start_display_time) / 1000
        var end: TimeInterval
        if subtitle.end_display_time != UInt32.max, subtitle.end_display_time > subtitle.start_display_time {
            end = packetStart - startTime + Double(subtitle.end_display_time) / 1000
        } else if let duration = FFmpeg.seconds(packet.pointee.duration, timeBase), duration > 0 {
            end = packetStart - startTime + duration
        } else {
            end = start + 5
        }
        end = max(end, start + 0.05)
        return SubtitleCue(start: start, end: end, text: Self.attributed(text))
    }

    /// The Text field of an ASS dialogue line: "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text".
    static func dialogueText(_ line: String) -> String {
        var fields = 0
        var index = line.startIndex
        while index < line.endIndex, fields < 8 {
            if line[index] == "," { fields += 1 }
            index = line.index(after: index)
        }
        return fields == 8 ? String(line[index...]) : line
    }

    /// ASS text to attributed text: `{\i1}`/`{\i0}` and `{\b1}`/`{\b0}` kept, other overrides
    /// dropped, `\N`/`\n` line breaks, `\h` a no-break space.
    static func attributed(_ text: String) -> SubtitleText {
        var result = AttributedString()
        var italic = false, bold = false
        var run = ""
        func flush() {
            guard !run.isEmpty else { return }
            var piece = AttributedString(run)
            var intent: InlinePresentationIntent = []
            if italic { intent.insert(.emphasized) }
            if bold { intent.insert(.stronglyEmphasized) }
            if !intent.isEmpty { piece.inlinePresentationIntent = intent }
            result.append(piece)
            run = ""
        }
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character == "{", let close = text[index...].firstIndex(of: "}") {
                flush()
                for tag in text[text.index(after: index)..<close].split(separator: "\\") {
                    switch tag {
                    case "i1": italic = true
                    case "i0", "i": italic = false
                    case "b1": bold = true
                    case "b0", "b": bold = false
                    case "r": italic = false; bold = false
                    default: break
                    }
                }
                index = text.index(after: close)
            } else if character == "\\", text.index(after: index) < text.endIndex {
                let next = text[text.index(after: index)]
                switch next {
                case "N", "n": run.append("\n")
                case "h": run.append("\u{00A0}")
                default: run.append(character); run.append(next)
                }
                index = text.index(index, offsetBy: 2)
            } else {
                run.append(character)
                index = text.index(after: index)
            }
        }
        flush()
        // Trim spaces and line breaks around the whole cue, keeping the runs' attributes.
        while let first = result.characters.first, first.isWhitespace {
            result.removeSubrange(result.startIndex..<result.index(afterCharacter: result.startIndex))
        }
        while let last = result.characters.last, last.isWhitespace {
            result.removeSubrange(result.index(beforeCharacter: result.endIndex)..<result.endIndex)
        }
        return SubtitleText(result)
    }
}

/// Cues collected per subtitle stream as the file is read. Written by the demux thread, read on
/// the main actor. Re-reading a region after a seek doesn't add duplicates.
///
/// Picture cues (PGS, VobSub, DVB) are decoded bitmaps, often hundreds of KB each, and every
/// picture stream in the file is decoded (a remux can carry a dozen): kept for the whole file they
/// grow memory by gigabytes over a film. So only those near where the stream is being read are
/// kept (`pictureWindow`); a seek further back re-reads the file there and decodes them again.
/// Text cues are small and are kept for the whole file.
final class SubtitleCueStore: @unchecked Sendable {
    /// Picture cues kept behind and ahead of the newest one read for their stream. Ahead: what is
    /// left over from before a seek back.
    static let pictureWindow: (behind: TimeInterval, ahead: TimeInterval) = (120, 30)

    private let lock = NSLock()
    private var cues: [Int32: [SubtitleCue]] = [:]
    private var keys: [Int32: Set<String>] = [:]
    private var versions: [Int32: Int] = [:]

    func insert(_ cue: SubtitleCue, stream: Int32) {
        let key = Self.key(cue)
        lock.withLock {
            guard keys[stream, default: []].insert(key).inserted else { return }
            cues[stream, default: []].append(cue)
            if !cue.text.images.isEmpty { prunePictures(stream: stream, around: cue.start) }
            versions[stream, default: 0] += 1
        }
    }

    /// With the lock held: drops the stream's picture cues outside `pictureWindow` of `time`, and
    /// their keys, so reading them again after a seek adds them back.
    private func prunePictures(stream: Int32, around time: TimeInterval) {
        guard var list = cues[stream] else { return }
        let window = Self.pictureWindow
        var dropped: [String] = []
        list.removeAll { cue in
            guard !cue.text.images.isEmpty, cue.end < time - window.behind || cue.start > time + window.ahead else { return false }
            dropped.append(Self.key(cue))
            return true
        }
        guard !dropped.isEmpty else { return }
        cues[stream] = list
        keys[stream]?.subtract(dropped)
    }

    /// Ends the stream's cues that are still showing at `time` and started before it (picture
    /// subtitles end where the next event starts).
    func close(stream: Int32, at time: TimeInterval) {
        lock.withLock {
            guard var list = cues[stream] else { return }
            var changed = false
            for index in list.indices where list[index].start < time - 0.0005 && list[index].end > time {
                list[index] = SubtitleCue(start: list[index].start, end: time, text: list[index].text)
                changed = true
            }
            if changed {
                cues[stream] = list
                versions[stream, default: 0] += 1
            }
        }
    }

    private static func key(_ cue: SubtitleCue) -> String {
        let images = cue.text.images.map { "\($0.image.width)x\($0.image.height)@\($0.frame.minX),\($0.frame.minY)#\($0.contentHash)" }
        return "\(SafeMath.clampedInt64(cue.start * 1000))|\(cue.text.plain)|\(images.joined(separator: ";"))"
    }

    func version(of stream: Int32) -> Int {
        lock.withLock { versions[stream] ?? 0 }
    }

    func timeline(for stream: Int32) -> SubtitleTimeline {
        SubtitleTimeline(lock.withLock { cues[stream] ?? [] })
    }

    func removeAll() {
        lock.withLock {
            cues = [:]
            keys = [:]
            versions = [:]
        }
    }
}
