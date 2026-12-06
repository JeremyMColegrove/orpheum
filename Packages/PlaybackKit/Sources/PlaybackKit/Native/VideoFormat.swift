import CoreMedia
import CoreVideo
import Foundation
import Libavcodec
import Libavformat
import Libavutil
import MediaCore

/// How one video stream is handed to Apple's decoder: the format description (codec type, the
/// `avcC`/`hvcC`/`av1C` record, Dolby Vision's `dvcC`/`dvvC`, colour) and the per-packet conversion
/// to `CMSampleBuffer`s. Built from FFmpeg's codec parameters and the plan's video handling.
struct VideoFormat {
    let description: CMVideoFormatDescription
    let codecName: String
    /// Bytes in each NAL length prefix (H.264/HEVC); nil for AV1.
    let nalLengthSize: Int?
    let isDolbyVision: Bool
    /// Profile 7 shown as 8.1: each packet's enhancement layer is dropped and its RPU converted
    /// (`Profile7Conversion`).
    let convertsProfile7: Bool
    /// Frame duration, for packets without one (24 fps when the stream doesn't say).
    let frameDuration: CMTime
    /// Frames per second, from the stream; nil: unknown (variable, or not in the header).
    let frameRate: Double?
    /// Why the plan's Dolby Vision isn't output (the stream plays as its base layer); nil: it is,
    /// or the plan didn't ask for it.
    let dolbyVisionLoss: String?

    /// Dolby Vision decoder configuration, from the container (`AV_PKT_DATA_DOVI_CONF`).
    struct DolbyVisionConfiguration: Equatable {
        let versionMajor, versionMinor, profile, level: UInt8
        let rpuPresent, enhancementLayerPresent, baseLayerPresent: Bool
        let compatibility: UInt8

        /// The ISO BMFF box: `dvcC` up to profile 7, `dvvC` for 8–10. 24 bytes.
        var box: (name: String, data: Data) {
            var bytes = [UInt8](repeating: 0, count: 24)
            bytes[0] = versionMajor
            bytes[1] = versionMinor
            let packed = UInt16(profile & 0x7F) << 9 | UInt16(level & 0x3F) << 3
                | (rpuPresent ? 1 << 2 : 0) | (enhancementLayerPresent ? 1 << 1 : 0) | (baseLayerPresent ? 1 : 0)
            bytes[2] = UInt8(packed >> 8)
            bytes[3] = UInt8(packed & 0xFF)
            bytes[4] = (compatibility & 0x0F) << 4
            return (profile <= 7 ? "dvcC" : "dvvC", Data(bytes))
        }
    }

    enum FormatError: Error, Equatable {
        case unsupported(String)
        /// The `hvcC` has no VPS/SPS/PPS: rebuild it from the first packet and try again.
        case missingParameterSets
    }

    static func dolbyVision(_ parameters: UnsafePointer<AVCodecParameters>) -> DolbyVisionConfiguration? {
        guard let side = av_packet_side_data_get(parameters.pointee.coded_side_data, parameters.pointee.nb_coded_side_data,
                                                 AV_PKT_DATA_DOVI_CONF),
              side.pointee.size >= MemoryLayout<AVDOVIDecoderConfigurationRecord>.size else { return nil }
        let record = UnsafeRawPointer(side.pointee.data).load(as: AVDOVIDecoderConfigurationRecord.self)
        return DolbyVisionConfiguration(versionMajor: record.dv_version_major, versionMinor: record.dv_version_minor,
                                        profile: record.dv_profile, level: record.dv_level,
                                        rpuPresent: record.rpu_present_flag != 0, enhancementLayerPresent: record.el_present_flag != 0,
                                        baseLayerPresent: record.bl_present_flag != 0, compatibility: record.dv_bl_signal_compatibility_id)
    }

    /// - Parameters:
    ///   - frameRate: the stream's average frame rate, for packets without a duration.
    ///   - plan: the plan's video handling; nil: Dolby Vision profiles 5 and 8 as-is, others as HEVC.
    ///   - configuration: replaces the stream's configuration record (an `hvcC` rebuilt with the
    ///     parameter sets it lacked, see `HEVCParameterSets`).
    static func make(parameters: UnsafePointer<AVCodecParameters>, frameRate: AVRational, plan: VideoPlan?,
                     configuration: Data? = nil) throws -> VideoFormat {
        let codec = parameters.pointee.codec_id
        let name = FFmpeg.codecName(codec)
        let width = parameters.pointee.width, height = parameters.pointee.height
        guard width > 0, height > 0 else { throw FormatError.unsupported("\(name) without a frame size") }
        let extradata: Data? = configuration
            ?? parameters.pointee.extradata.map { Data(bytes: $0, count: Int(parameters.pointee.extradata_size)) }

        var atoms: [String: Any] = [:]
        var codecType: CMVideoCodecType
        var nalLengthSize: Int?
        var isDolbyVision = false
        var convertsProfile7 = false
        var dolbyVisionLoss: String?
        var dolbyVisionConfiguration: DolbyVisionConfiguration?

        switch codec {
        case AV_CODEC_ID_H264:
            guard let record = extradata, record.count >= 7, record.first == 1 else {
                throw FormatError.unsupported("H.264 without an avcC record (Annex B streams aren't supported yet)")
            }
            codecType = kCMVideoCodecType_H264
            atoms["avcC"] = record
            nalLengthSize = Int(record[record.startIndex + 4] & 0x03) + 1
        case AV_CODEC_ID_HEVC:
            guard let record = extradata, record.count >= 23, record.first == 1 else {
                throw FormatError.unsupported("HEVC without an hvcC record (Annex B streams aren't supported yet)")
            }
            guard HEVCParameterSets.isComplete(record) else {
                throw FormatError.missingParameterSets
            }
            nalLengthSize = HEVCParameterSets.nalLengthSize(record)
            atoms["hvcC"] = record
            codecType = kCMVideoCodecType_HEVC
            let configuration = dolbyVision(parameters)
            switch plan?.dolbyVision {
            case .native?:
                guard configuration != nil else {   // The server said Dolby Vision, the file doesn't: plain HEVC.
                    dolbyVisionLoss = "the file has no Dolby Vision configuration"
                    break
                }
                isDolbyVision = true
            case .convertToProfile8?:
                // Only a profile 7 base layer with its RPUs in the same stream (single-track MKV) can
                // be converted. Anything else plays as its HDR10 base layer.
                guard let configuration, configuration.profile == 7, configuration.rpuPresent, configuration.baseLayerPresent,
                      nalLengthSize != nil else {
                    dolbyVisionLoss = switch configuration {
                    case nil: "the file has no Dolby Vision configuration"
                    case let configuration? where configuration.profile != 7: "profile \(configuration.profile), not 7"
                    case let configuration? where !configuration.rpuPresent: "no RPUs in the video stream (dual-track profile 7)"
                    default: "profile 7 without a base layer in this stream"
                    }
                    break
                }
                isDolbyVision = true
                convertsProfile7 = true
                dolbyVisionConfiguration = DolbyVisionConfiguration(
                    versionMajor: 1, versionMinor: 0, profile: 8, level: configuration.level, rpuPresent: true,
                    enhancementLayerPresent: false, baseLayerPresent: true, compatibility: 1)
            case .mpvToneMapped?:
                throw FormatError.unsupported("the plan is for MPV")
            case .baseLayer?, DolbyVisionHandling.none?:
                break
            case nil:
                isDolbyVision = configuration.map { [5, 8].contains($0.profile) } ?? false
            }
            if isDolbyVision, let configuration = dolbyVisionConfiguration ?? configuration {
                let box = configuration.box
                atoms[box.name] = box.data
                codecType = kCMVideoCodecType_DolbyVisionHEVC
            }
        case AV_CODEC_ID_AV1:
            guard let record = extradata, record.count >= 4, record.first == 0x81 else {
                throw FormatError.unsupported("AV1 without an av1C record")
            }
            codecType = kCMVideoCodecType_AV1
            atoms["av1C"] = record
        default:
            throw FormatError.unsupported("\(name) isn't decoded by the native engine")
        }

        // Colour: the stream's own VUI first (VideoToolbox doesn't read it from the atoms, and decodes
        // HDR as BT.709 without these keys), then what the container states.
        var extensions: [CFString: Any] = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms]
        let fromStream: [CFString: Any] = switch codec {
        case AV_CODEC_ID_HEVC: (atoms["hvcC"] as? Data).map { streamColorExtensions(hevcConfiguration: $0) } ?? [:]
        case AV_CODEC_ID_H264: (atoms["avcC"] as? Data).map { streamColorExtensions(avcConfiguration: $0) } ?? [:]
        default: [:]
        }
        extensions.merge(fromStream) { current, _ in current }
        extensions.merge(colorExtensions(parameters)) { current, _ in current }
        extensions.merge(hdrMetadataExtensions(parameters)) { current, _ in current }
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: nil, codecType: codecType, width: width, height: height,
                                                    extensions: extensions as CFDictionary, formatDescriptionOut: &description)
        guard status == noErr, let description else {
            throw FormatError.unsupported("\(name): format description refused (\(status))")
        }
        let known = frameRate.num > 0 && frameRate.den > 0
        let rate = known ? frameRate : AVRational(num: 24, den: 1)
        return VideoFormat(description: description, codecName: name, nalLengthSize: nalLengthSize,
                           isDolbyVision: isDolbyVision, convertsProfile7: convertsProfile7,
                           frameDuration: CMTime(value: CMTimeValue(rate.den), timescale: CMTimeScale(rate.num)),
                           frameRate: known ? Double(frameRate.num) / Double(frameRate.den) : nil,
                           dolbyVisionLoss: dolbyVisionLoss)
    }

    /// The format-description keys that describe colour and geometry, as VideoToolbox derives them
    /// from parameter sets. (CFString constants are immutable; the array is never changed.)
    nonisolated(unsafe) static let streamDerivedKeys: [CFString] = [
        kCMFormatDescriptionExtension_ColorPrimaries, kCMFormatDescriptionExtension_TransferFunction,
        kCMFormatDescriptionExtension_YCbCrMatrix, kCMFormatDescriptionExtension_FullRangeVideo,
        kCMFormatDescriptionExtension_ChromaLocationTopField, kCMFormatDescriptionExtension_ChromaLocationBottomField,
        kCMFormatDescriptionExtension_PixelAspectRatio, kCMFormatDescriptionExtension_FieldCount,
        kCMFormatDescriptionExtension_FieldDetail,
    ]

    /// Colour keys from an `hvcC` record's VPS/SPS/PPS, parsed by VideoToolbox.
    static func streamColorExtensions(hevcConfiguration record: Data) -> [CFString: Any] {
        let bytes = [UInt8](record)
        guard bytes.count >= 23 else { return [:] }
        var sets: [[UInt8]] = []
        var position = 23
        for _ in 0..<Int(bytes[22]) {
            guard position + 3 <= bytes.count else { return [:] }
            let type = bytes[position] & 0x3F
            let count = Int(bytes[position + 1]) << 8 | Int(bytes[position + 2])
            position += 3
            for _ in 0..<count {
                guard position + 2 <= bytes.count else { return [:] }
                let length = Int(bytes[position]) << 8 | Int(bytes[position + 1])
                position += 2
                guard position + length <= bytes.count else { return [:] }
                if (32...34).contains(type) { sets.append(Array(bytes[position..<(position + length)])) }
                position += length
            }
        }
        let lengthSize = Int32(bytes[21] & 0x03) + 1
        return derivedExtensions(sets) { pointers, sizes, description in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                                                                parameterSetSizes: sizes, nalUnitHeaderLength: lengthSize, extensions: nil,
                                                                formatDescriptionOut: description)
        }
    }

    /// Colour keys from an `avcC` record's SPS/PPS, parsed by VideoToolbox.
    static func streamColorExtensions(avcConfiguration record: Data) -> [CFString: Any] {
        let bytes = [UInt8](record)
        guard bytes.count >= 7 else { return [:] }
        var sets: [[UInt8]] = []
        var position = 5
        for kind in 0..<2 {
            guard position < bytes.count else { return [:] }
            let count = kind == 0 ? Int(bytes[position] & 0x1F) : Int(bytes[position])
            position += 1
            for _ in 0..<count {
                guard position + 2 <= bytes.count else { return [:] }
                let length = Int(bytes[position]) << 8 | Int(bytes[position + 1])
                position += 2
                guard position + length <= bytes.count else { return [:] }
                sets.append(Array(bytes[position..<(position + length)]))
                position += length
            }
        }
        let lengthSize = Int32(bytes[4] & 0x03) + 1
        return derivedExtensions(sets) { pointers, sizes, description in
            CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                                                                parameterSetSizes: sizes, nalUnitHeaderLength: lengthSize,
                                                                formatDescriptionOut: description)
        }
    }

    private static func derivedExtensions(
        _ sets: [[UInt8]],
        _ create: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>, UnsafeMutablePointer<CMFormatDescription?>) -> OSStatus
    ) -> [CFString: Any] {
        guard !sets.isEmpty else { return [:] }
        let sizes = sets.map(\.count)
        // Copies with stable addresses for the duration of the call.
        let buffers = sets.map { set -> UnsafeMutablePointer<UInt8> in
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            buffer.initialize(from: set, count: set.count)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0) }
        var description: CMFormatDescription?
        let status = pointers.withUnsafeBufferPointer { pointerBuffer in
            sizes.withUnsafeBufferPointer { sizeBuffer in
                create(pointerBuffer.baseAddress!, sizeBuffer.baseAddress!, &description)
            }
        }
        guard status == noErr, let description,
              let all = CMFormatDescriptionGetExtensions(description) as? [CFString: Any] else { return [:] }
        return all.filter { streamDerivedKeys.contains($0.key) }
    }

    /// Colour signalling the container states (e.g. Matroska's Colour element), used where the
    /// stream itself says nothing.
    static func colorExtensions(_ parameters: UnsafePointer<AVCodecParameters>) -> [CFString: Any] {
        var extensions: [CFString: Any] = [:]
        switch parameters.pointee.color_primaries {
        case AVCOL_PRI_BT709: extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCVImageBufferColorPrimaries_ITU_R_709_2
        case AVCOL_PRI_BT2020: extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCVImageBufferColorPrimaries_ITU_R_2020
        case AVCOL_PRI_SMPTE432: extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCVImageBufferColorPrimaries_P3_D65
        case AVCOL_PRI_SMPTE431: extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCVImageBufferColorPrimaries_DCI_P3
        // SD: PAL (EBU 3213) and NTSC (SMPTE C; 240M shares its primaries).
        case AVCOL_PRI_BT470BG: extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCVImageBufferColorPrimaries_EBU_3213
        case AVCOL_PRI_SMPTE170M, AVCOL_PRI_SMPTE240M:
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCVImageBufferColorPrimaries_SMPTE_C
        default: break
        }
        switch parameters.pointee.color_trc {
        // BT.601's transfer is BT.709's; CoreVideo has no separate key for it.
        case AVCOL_TRC_BT709, AVCOL_TRC_SMPTE170M:
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCVImageBufferTransferFunction_ITU_R_709_2
        case AVCOL_TRC_BT2020_10, AVCOL_TRC_BT2020_12:
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCVImageBufferTransferFunction_ITU_R_2020
        case AVCOL_TRC_SMPTE240M: extensions[kCMFormatDescriptionExtension_TransferFunction] = kCVImageBufferTransferFunction_SMPTE_240M_1995
        case AVCOL_TRC_SMPTE2084: extensions[kCMFormatDescriptionExtension_TransferFunction] = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case AVCOL_TRC_ARIB_STD_B67: extensions[kCMFormatDescriptionExtension_TransferFunction] = kCVImageBufferTransferFunction_ITU_R_2100_HLG
        default: break
        }
        switch parameters.pointee.color_space {
        case AVCOL_SPC_BT709: extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        case AVCOL_SPC_BT2020_NCL: extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCVImageBufferYCbCrMatrix_ITU_R_2020
        // SD (PAL and NTSC use the same matrix). Without it, SD decodes with BT.709's: wrong skin tones.
        case AVCOL_SPC_BT470BG, AVCOL_SPC_SMPTE170M:
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case AVCOL_SPC_SMPTE240M: extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCVImageBufferYCbCrMatrix_SMPTE_240M_1995
        // BT.2020 constant luminance has no CoreVideo matrix; left untagged (rare outside test streams).
        default: break
        }
        if parameters.pointee.color_range == AVCOL_RANGE_JPEG {
            extensions[kCMFormatDescriptionExtension_FullRangeVideo] = true
        }
        return extensions
    }

    /// HDR10 static metadata the container states (Matroska's MasteringMetadata, MP4's `mdcv`/`clli`),
    /// in the format description's big-endian SEI layout, so the system tone-maps with the
    /// mastering display's real range rather than a guess.
    static func hdrMetadataExtensions(_ parameters: UnsafePointer<AVCodecParameters>) -> [CFString: Any] {
        var extensions: [CFString: Any] = [:]
        let side = parameters.pointee.coded_side_data, count = parameters.pointee.nb_coded_side_data
        if let entry = av_packet_side_data_get(side, count, AV_PKT_DATA_MASTERING_DISPLAY_METADATA),
           entry.pointee.size >= MemoryLayout<AVMasteringDisplayMetadata>.size {
            let metadata = UnsafeRawPointer(entry.pointee.data).load(as: AVMasteringDisplayMetadata.self)
            if let data = masteringDisplayColorVolume(metadata) {
                extensions[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] = data
            }
        }
        if let entry = av_packet_side_data_get(side, count, AV_PKT_DATA_CONTENT_LIGHT_LEVEL),
           entry.pointee.size >= MemoryLayout<AVContentLightMetadata>.size {
            let light = UnsafeRawPointer(entry.pointee.data).load(as: AVContentLightMetadata.self)
            if light.MaxCLL > 0 || light.MaxFALL > 0 {
                extensions[kCMFormatDescriptionExtension_ContentLightLevelInfo] = contentLightLevel(maxCLL: light.MaxCLL, maxFALL: light.MaxFALL)
            }
        }
        return extensions
    }

    /// 24 bytes: display primaries G, B, R (x, y in 0.00002 units), white point, max and min
    /// luminance (0.0001 cd/m²), as SMPTE ST 2086 / the HEVC SEI. Nil unless primaries and
    /// luminance are both known.
    static func masteringDisplayColorVolume(_ metadata: AVMasteringDisplayMetadata) -> Data? {
        guard metadata.has_primaries != 0, metadata.has_luminance != 0 else { return nil }
        func scaled(_ value: AVRational, _ factor: Double) -> UInt64? {
            guard value.den != 0 else { return nil }
            let result = (Double(value.num) / Double(value.den) * factor).rounded()
            return result >= 0 ? UInt64(result) : nil
        }
        let primaries = withUnsafeBytes(of: metadata.display_primaries) { Array($0.bindMemory(to: AVRational.self)) }
        let whitePoint = withUnsafeBytes(of: metadata.white_point) { Array($0.bindMemory(to: AVRational.self)) }
        guard primaries.count == 6, whitePoint.count == 2 else { return nil }
        var bytes: [UInt8] = []
        func append(_ value: UInt64, size: Int) { bytes += (0..<size).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        // FFmpeg stores R, G, B; the SEI order is G, B, R.
        for colour in [1, 2, 0] {
            guard let x = scaled(primaries[colour * 2], 50_000), let y = scaled(primaries[colour * 2 + 1], 50_000),
                  x <= 0xFFFF, y <= 0xFFFF else { return nil }
            append(x, size: 2)
            append(y, size: 2)
        }
        guard let whiteX = scaled(whitePoint[0], 50_000), let whiteY = scaled(whitePoint[1], 50_000),
              let maximum = scaled(metadata.max_luminance, 10_000), let minimum = scaled(metadata.min_luminance, 10_000),
              whiteX <= 0xFFFF, whiteY <= 0xFFFF, maximum <= UInt64(UInt32.max), minimum <= UInt64(UInt32.max) else { return nil }
        append(whiteX, size: 2)
        append(whiteY, size: 2)
        append(maximum, size: 4)
        append(minimum, size: 4)
        return Data(bytes)
    }

    /// 4 bytes: MaxCLL and MaxFALL, big-endian.
    static func contentLightLevel(maxCLL: UInt32, maxFALL: UInt32) -> Data {
        let cll = UInt16(min(maxCLL, 0xFFFF)), fall = UInt16(min(maxFALL, 0xFFFF))
        return Data([UInt8(cll >> 8), UInt8(cll & 0xFF), UInt8(fall >> 8), UInt8(fall & 0xFF)])
    }

    /// The packet as a ready sample buffer, timed in playback time (the file's start time removed).
    /// - Parameters:
    ///   - displayFrom: frames before this time are decoded (later frames need them) but not shown.
    ///   - failedRPUs: increased by the profile 7 RPUs that couldn't be converted. A packet that
    ///     can't be split into NAL units is dropped and counts as one: its enhancement layer and
    ///     profile 7 RPU must not reach the profile 8 decoder.
    func sampleBuffer(_ packet: UnsafePointer<AVPacket>, timeBase: AVRational, startTime: TimeInterval,
                      displayFrom: TimeInterval?, failedRPUs: inout Int) -> (buffer: CMSampleBuffer, end: TimeInterval)? {
        guard packet.pointee.size > 0, let data = packet.pointee.data else { return nil }
        let original = UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))
        var converted: [UInt8]?
        if convertsProfile7, let nalLengthSize {
            guard let output = Profile7Conversion.convert(original, nalLengthSize: nalLengthSize) else {
                failedRPUs += 1
                return nil
            }
            converted = output.bytes
            failedRPUs += output.failedRPUs
        }
        return converted.withBytes(or: original) { bytes in
            sampleBuffer(bytes, packet: packet, timeBase: timeBase, startTime: startTime, displayFrom: displayFrom)
        }
    }

    private func sampleBuffer(_ bytes: UnsafeRawBufferPointer, packet: UnsafePointer<AVPacket>, timeBase: AVRational, startTime: TimeInterval,
                              displayFrom: TimeInterval?) -> (buffer: CMSampleBuffer, end: TimeInterval)? {
        let size = bytes.count
        guard size > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: size,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &blockBuffer) == noErr,
              let blockBuffer,
              CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0,
                                            dataLength: size) == noErr
        else { return nil }

        let offset = CMTime(seconds: startTime, preferredTimescale: 90_000)
        let pts = Self.time(packet.pointee.pts, timeBase) ?? Self.time(packet.pointee.dts, timeBase)
        guard let pts else { return nil }
        // A broken or crafted duration can overflow the scaling: fall back to the frame rate's.
        let duration = packet.pointee.duration > 0
            ? SafeMath.multiplied(packet.pointee.duration, Int64(timeBase.num)).map { CMTime(value: $0, timescale: timeBase.den) } ?? frameDuration
            : frameDuration
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: CMTimeSubtract(pts, offset),
                                        decodeTimeStamp: Self.time(packet.pointee.dts, timeBase).map { CMTimeSubtract($0, offset) } ?? .invalid)
        var sampleSize = size
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: blockBuffer, formatDescription: description, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer) == noErr,
              let sampleBuffer else { return nil }

        let presentation = timing.presentationTimeStamp.seconds
        let isKeyframe = packet.pointee.flags & AV_PKT_FLAG_KEY != 0
        let hidden = displayFrom.map { presentation < $0 - 0.001 } ?? false
        if !isKeyframe || hidden,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            if !isKeyframe {
                CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            if hidden {
                CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return (sampleBuffer, presentation + duration.seconds)
    }

    static func time(_ value: Int64, _ base: AVRational) -> CMTime? {
        // nil on overflow too: the packet has no usable time and is dropped, rather than trapping.
        guard value != FFmpeg.noTimestamp, base.den > 0, let scaled = SafeMath.multiplied(value, Int64(base.num)) else { return nil }
        return CMTime(value: scaled, timescale: base.den)
    }
}

private extension Optional where Wrapped == [UInt8] {
    /// Runs `body` on these bytes when there are some, otherwise on `fallback`.
    func withBytes<T>(or fallback: UnsafeRawBufferPointer, _ body: (UnsafeRawBufferPointer) -> T) -> T {
        switch self {
        case let bytes?: bytes.withUnsafeBytes(body)
        case nil: body(fallback)
        }
    }
}
