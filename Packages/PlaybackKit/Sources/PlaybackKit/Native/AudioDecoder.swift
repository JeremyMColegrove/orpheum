import AudioToolbox
import CoreMedia
import Foundation
import Libavcodec
import Libavutil
import Libswresample
import MediaCore

/// Decodes one audio stream with FFmpeg to interleaved 32-bit float PCM and wraps it in
/// `CMSampleBuffer`s for `AVSampleBufferAudioRenderer`. Nothing is lost on the way: every channel the
/// decoder produces is kept, in its order, at its sample rate (only the sample format changes, and
/// 32-bit float holds 24-bit integer samples exactly), labelled with its speaker positions so the
/// system can route it (HDMI LPCM to a receiver, an 8-channel interface), spatialise it (AirPods,
/// MacBook speakers) or mix it down for the device (owner, 2026-11-30: the system knows the output,
/// so it does the downmix, never the app). Standard layouts go by Core Audio's tag for them.
/// Used only on the demux thread.
final class AudioDecoder {
    private var context: UnsafeMutablePointer<AVCodecContext>?
    private var resampler: OpaquePointer?
    private var frame: UnsafeMutablePointer<AVFrame>?
    private let timeBase: AVRational
    private let startTime: TimeInterval
    private var formatDescription: CMAudioFormatDescription?
    private var formatKey: FormatKey?
    /// Channels per sample in what goes to the renderer.
    private var outputChannels: Int32 = 0

    private struct FormatKey: Equatable {
        let rate: Int32
        let sampleFormat: Int32
        let channels: [Int32]
    }
    /// Where the next frame starts when a packet has no timestamp.
    private var nextTime: TimeInterval?

    let codecName: String

    init(parameters: UnsafePointer<AVCodecParameters>, timeBase: AVRational, startTime: TimeInterval) throws {
        self.timeBase = timeBase
        self.startTime = startTime
        codecName = FFmpeg.codecName(parameters.pointee.codec_id)
        guard let codec = avcodec_find_decoder(parameters.pointee.codec_id) else {
            throw PlaybackError.unsupported("no decoder for \(codecName)")
        }
        context = avcodec_alloc_context3(codec)
        guard let context, avcodec_parameters_to_context(context, parameters) >= 0 else {
            throw PlaybackError.engine("audio decoder setup failed")
        }
        context.pointee.pkt_timebase = timeBase
        let result = avcodec_open2(context, codec, nil)
        guard result >= 0 else { throw PlaybackError.unsupported("\(codecName): \(FFmpeg.message(result))") }
        frame = av_frame_alloc()
    }

    deinit {
        av_frame_free(&frame)
        swr_free(&resampler)
        avcodec_free_context(&context)
    }

    func flush() {
        if let context { avcodec_flush_buffers(context) }
        nextTime = nil
        pending = nil
    }

    /// Decoded audio not sent yet: frames are gathered into buffers of `bufferDuration`.
    ///
    /// Invariant: no buffer shorter than `bufferDuration` goes to the renderer, except the last one
    /// before a gap, a format change or the end of the file. `AVSampleBufferAudioRenderer` drops
    /// audio it has been given when the buffers are tiny: TrueHD decodes 40 samples (0.83 ms) at a
    /// time, and one buffer each played a blip and then silence on the Mac and Apple TV.
    ///
    /// Measured 2026-11-30 (macOS 27, a standalone renderer + synchronizer fed a 48 kHz sine, no app
    /// code; the feed always 77-164 ms ahead of the clock, so never short of data; heard by the owner,
    /// stereo and 7.1, each size twice): 40 samples (0.83 ms) silent after a blip 4 of 4 times;
    /// 80 (1.67 ms) one glitch in 4; 160 samples (3.33 ms) and up clean every time, through 1,536
    /// (32 ms, AC3's frame). 20 ms is 6x the smallest size that was always clean.
    private struct Pending {
        var samples: [Float]
        var start: TimeInterval
        var frames: Int
        let rate: Int32
        let channels: Int32
        let format: CMAudioFormatDescription
        var end: TimeInterval { start + Double(frames) / Double(rate) }
    }
    private var pending: Pending?
    /// How much audio goes into each sample buffer (the last one before a gap or the end may be shorter).
    static let bufferDuration: TimeInterval = 0.02
    /// The smallest buffer heard clean every time (`Pending`); `bufferDuration` keeps well above it.
    static let shortestCleanBuffer: TimeInterval = 160.0 / 48_000

    /// Decodes `packet` (nil: drain at the end of the file) into sample buffers.
    /// - Parameters:
    ///   - from: samples before this playback time are dropped (after a seek).
    ///   - delay: added to every timestamp; positive plays the audio later.
    func decode(_ packet: UnsafePointer<AVPacket>?, from: TimeInterval?, delay: TimeInterval) -> [(buffer: CMSampleBuffer, end: TimeInterval)] {
        guard let context, let frame else { return [] }
        guard avcodec_send_packet(context, packet) >= 0 || packet == nil else { return [] }
        var output: [(CMSampleBuffer, TimeInterval)] = []
        while avcodec_receive_frame(context, frame) >= 0 {
            defer { av_frame_unref(frame) }
            convert(frame, from: from, delay: delay, into: &output)
        }
        if packet == nil, let last = takePending(early: true) { output.append(last) }
        return output
    }

    private func convert(_ frame: UnsafeMutablePointer<AVFrame>, from: TimeInterval?, delay: TimeInterval,
                         into output: inout [(CMSampleBuffer, TimeInterval)]) {
        let rate = frame.pointee.sample_rate
        guard rate > 0, frame.pointee.ch_layout.nb_channels > 0, frame.pointee.nb_samples > 0 else { return }
        guard prepare(rate: rate, frame: frame), let formatDescription else { return }
        let channels = outputChannels

        // Frames follow on from the last one. A container timestamp only resets the clock when it
        // is clearly elsewhere (a gap, a jump): Matroska rounds to milliseconds, and TrueHD frames
        // are 0.83 ms long, so trusting each one would make neighbouring buffers overlap or gap.
        let stamped = FFmpeg.seconds(frame.pointee.best_effort_timestamp, timeBase).map { $0 - startTime }
        var start: TimeInterval = if let nextTime, stamped.map({ abs($0 - nextTime) < Self.clockTolerance }) ?? true {
            nextTime
        } else {
            stamped ?? 0
        }
        let frameCount = Int(frame.pointee.nb_samples)
        nextTime = start + Double(frameCount) / Double(rate)

        // Convert (resampling is not needed: same rate, same layout, float interleaved out).
        var samples = [Float](repeating: 0, count: frameCount * Int(channels))
        guard let planes = frame.pointee.extended_data else { return }
        let converted: Int32 = samples.withUnsafeMutableBytes { buffer in
            // Interleaved output: one plane.
            var output: UnsafeMutablePointer<UInt8>? = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return planes.withMemoryRebound(to: UnsafePointer<UInt8>?.self, capacity: Int(frame.pointee.ch_layout.nb_channels)) { input in
                swr_convert(resampler, &output, Int32(frameCount), input, Int32(frameCount))
            }
        }
        guard converted > 0 else { return }
        var count = Int(converted)

        // Trim what lies before `from` (the seek target).
        var skip = 0
        if let from, start < from {
            skip = min(count, SafeMath.clampedInt((from - start) * Double(rate)))   // frame times come from the file
            start += Double(skip) / Double(rate)
            count -= skip
        }
        guard count > 0 else { return }
        start += delay

        // Onto the pending run if it carries straight on in the same format; else that run goes out first.
        if let run = pending, run.format !== formatDescription || abs(run.end - start) > 0.5 / Double(rate) {
            if let sent = takePending(early: true) { output.append(sent) }
        }
        let new = samples[(skip * Int(channels))..<((skip + count) * Int(channels))]
        if pending == nil {
            pending = Pending(samples: Array(new), start: start, frames: count, rate: rate, channels: channels, format: formatDescription)
        } else {
            pending!.samples.append(contentsOf: new)
            pending!.frames += count
        }
        if let run = pending, Double(run.frames) >= Self.bufferDuration * Double(rate), let sent = takePending(early: false) {
            output.append(sent)
        }
    }

    /// The pending run as one sample buffer, and its end; nothing pending after.
    /// - Parameter early: before a gap, a format change or the end: the only times a buffer may be
    ///   shorter than `bufferDuration`.
    private func takePending(early: Bool) -> (CMSampleBuffer, TimeInterval)? {
        guard let run = pending else { return nil }
        pending = nil
        assert(early || Double(run.frames) >= Self.bufferDuration * Double(run.rate) - 0.5,
               "a \(run.frames)-sample audio buffer: the renderer drops tiny ones (see Pending)")
        let byteCount = run.samples.count * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        guard byteCount > 0,
              CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: byteCount, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: byteCount,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &blockBuffer) == noErr,
              let blockBuffer,
              run.samples.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: blockBuffer,
                                                                          offsetIntoDestination: 0, dataLength: byteCount) }) == noErr
        else { return nil }
        let presentation = CMTime(seconds: run.start, preferredTimescale: run.rate)
        var sampleBuffer: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: blockBuffer, formatDescription: run.format,
                                                                   sampleCount: run.frames, presentationTimeStamp: presentation,
                                                                   packetDescriptions: nil, sampleBufferOut: &sampleBuffer) == noErr,
              let sampleBuffer else { return nil }
        return (sampleBuffer, run.end)
    }

    /// (Re)creates the converter and format description when the stream's format changes.
    private func prepare(rate: Int32, frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        let positions = Self.positions(of: frame.pointee.ch_layout)
        let key = FormatKey(rate: rate, sampleFormat: frame.pointee.format, channels: positions.map { Int32($0.rawValue) })
        if key == formatKey, resampler != nil { return true }
        let channels = Int32(positions.count)
        swr_free(&resampler)
        // Sample format conversion only: both sides "unspecified" with the same count, so channel i
        // stays channel i and nothing is ever rematrixed, whatever the file's layout.
        var layout = AVChannelLayout()
        layout.order = AV_CHANNEL_ORDER_UNSPEC
        layout.nb_channels = channels
        guard swr_alloc_set_opts2(&resampler, &layout, AV_SAMPLE_FMT_FLT, rate, &layout,
                                  AVSampleFormat(rawValue: frame.pointee.format), rate, 0, nil) >= 0,
              swr_init(resampler) >= 0 else { return false }

        var description = AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels) * 4, mFramesPerPacket: 1, mBytesPerFrame: UInt32(channels) * 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        let channelLayout = Self.pcmChannelLayout(positions)
        var formatDescription: CMAudioFormatDescription?
        guard channelLayout.withUnsafeBytes({ layout in
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: layout.count,
                                           layout: layout.baseAddress?.assumingMemoryBound(to: AudioChannelLayout.self),
                                           magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                           formatDescriptionOut: &formatDescription)
        }) == noErr else { return false }
        self.formatDescription = formatDescription
        outputChannels = channels
        formatKey = key
        return true
    }

    /// The speaker position of each channel, in buffer order, for any FFmpeg channel order. A layout
    /// that names no positions ("unspecified", e.g. some raw PCM) gets FFmpeg's usual layout for its
    /// count (6 → 5.1, 8 → 7.1), as other players do; with no usual layout the channels stay discrete.
    static func positions(of layout: AVChannelLayout) -> [AVChannel] {
        var layout = layout
        let count = layout.nb_channels
        if layout.order == AV_CHANNEL_ORDER_UNSPEC {
            av_channel_layout_default(&layout, count)
            if layout.order == AV_CHANNEL_ORDER_UNSPEC { return Array(repeating: AV_CHAN_UNKNOWN, count: Int(count)) }
        }
        return (0..<UInt32(max(0, count))).map { av_channel_layout_channel_from_index(&layout, $0) }
    }

    /// How far a container timestamp may stray from the running sample clock before it wins.
    static let clockTolerance: TimeInterval = 0.04

    /// The layout of decoded PCM for `AVSampleBufferAudioRenderer`: the Mono/Stereo tags for plain
    /// mono and stereo, else one channel description per channel, in buffer order. Never a channel
    /// bitmap: it can't express custom orders or most positions past 7.1, and FFmpeg's side pair
    /// lands on Core Audio's "surround direct" bits in it. Labels follow Apple's 7.1 convention (as
    /// VLC does): with a side pair present, sides are Ls/Rs and backs Rls/Rrs; otherwise the back
    /// pair is Ls/Rs (5.1 "back", quad). A position Core Audio has no label for stays a numbered
    /// discrete channel: kept, just not placed.
    static func pcmChannelLayout(_ positions: [AVChannel]) -> Data {
        if let tag = standardTag(for: positions) {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = tag
            return Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
        }
        return describedLayout(positions)
    }

    /// One channel description per channel, in buffer order (`pcmChannelLayout` without the tags).
    static func describedLayout(_ positions: [AVChannel]) -> Data {
        let hasSides = positions.contains(AV_CHAN_SIDE_LEFT) || positions.contains(AV_CHAN_SIDE_RIGHT)
        var discrete: UInt32 = 0
        let labels = positions.map { position -> AudioChannelLabel in
            if let label = label(for: position, hasSides: hasSides) { return label }
            defer { discrete += 1 }
            return kAudioChannelLabel_Discrete_0 | discrete
        }
        let size = MemoryLayout<AudioChannelLayout>.size + max(0, labels.count - 1) * MemoryLayout<AudioChannelDescription>.stride
        var data = Data(count: size)
        data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let layout = raw.baseAddress!.assumingMemoryBound(to: AudioChannelLayout.self)
            layout.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
            layout.pointee.mChannelBitmap = AudioChannelBitmap(rawValue: 0)
            layout.pointee.mNumberChannelDescriptions = UInt32(labels.count)
            let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
            let descriptions = (raw.baseAddress! + offset).assumingMemoryBound(to: AudioChannelDescription.self)
            for (index, label) in labels.enumerated() {
                descriptions[index] = AudioChannelDescription(mChannelLabel: label, mChannelFlags: [], mCoordinates: (0, 0, 0))
            }
        }
        return data
    }

    /// Core Audio's tag for the layouts whose channel order it names exactly as FFmpeg decodes
    /// them, labelled as `label(for:hasSides:)` would: the most widely understood way to say the
    /// same thing. Nil: described channel by channel.
    static func standardTag(for positions: [AVChannel]) -> AudioChannelLayoutTag? {
        let (fl, fr, fc, lfe) = (AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_CENTER, AV_CHAN_LOW_FREQUENCY)
        switch positions {
        case [fc]: return kAudioChannelLayoutTag_Mono
        case [fl, fr]: return kAudioChannelLayoutTag_Stereo
        // 5.1 (side) and 5.1 (back): L R C LFE Ls Rs.
        case [fl, fr, fc, lfe, AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT],
             [fl, fr, fc, lfe, AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT]: return kAudioChannelLayoutTag_MPEG_5_1_A
        // 7.1: L R C LFE Rls Rrs Ls Rs.
        case [fl, fr, fc, lfe, AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT, AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT]:
            return kAudioChannelLayoutTag_WAVE_7_1
        default: return nil
        }
    }

    /// Core Audio's label for an FFmpeg position (nil: none fits).
    static func label(for position: AVChannel, hasSides: Bool) -> AudioChannelLabel? {
        let raw = position.rawValue
        if raw >= AV_CHAN_AMBISONIC_BASE.rawValue, raw <= AV_CHAN_AMBISONIC_END.rawValue {
            // FFmpeg's ambisonics are ACN order, SN3D normalisation.
            return kAudioChannelLabel_HOA_SN3D | UInt32(raw - AV_CHAN_AMBISONIC_BASE.rawValue)
        }
        return switch position {
        case AV_CHAN_FRONT_LEFT: kAudioChannelLabel_Left
        case AV_CHAN_FRONT_RIGHT: kAudioChannelLabel_Right
        case AV_CHAN_FRONT_CENTER: kAudioChannelLabel_Center
        case AV_CHAN_LOW_FREQUENCY: kAudioChannelLabel_LFEScreen
        case AV_CHAN_BACK_LEFT: hasSides ? kAudioChannelLabel_RearSurroundLeft : kAudioChannelLabel_LeftSurround
        case AV_CHAN_BACK_RIGHT: hasSides ? kAudioChannelLabel_RearSurroundRight : kAudioChannelLabel_RightSurround
        case AV_CHAN_FRONT_LEFT_OF_CENTER: kAudioChannelLabel_LeftCenter
        case AV_CHAN_FRONT_RIGHT_OF_CENTER: kAudioChannelLabel_RightCenter
        case AV_CHAN_BACK_CENTER: kAudioChannelLabel_CenterSurround
        case AV_CHAN_SIDE_LEFT: kAudioChannelLabel_LeftSurround
        case AV_CHAN_SIDE_RIGHT: kAudioChannelLabel_RightSurround
        case AV_CHAN_TOP_CENTER: kAudioChannelLabel_TopCenterSurround
        case AV_CHAN_TOP_FRONT_LEFT: kAudioChannelLabel_VerticalHeightLeft
        case AV_CHAN_TOP_FRONT_CENTER: kAudioChannelLabel_VerticalHeightCenter
        case AV_CHAN_TOP_FRONT_RIGHT: kAudioChannelLabel_VerticalHeightRight
        case AV_CHAN_TOP_BACK_LEFT: kAudioChannelLabel_TopBackLeft
        case AV_CHAN_TOP_BACK_CENTER: kAudioChannelLabel_TopBackCenter
        case AV_CHAN_TOP_BACK_RIGHT: kAudioChannelLabel_TopBackRight
        case AV_CHAN_STEREO_LEFT: kAudioChannelLabel_LeftTotal
        case AV_CHAN_STEREO_RIGHT: kAudioChannelLabel_RightTotal
        case AV_CHAN_WIDE_LEFT: kAudioChannelLabel_LeftWide
        case AV_CHAN_WIDE_RIGHT: kAudioChannelLabel_RightWide
        case AV_CHAN_SURROUND_DIRECT_LEFT: kAudioChannelLabel_LeftSurroundDirect
        case AV_CHAN_SURROUND_DIRECT_RIGHT: kAudioChannelLabel_RightSurroundDirect
        case AV_CHAN_LOW_FREQUENCY_2: kAudioChannelLabel_LFE2
        case AV_CHAN_TOP_SIDE_LEFT: kAudioChannelLabel_LeftTopMiddle
        case AV_CHAN_TOP_SIDE_RIGHT: kAudioChannelLabel_RightTopMiddle
        case AV_CHAN_BOTTOM_FRONT_CENTER: kAudioChannelLabel_CenterBottom
        case AV_CHAN_BOTTOM_FRONT_LEFT: kAudioChannelLabel_LeftBottom
        case AV_CHAN_BOTTOM_FRONT_RIGHT: kAudioChannelLabel_RightBottom
        case AV_CHAN_SIDE_SURROUND_LEFT: kAudioChannelLabel_LeftSideSurround
        case AV_CHAN_SIDE_SURROUND_RIGHT: kAudioChannelLabel_RightSideSurround
        case AV_CHAN_TOP_SURROUND_LEFT: kAudioChannelLabel_LeftTopSurround
        case AV_CHAN_TOP_SURROUND_RIGHT: kAudioChannelLabel_RightTopSurround
        case AV_CHAN_BINAURAL_LEFT: kAudioChannelLabel_BinauralLeft
        case AV_CHAN_BINAURAL_RIGHT: kAudioChannelLabel_BinauralRight
        case AV_CHAN_UNUSED: kAudioChannelLabel_Unused
        default: nil
        }
    }

    /// FFmpeg's native channel mask uses the same bit order as Core Audio's channel bitmap for the
    /// first 18 channels (front left/right/centre, LFE, back, side, top…), so it maps directly.
    static func channelLayout(channels: Int32, mask: UInt64) -> AudioChannelLayout {
        var layout = AudioChannelLayout()
        if mask != 0, mask < 1 << 18, mask.nonzeroBitCount == Int(channels) {
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelBitmap
            layout.mChannelBitmap = AudioChannelBitmap(rawValue: UInt32(mask))
        } else {
            switch channels {
            case 1: layout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
            case 2: layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
            default: layout.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
            }
        }
        return layout
    }
}
