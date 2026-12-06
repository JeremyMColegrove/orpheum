import Foundation

/// A Dolby Vision RPU (reference processing unit: the per-frame metadata), parsed far enough to be
/// rewritten, and written back bit for bit.
///
/// A Swift port of the parts of quietvoid's `dolby_vision` crate (libdovi, MIT; the reference every
/// player uses) that the profile 7 → 8.1 conversion needs: the header, the mapping (reshaping curves
/// and NLQ), and the display-management fixed fields. Extension metadata blocks (L1–L11, L254, L255)
/// are length-prefixed and copied as raw bits, since the conversion doesn't change them.
///
/// Writing an unmodified RPU reproduces its input exactly (same CRC), which the tests check on real
/// profile 7 RPUs.
struct DolbyVisionRPU: Equatable {
    enum ParseError: Error, Equatable {
        case tooShort
        case badPrefix
        case badFinalByte
        case crcMismatch
        case truncated
        case invalid(String)
        /// Polynomial interpolation (`linear_interp_flag`) isn't implemented by libdovi either.
        case unsupported(String)
    }

    struct Header: Equatable {
        var rpuType: UInt8 = 2
        var rpuFormat: UInt16 = 0
        var vdrRPUProfile: UInt8 = 0
        var vdrRPULevel: UInt8 = 0
        var vdrSequenceInfoPresent = false
        var chromaResamplingExplicitFilter = false
        var coefficientDataType: UInt8 = 0
        var coefficientLog2Denom: UInt64 = 0
        var vdrRPUNormalizedIDC: UInt8 = 0
        var blVideoFullRange = false
        var blBitDepthMinus8: UInt64 = 0
        /// The `el_bit_depth_minus8` syntax element: its low byte is the depth, the rest `ext_mapping_idc`.
        var elBitDepthField: UInt64 = 0
        var vdrBitDepthMinus8: UInt64 = 0
        var spatialResamplingFilter = false
        var reservedZero3Bits: UInt8 = 0
        var elSpatialResamplingFilter = false
        var disableResidual = false
        var vdrDMMetadataPresent = false
        var usePreviousVDRRPU = false
        var previousVDRRPUID: UInt64 = 0

        var hasBitDepths: Bool { rpuFormat & 0x700 == 0 }
        var elBitDepth: Int { Int(elBitDepthField & 0xFF) + 8 }
        var blBitDepth: Int { Int(blBitDepthMinus8) + 8 }

        /// Bits in each coefficient's fractional part.
        func coefficientLength() throws -> Int {
            switch coefficientDataType {
            case 0:
                // Read before `validate`, so bound it here: a crafted value past Int.max would trap.
                guard coefficientLog2Denom <= 23 else { throw ParseError.invalid("coefficient_log2_denom \(coefficientLog2Denom)") }
                return Int(coefficientLog2Denom)
            case 1: return 32
            default: throw ParseError.invalid("coefficient_data_type \(coefficientDataType)")
            }
        }

        /// The profile these fields describe (libdovi's `get_dovi_profile`); 0 when none fits.
        var profile: Int {
            switch vdrRPUProfile {
            case 0 where blVideoFullRange: 5
            case 1:
                if elSpatialResamplingFilter && !disableResidual { vdrBitDepthMinus8 == 4 ? 7 : 4 } else { 8 }
            default: 0
            }
        }
    }

    /// A coefficient: the integer part (only when `coefficient_data_type` is 0) and the fraction.
    struct Coefficient: Equatable {
        var integer: Int64?
        var fraction: UInt64
    }

    enum Piece: Equatable {
        case polynomial(orderMinus1: UInt64, coefficients: [Coefficient])
        case mmr(orderMinus1: UInt8, constant: Coefficient, coefficients: [[Coefficient]])
    }

    struct Curve: Equatable {
        var pivots: [UInt16]
        var pieces: [Piece] = []
    }

    struct NLQ: Equatable {
        var offset: [UInt64] = []
        var vdrInMaxInt: [UInt64?] = []
        var vdrInMax: [UInt64] = []
        var slopeInt: [UInt64?] = []
        var slope: [UInt64] = []
        var thresholdInt: [UInt64?] = []
        var threshold: [UInt64] = []

        /// MEL (minimal enhancement layer): the EL adds nothing (libdovi's `is_mel`).
        var isMinimal: Bool {
            offset.allSatisfy { $0 == 0 } && vdrInMaxInt.allSatisfy { $0 == nil || $0 == 1 } && vdrInMax.allSatisfy { $0 == 0 }
                && slopeInt.allSatisfy { ($0 ?? 0) == 0 } && slope.allSatisfy { $0 == 0 }
                && thresholdInt.allSatisfy { ($0 ?? 0) == 0 } && threshold.allSatisfy { $0 == 0 }
        }
    }

    struct Mapping: Equatable {
        var vdrRPUID: UInt64 = 0
        var mappingColorSpace: UInt64 = 0
        var mappingChromaFormat: UInt64 = 0
        var curves: [Curve] = []
        /// `nlq_method_idc` and the two NLQ prediction pivots, present when the residual is enabled.
        var nlqMethod: UInt8?
        var nlqPredictionPivots: [UInt16]?
        var xPartitionsMinus1: UInt64 = 0
        var yPartitionsMinus1: UInt64 = 0
        var nlq: NLQ?
    }

    /// One extension metadata block, kept as its raw payload.
    struct ExtensionBlock: Equatable {
        var level: UInt8
        var lengthBytes: UInt64
        /// Exactly `lengthBytes` bytes: the block's fields and its padding, as read.
        var payload: [UInt8]
    }

    struct DisplayManagement: Equatable {
        /// `reserved_zero_3bits == 1`: only the three IDs, no colour fields.
        var compressed = false
        var affectedID: UInt64 = 0
        var currentID: UInt64 = 0
        var sceneRefresh: UInt64 = 0
        var yccToRGB: [Int16] = []          // 9
        var yccToRGBOffsets: [UInt32] = []  // 3
        var rgbToLMS: [Int16] = []          // 9
        var signalEOTF: UInt16 = 0
        var signalEOTFParam0: UInt16 = 0
        var signalEOTFParam1: UInt16 = 0
        var signalEOTFParam2: UInt32 = 0
        var signalBitDepth: UInt8 = 0
        var signalColorSpace: UInt8 = 0
        var signalChromaFormat: UInt8 = 0
        var signalFullRange: UInt8 = 0
        var sourceMinPQ: UInt16 = 0
        var sourceMaxPQ: UInt16 = 0
        var sourceDiagonal: UInt16 = 0
        var cmv29: [ExtensionBlock] = []
        /// Content mapping v4.0 blocks; nil when the RPU has none (not the same as an empty list).
        var cmv40: [ExtensionBlock]?

        /// Profile 8.1's YCbCr → RGB and RGB → LMS matrices (libdovi `set_p81_coeffs`).
        mutating func setProfile81Coefficients() {
            yccToRGB = [9574, 0, 13802, 9574, -1540, -5348, 9574, 17610, 0]
            yccToRGBOffsets = [16_777_216, 134_217_728, 134_217_728]
            rgbToLMS = [7222, 8771, 390, 2654, 12430, 1300, 0, 422, 15962]
            signalColorSpace = 0
        }
    }

    var header = Header()
    var mapping: Mapping?
    var displayManagement: DisplayManagement?
    /// Bytes between the aligned end of the syntax and the CRC (normally none).
    var remaining: [UInt8] = []
    /// The CRC as read. `payload()` always computes a fresh one.
    var crc: UInt32 = 0
    var trailingZeroes = 0

    var profile: Int { header.profile }

    enum EnhancementLayer: Equatable { case minimal, full }

    /// MEL or FEL, from the NLQ parameters; nil without an enhancement layer (or on a
    /// `use_prev_vdr_rpu` RPU, which has no mapping).
    var enhancementLayer: EnhancementLayer? {
        mapping?.nlq.map { $0.isMinimal ? .minimal : .full }
    }

    // MARK: Parsing

    /// Parses an RPU payload (starting with the `0x19` prefix, emulation prevention removed).
    init(payload data: [UInt8]) throws {
        let trailing = data.reversed().prefix { $0 == 0 }.count
        let end = data.count - trailing
        guard end >= 7 else { throw ParseError.tooShort }
        guard data[0] == 0x19 else { throw ParseError.badPrefix }
        guard data[end - 1] == 0x80 else { throw ParseError.badFinalByte }
        let crcStart = end - 5
        let computed = CRC32MPEG2.checksum(data[1..<crcStart])

        var reader = BitReader(Array(data[0..<end]))
        _ = try reader.bits(8)
        header = try Self.parseHeader(&reader)
        try Self.validate(header)
        if !header.usePreviousVDRRPU {
            mapping = try Self.parseMapping(&reader, header: header)
        }
        if header.vdrDMMetadataPresent {
            displayManagement = try Self.parseDisplayManagement(&reader, header: header)
        }
        while !reader.isByteAligned {
            guard try !reader.bit() else { throw ParseError.invalid("rpu_alignment_zero_bit") }
        }
        guard reader.remaining >= 40 else { throw ParseError.truncated }
        while reader.remaining > 40 { remaining.append(UInt8(try reader.bits(8))) }
        crc = UInt32(try reader.bits(32))
        guard crc == computed else { throw ParseError.crcMismatch }
        trailingZeroes = trailing
    }

    private static func validate(_ header: Header) throws {
        guard header.rpuType == 2 else { throw ParseError.invalid("rpu_type \(header.rpuType)") }
        guard header.vdrRPULevel == 0 else { throw ParseError.invalid("vdr_rpu_level") }
        guard header.blBitDepthMinus8 == 2, header.elBitDepthField & 0xFF == 2 else { throw ParseError.invalid("bit depth") }
        guard header.vdrBitDepthMinus8 <= 6, header.coefficientLog2Denom <= 23 else { throw ParseError.invalid("vdr depth / denominator") }
    }

    private static func parseHeader(_ reader: inout BitReader) throws -> Header {
        var header = Header()
        header.rpuType = UInt8(try reader.bits(6))
        header.rpuFormat = UInt16(try reader.bits(11))
        header.vdrRPUProfile = UInt8(try reader.bits(4))
        header.vdrRPULevel = UInt8(try reader.bits(4))
        header.vdrSequenceInfoPresent = try reader.bit()
        if header.vdrSequenceInfoPresent {
            header.chromaResamplingExplicitFilter = try reader.bit()
            header.coefficientDataType = UInt8(try reader.bits(2))
            if header.coefficientDataType == 0 { header.coefficientLog2Denom = try reader.ue() }
            header.vdrRPUNormalizedIDC = UInt8(try reader.bits(2))
            header.blVideoFullRange = try reader.bit()
            if header.hasBitDepths {
                header.blBitDepthMinus8 = try reader.ue()
                header.elBitDepthField = try reader.ue()
                header.vdrBitDepthMinus8 = try reader.ue()
                header.spatialResamplingFilter = try reader.bit()
                header.reservedZero3Bits = UInt8(try reader.bits(3))
                header.elSpatialResamplingFilter = try reader.bit()
                header.disableResidual = try reader.bit()
            }
            _ = try header.coefficientLength()
        }
        header.vdrDMMetadataPresent = try reader.bit()
        header.usePreviousVDRRPU = try reader.bit()
        if header.usePreviousVDRRPU { header.previousVDRRPUID = try reader.ue() }
        return header
    }

    private static func coefficient(_ reader: inout BitReader, _ header: Header, length: Int) throws -> Coefficient {
        let integer: Int64? = header.coefficientDataType == 0 ? try reader.se() : nil
        return Coefficient(integer: integer, fraction: try reader.bits(length))
    }

    private static func parseMapping(_ reader: inout BitReader, header: Header) throws -> Mapping {
        var mapping = Mapping()
        mapping.vdrRPUID = try reader.ue()
        mapping.mappingColorSpace = try reader.ue()
        mapping.mappingChromaFormat = try reader.ue()
        let blDepth = header.blBitDepth
        for _ in 0..<3 {
            // Checked before adding: `ue()` reaches 2^64-2, and the sum would trap.
            let pivotsMinus2 = try reader.ue()
            guard pivotsMinus2 <= 7 else { throw ParseError.invalid("num_pivots") }
            let count = pivotsMinus2 + 2
            var pivots: [UInt16] = []
            for _ in 0..<count { pivots.append(UInt16(try reader.bits(blDepth))) }
            mapping.curves.append(Curve(pivots: pivots))
        }
        if header.hasBitDepths && !header.disableResidual {
            let method = UInt8(try reader.bits(3))
            guard method == 0 else { throw ParseError.invalid("nlq_method_idc \(method)") }
            mapping.nlqMethod = method
            mapping.nlqPredictionPivots = [UInt16(try reader.bits(blDepth)), UInt16(try reader.bits(blDepth))]
        }
        mapping.xPartitionsMinus1 = try reader.ue()
        mapping.yPartitionsMinus1 = try reader.ue()

        let length = try header.coefficientLength()
        for component in 0..<3 {
            for _ in 0..<(mapping.curves[component].pivots.count - 1) {
                switch try reader.ue() {
                case 0:
                    let order = try reader.ue()
                    guard order <= 1 else { throw ParseError.invalid("poly_order_minus1 \(order)") }
                    if order == 0, try reader.bit() { throw ParseError.unsupported("polynomial interpolation") }
                    var coefficients: [Coefficient] = []
                    for _ in 0..<(order + 2) { coefficients.append(try coefficient(&reader, header, length: length)) }
                    mapping.curves[component].pieces.append(.polynomial(orderMinus1: order, coefficients: coefficients))
                case 1:
                    let order = UInt8(try reader.bits(2))
                    guard order <= 2 else { throw ParseError.invalid("mmr_order_minus1 \(order)") }
                    let constant = try coefficient(&reader, header, length: length)
                    var orders: [[Coefficient]] = []
                    for _ in 0...order {
                        var row: [Coefficient] = []
                        for _ in 0..<7 { row.append(try coefficient(&reader, header, length: length)) }
                        orders.append(row)
                    }
                    mapping.curves[component].pieces.append(.mmr(orderMinus1: order, constant: constant, coefficients: orders))
                case let other:
                    throw ParseError.invalid("mapping_idc \(other)")
                }
            }
        }

        if mapping.nlqMethod != nil {
            var nlq = NLQ()
            let integers = header.coefficientDataType == 0
            for _ in 0..<3 {
                nlq.offset.append(try reader.bits(header.elBitDepth))
                nlq.vdrInMaxInt.append(integers ? try reader.ue() : nil)
                nlq.vdrInMax.append(try reader.bits(length))
                nlq.slopeInt.append(integers ? try reader.ue() : nil)
                nlq.slope.append(try reader.bits(length))
                nlq.thresholdInt.append(integers ? try reader.ue() : nil)
                nlq.threshold.append(try reader.bits(length))
            }
            mapping.nlq = nlq
        }
        return mapping
    }

    private static func parseDisplayManagement(_ reader: inout BitReader, header: Header) throws -> DisplayManagement {
        var dm = DisplayManagement()
        dm.compressed = header.reservedZero3Bits == 1
        dm.affectedID = try reader.ue()
        dm.currentID = try reader.ue()
        dm.sceneRefresh = try reader.ue()
        if !dm.compressed {
            for _ in 0..<9 { dm.yccToRGB.append(Int16(truncatingIfNeeded: try reader.bits(16))) }
            for _ in 0..<3 { dm.yccToRGBOffsets.append(UInt32(try reader.bits(32))) }
            for _ in 0..<9 { dm.rgbToLMS.append(Int16(truncatingIfNeeded: try reader.bits(16))) }
            dm.signalEOTF = UInt16(try reader.bits(16))
            dm.signalEOTFParam0 = UInt16(try reader.bits(16))
            dm.signalEOTFParam1 = UInt16(try reader.bits(16))
            dm.signalEOTFParam2 = UInt32(try reader.bits(32))
            dm.signalBitDepth = UInt8(try reader.bits(5))
            dm.signalColorSpace = UInt8(try reader.bits(2))
            dm.signalChromaFormat = UInt8(try reader.bits(2))
            dm.signalFullRange = UInt8(try reader.bits(2))
            dm.sourceMinPQ = UInt16(try reader.bits(12))
            dm.sourceMaxPQ = UInt16(try reader.bits(12))
            dm.sourceDiagonal = UInt16(try reader.bits(10))
        }
        dm.cmv29 = try parseExtensionBlocks(&reader)
        // libdovi: a CM v4.0 section follows when at least 56 bits are left (CRC and final byte included).
        if reader.remaining >= 56 { dm.cmv40 = try parseExtensionBlocks(&reader) }
        return dm
    }

    private static func parseExtensionBlocks(_ reader: inout BitReader) throws -> [ExtensionBlock] {
        let count = try reader.ue()
        guard count <= 255 else { throw ParseError.invalid("num_ext_blocks \(count)") }
        while !reader.isByteAligned {
            guard try !reader.bit() else { throw ParseError.invalid("dm_alignment_zero_bit") }
        }
        var blocks: [ExtensionBlock] = []
        for _ in 0..<count {
            let length = try reader.ue()
            let level = UInt8(try reader.bits(8))
            guard length <= 1024, Int(length) * 8 <= reader.remaining else { throw ParseError.truncated }
            var payload: [UInt8] = []
            payload.reserveCapacity(Int(length))
            for _ in 0..<length { payload.append(UInt8(try reader.bits(8))) }
            blocks.append(ExtensionBlock(level: level, lengthBytes: length, payload: payload))
        }
        return blocks
    }

    // MARK: Writing

    /// The RPU payload (`0x19` prefix through the final `0x80` and trailing zeroes), with a fresh CRC.
    func payload() -> [UInt8] {
        var writer = BitWriter()
        writer.write(0x19, bits: 8)
        writeHeader(&writer)
        if !header.usePreviousVDRRPU, let mapping { writeMapping(mapping, &writer) }
        if header.vdrDMMetadataPresent, let displayManagement { writeDisplayManagement(displayManagement, &writer) }
        // As parsed: the syntax is aligned first, then come the extra bytes (byte-aligned).
        writer.alignWithZeroes()
        for byte in remaining { writer.write(UInt64(byte), bits: 8) }
        let checksum = CRC32MPEG2.checksum(writer.bytes[1...])
        writer.write(UInt64(checksum), bits: 32)
        writer.write(0x80, bits: 8)
        for _ in 0..<trailingZeroes { writer.write(0, bits: 8) }
        return writer.bytes
    }

    private func writeHeader(_ writer: inout BitWriter) {
        writer.write(UInt64(header.rpuType), bits: 6)
        writer.write(UInt64(header.rpuFormat), bits: 11)
        writer.write(UInt64(header.vdrRPUProfile), bits: 4)
        writer.write(UInt64(header.vdrRPULevel), bits: 4)
        writer.write(header.vdrSequenceInfoPresent)
        if header.vdrSequenceInfoPresent {
            writer.write(header.chromaResamplingExplicitFilter)
            writer.write(UInt64(header.coefficientDataType), bits: 2)
            if header.coefficientDataType == 0 { writer.ue(header.coefficientLog2Denom) }
            writer.write(UInt64(header.vdrRPUNormalizedIDC), bits: 2)
            writer.write(header.blVideoFullRange)
            if header.hasBitDepths {
                writer.ue(header.blBitDepthMinus8)
                writer.ue(header.elBitDepthField)
                writer.ue(header.vdrBitDepthMinus8)
                writer.write(header.spatialResamplingFilter)
                writer.write(UInt64(header.reservedZero3Bits), bits: 3)
                writer.write(header.elSpatialResamplingFilter)
                writer.write(header.disableResidual)
            }
        }
        writer.write(header.vdrDMMetadataPresent)
        writer.write(header.usePreviousVDRRPU)
        if header.usePreviousVDRRPU { writer.ue(header.previousVDRRPUID) }
    }

    private func write(_ coefficient: Coefficient, length: Int, _ writer: inout BitWriter) {
        if header.coefficientDataType == 0 { writer.se(coefficient.integer ?? 0) }
        writer.write(coefficient.fraction, bits: length)
    }

    private func writeMapping(_ mapping: Mapping, _ writer: inout BitWriter) {
        let blDepth = header.blBitDepth
        // Parsing guaranteed a valid data type.
        let length = (try? header.coefficientLength()) ?? 0
        writer.ue(mapping.vdrRPUID)
        writer.ue(mapping.mappingColorSpace)
        writer.ue(mapping.mappingChromaFormat)
        for curve in mapping.curves {
            writer.ue(UInt64(curve.pivots.count - 2))
            for pivot in curve.pivots { writer.write(UInt64(pivot), bits: blDepth) }
        }
        if header.hasBitDepths && !header.disableResidual {
            writer.write(UInt64(mapping.nlqMethod ?? 0), bits: 3)
            for pivot in mapping.nlqPredictionPivots ?? [0, 0] { writer.write(UInt64(pivot), bits: blDepth) }
        }
        writer.ue(mapping.xPartitionsMinus1)
        writer.ue(mapping.yPartitionsMinus1)
        for curve in mapping.curves {
            for piece in curve.pieces {
                switch piece {
                case let .polynomial(order, coefficients):
                    writer.ue(0)
                    writer.ue(order)
                    if order == 0 { writer.write(false) }
                    for coefficient in coefficients { write(coefficient, length: length, &writer) }
                case let .mmr(order, constant, rows):
                    writer.ue(1)
                    writer.write(UInt64(order), bits: 2)
                    write(constant, length: length, &writer)
                    for row in rows { for coefficient in row { write(coefficient, length: length, &writer) } }
                }
            }
        }
        if let nlq = mapping.nlq, header.hasBitDepths && !header.disableResidual {
            for component in 0..<3 {
                writer.write(nlq.offset[component], bits: header.elBitDepth)
                if let value = nlq.vdrInMaxInt[component] { writer.ue(value) }
                writer.write(nlq.vdrInMax[component], bits: length)
                if let value = nlq.slopeInt[component] { writer.ue(value) }
                writer.write(nlq.slope[component], bits: length)
                if let value = nlq.thresholdInt[component] { writer.ue(value) }
                writer.write(nlq.threshold[component], bits: length)
            }
        }
    }

    private func writeDisplayManagement(_ dm: DisplayManagement, _ writer: inout BitWriter) {
        writer.ue(dm.affectedID)
        writer.ue(dm.currentID)
        writer.ue(dm.sceneRefresh)
        if !dm.compressed {
            for value in dm.yccToRGB { writer.write(UInt64(UInt16(bitPattern: value)), bits: 16) }
            for value in dm.yccToRGBOffsets { writer.write(UInt64(value), bits: 32) }
            for value in dm.rgbToLMS { writer.write(UInt64(UInt16(bitPattern: value)), bits: 16) }
            writer.write(UInt64(dm.signalEOTF), bits: 16)
            writer.write(UInt64(dm.signalEOTFParam0), bits: 16)
            writer.write(UInt64(dm.signalEOTFParam1), bits: 16)
            writer.write(UInt64(dm.signalEOTFParam2), bits: 32)
            writer.write(UInt64(dm.signalBitDepth), bits: 5)
            writer.write(UInt64(dm.signalColorSpace), bits: 2)
            writer.write(UInt64(dm.signalChromaFormat), bits: 2)
            writer.write(UInt64(dm.signalFullRange), bits: 2)
            writer.write(UInt64(dm.sourceMinPQ), bits: 12)
            writer.write(UInt64(dm.sourceMaxPQ), bits: 12)
            writer.write(UInt64(dm.sourceDiagonal), bits: 10)
        }
        Self.writeExtensionBlocks(dm.cmv29, &writer)
        if let cmv40 = dm.cmv40 { Self.writeExtensionBlocks(cmv40, &writer) }
    }

    private static func writeExtensionBlocks(_ blocks: [ExtensionBlock], _ writer: inout BitWriter) {
        writer.ue(UInt64(blocks.count))
        writer.alignWithZeroes()
        for block in blocks {
            writer.ue(block.lengthBytes)
            writer.write(UInt64(block.level), bits: 8)
            for byte in block.payload { writer.write(UInt64(byte), bits: 8) }
        }
    }

    // MARK: Conversion

    /// Converts a profile 7 (or 8) RPU to profile 8.1, as libdovi's mode 2 (`ConversionMode::To81`):
    /// the residual (NLQ) is removed and the profile 8.1 matrices are set. For a full enhancement
    /// layer (FEL) the reshaping curves are also set to identity, because without the EL the FEL
    /// curves would distort the base layer; MEL keeps its curves.
    mutating func convertToProfile81() throws {
        guard [7, 8].contains(profile) else { throw ParseError.invalid("profile \(profile) can't be converted to 8.1") }
        let wasFull = enhancementLayer == .full
        header.elSpatialResamplingFilter = false
        header.disableResidual = true
        if var mapping {
            mapping.nlqMethod = nil
            mapping.nlqPredictionPivots = nil
            mapping.xPartitionsMinus1 = 0
            mapping.yPartitionsMinus1 = 0
            mapping.nlq = nil
            if wasFull {
                let identity = Curve(pivots: [0, 1023], pieces: [
                    .polynomial(orderMinus1: 0, coefficients: [Coefficient(integer: 0, fraction: 0), Coefficient(integer: 1, fraction: 0)]),
                ])
                mapping.curves = [identity, identity, identity]
            }
            self.mapping = mapping
        }
        displayManagement?.setProfile81Coefficients()
    }
}

// MARK: - HEVC NAL units

extension DolbyVisionRPU {
    /// HEVC NAL unit type of RPUs (`UNSPEC62`) and of the profile 7 enhancement layer (`UNSPEC63`).
    static let rpuNALType: UInt8 = 62
    static let enhancementLayerNALType: UInt8 = 63

    /// Parses an RPU NAL unit (`7C 01` header, emulation prevention bytes included).
    init(nalUnit: some Collection<UInt8>) throws {
        let bytes = Array(nalUnit)
        guard bytes.count > 2, bytes[0] == 0x7C, bytes[1] == 0x01 else { throw ParseError.badPrefix }
        try self.init(payload: Self.removingEmulationPrevention(bytes[2...]))
    }

    /// The RPU as an HEVC NAL unit (`7C 01` header, emulation prevention added).
    func nalUnit() -> [UInt8] {
        [0x7C, 0x01] + Self.addingEmulationPrevention(payload())
    }

    static func removingEmulationPrevention(_ bytes: some Collection<UInt8>) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var zeroes = 0
        for byte in bytes {
            if zeroes >= 2 && byte == 3 {
                zeroes = 0
                continue
            }
            zeroes = byte == 0 ? zeroes + 1 : 0
            output.append(byte)
        }
        return output
    }

    static func addingEmulationPrevention(_ bytes: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count + bytes.count / 64 + 4)
        var zeroes = 0
        for byte in bytes {
            if zeroes >= 2 && byte <= 3 {
                output.append(3)
                zeroes = 0
            }
            zeroes = byte == 0 ? zeroes + 1 : 0
            output.append(byte)
        }
        return output
    }
}

// MARK: - Bits

struct BitReader {
    private let bytes: [UInt8]
    private(set) var position = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var remaining: Int { bytes.count * 8 - position }
    var isByteAligned: Bool { position % 8 == 0 }

    mutating func bit() throws -> Bool {
        guard position < bytes.count * 8 else { throw DolbyVisionRPU.ParseError.truncated }
        let value = bytes[position >> 3] >> (7 - UInt8(position & 7)) & 1
        position += 1
        return value == 1
    }

    mutating func bits(_ count: Int) throws -> UInt64 {
        precondition(count <= 64)
        guard count <= remaining else { throw DolbyVisionRPU.ParseError.truncated }
        var value: UInt64 = 0
        for _ in 0..<count { value = value << 1 | (try bit() ? 1 : 0) }
        return value
    }

    /// Exp-Golomb, unsigned.
    mutating func ue() throws -> UInt64 {
        var zeroes = 0
        while try !bit() {
            zeroes += 1
            guard zeroes < 64 else { throw DolbyVisionRPU.ParseError.invalid("exp-Golomb code too long") }
        }
        return (UInt64(1) << zeroes) - 1 + (try bits(zeroes))
    }

    /// Exp-Golomb, signed.
    mutating func se() throws -> Int64 {
        let code = try ue()
        return code & 1 == 1 ? Int64((code + 1) / 2) : -Int64(code / 2)
    }
}

struct BitWriter {
    private(set) var bytes: [UInt8] = []
    private var bitCount = 0

    init() { bytes.reserveCapacity(512) }

    mutating func write(_ bit: Bool) {
        if bitCount % 8 == 0 { bytes.append(0) }
        if bit { bytes[bytes.count - 1] |= 1 << (7 - UInt8(bitCount % 8)) }
        bitCount += 1
    }

    mutating func write(_ value: UInt64, bits count: Int) {
        for index in stride(from: count - 1, through: 0, by: -1) { write(value >> UInt64(index) & 1 == 1) }
    }

    mutating func ue(_ value: UInt64) {
        let code = value + 1
        let length = 64 - code.leadingZeroBitCount
        for _ in 0..<(length - 1) { write(false) }
        write(code, bits: length)
    }

    mutating func se(_ value: Int64) {
        // In UInt64, so values near Int64's limits (any parsed `se()` can be) can't overflow. Only
        // Int64.min could, and `se()` never yields it; it would wrap rather than trap.
        ue(value > 0 ? UInt64(value) * 2 - 1 : value.magnitude &* 2)
    }

    mutating func alignWithZeroes() {
        while bitCount % 8 != 0 { write(false) }
    }
}

/// CRC-32/MPEG-2 (polynomial 0x04C11DB7, initial 0xFFFFFFFF, not reflected, no final XOR), as RPUs use.
enum CRC32MPEG2 {
    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index) << 24
        for _ in 0..<8 { value = value & 0x8000_0000 != 0 ? value << 1 ^ 0x04C1_1DB7 : value << 1 }
        return value
    }

    static func checksum(_ bytes: some Sequence<UInt8>) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes { crc = crc << 8 ^ table[Int((crc >> 24) ^ UInt32(byte))] }
        return crc
    }
}
