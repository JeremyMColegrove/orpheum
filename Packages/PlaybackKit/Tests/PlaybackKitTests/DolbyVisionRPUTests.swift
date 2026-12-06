import Foundation
import Libavutil
import Testing
@testable import PlaybackKit

/// The RPU port and profile 7 → 8.1 conversion, on real profile 7 RPUs: the first 4 s of Dolby's
/// "Art" demo (`Fixtures/dolbyvision/art-p7-rpus.bin`: 241 HEVC `UNSPEC62` NAL units as in the
/// stream, each after a 4-byte big-endian length; extracted with FFmpeg's `hevc_mp4toannexb`).
@Suite struct DolbyVisionRPUTests {
    static let fixture: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/dolbyvision/art-p7-rpus.bin")

    static func artRPUs() throws -> [[UInt8]] {
        let bytes = [UInt8](try Data(contentsOf: fixture))
        var units: [[UInt8]] = []
        var position = 0
        while position + 4 <= bytes.count {
            let length = bytes[position..<(position + 4)].reduce(0) { $0 << 8 | Int($1) }
            position += 4
            try #require(position + length <= bytes.count)
            units.append(Array(bytes[position..<(position + length)]))
            position += length
        }
        return units
    }

    @Test func writingAnUnmodifiedRPUReproducesItExactly() throws {
        let units = try Self.artRPUs()
        #expect(units.count == 241)
        for (index, unit) in units.enumerated() {
            let rpu = try DolbyVisionRPU(nalUnit: unit)
            #expect(rpu.profile == 7, "RPU \(index)")
            #expect(rpu.nalUnit() == unit, "RPU \(index) changed on a round trip")
        }
    }

    @Test func artHasAnEnhancementLayerAndContentMappingMetadata() throws {
        let rpu = try DolbyVisionRPU(nalUnit: try #require(Self.artRPUs().first))
        #expect(rpu.enhancementLayer != nil)
        #expect(rpu.mapping?.nlq != nil)
        let dm = try #require(rpu.displayManagement)
        #expect(!dm.cmv29.isEmpty, "L1/L2… blocks")
        print("Art: \(rpu.enhancementLayer == .full ? "FEL" : "MEL"), CM v2.9 levels \(dm.cmv29.map(\.level)), CM v4.0 levels \(dm.cmv40?.map(\.level) ?? [])")
    }

    @Test func convertsEveryRPUToProfile81() throws {
        for (index, unit) in try Self.artRPUs().enumerated() {
            let original = try DolbyVisionRPU(nalUnit: unit)
            var converted = original
            try converted.convertToProfile81()
            let written = converted.nalUnit()

            // What a decoder sees: a valid profile 8 RPU (the CRC is checked while parsing).
            let reparsed = try DolbyVisionRPU(nalUnit: written)
            #expect(reparsed.profile == 8, "RPU \(index)")
            #expect(reparsed.header.disableResidual && !reparsed.header.elSpatialResamplingFilter)
            #expect(reparsed.mapping?.nlq == nil && reparsed.mapping?.nlqMethod == nil && reparsed.mapping?.nlqPredictionPivots == nil)
            #expect(reparsed.enhancementLayer == nil)
            var expected = converted
            expected.crc = reparsed.crc   // `crc` is the one read; writing computes a new one.
            #expect(reparsed == expected, "RPU \(index): written and re-read differ")
            #expect(reparsed.crc != original.crc)

            let dm = try #require(reparsed.displayManagement)
            #expect(dm.yccToRGB == [9574, 0, 13802, 9574, -1540, -5348, 9574, 17610, 0])
            #expect(dm.rgbToLMS == [7222, 8771, 390, 2654, 12430, 1300, 0, 422, 15962])
            #expect(dm.yccToRGBOffsets == [16_777_216, 134_217_728, 134_217_728])
            #expect(dm.signalColorSpace == 0)
            // The content-mapping metadata (brightness per shot, trims…) is carried over untouched.
            #expect(dm.cmv29 == original.displayManagement?.cmv29)
            #expect(dm.cmv40 == original.displayManagement?.cmv40)
            #expect(dm.sourceMinPQ == original.displayManagement?.sourceMinPQ)
            #expect(dm.sourceMaxPQ == original.displayManagement?.sourceMaxPQ)

            let curves = try #require(reparsed.mapping?.curves)
            if original.enhancementLayer == .full {
                // Without the EL, FEL curves would distort the base layer: identity mapping.
                for curve in curves {
                    #expect(curve.pivots == [0, 1023])
                    #expect(curve.pieces == [.polynomial(orderMinus1: 0, coefficients: [.init(integer: 0, fraction: 0), .init(integer: 1, fraction: 0)])])
                }
            } else {
                #expect(curves == original.mapping?.curves)
            }
        }
    }

    @Test func profile5CantBeConverted() throws {
        var rpu = try DolbyVisionRPU(nalUnit: try #require(Self.artRPUs().first))
        rpu.header.vdrRPUProfile = 0
        rpu.header.blVideoFullRange = true
        #expect(rpu.profile == 5)
        #expect(throws: DolbyVisionRPU.ParseError.self) { try rpu.convertToProfile81() }
    }

    @Test func damagedRPUsAreRejected() throws {
        let unit = try #require(Self.artRPUs().first)
        var flipped = unit
        flipped[40] ^= 0x10
        #expect(throws: DolbyVisionRPU.ParseError.self) { try DolbyVisionRPU(nalUnit: flipped) }
        #expect(throws: DolbyVisionRPU.ParseError.self) { try DolbyVisionRPU(nalUnit: Array(unit.prefix(30))) }
        #expect(throws: DolbyVisionRPU.ParseError.self) { try DolbyVisionRPU(nalUnit: [0x7C, 0x01, 0x19, 0x80]) }
        #expect(throws: DolbyVisionRPU.ParseError.self) { try DolbyVisionRPU(nalUnit: [0x40, 0x01] + unit.dropFirst(2)) }
    }

    // MARK: Access units

    static func accessUnit(_ units: [[UInt8]], lengthSize: Int = 4) -> [UInt8] {
        units.flatMap { Profile7Conversion.lengthPrefix($0.count, size: lengthSize)! + $0 }
    }

    /// A base-layer slice (TRAIL_R, type 1) containing bytes that need emulation prevention.
    static let slice: [UInt8] = [0x02, 0x01, 0xAF, 0x00, 0x00, 0x03, 0x01, 0x42, 0x99]
    /// An enhancement-layer unit (`UNSPEC63`, wrapping an EL slice).
    static let enhancement: [UInt8] = [0x7E, 0x01, 0x02, 0x01, 0xD0, 0x55, 0x66]

    @Test(arguments: [4, 2])
    func accessUnitsLoseTheirEnhancementLayerAndGetConvertedRPUs(lengthSize: Int) throws {
        let rpuUnit = try #require(Self.artRPUs().first)
        let input = Self.accessUnit([Self.slice, Self.enhancement, Self.enhancement, rpuUnit], lengthSize: lengthSize)
        let output = try input.withUnsafeBytes { try #require(Profile7Conversion.convert($0, nalLengthSize: lengthSize)) }
        #expect(output.failedRPUs == 0)

        var expected = try DolbyVisionRPU(nalUnit: rpuUnit)
        try expected.convertToProfile81()
        #expect(output.bytes == Self.accessUnit([Self.slice, expected.nalUnit()], lengthSize: lengthSize))
    }

    @Test func unconvertibleRPUsAreDroppedAndCounted() throws {
        var broken = try #require(Self.artRPUs().first)
        broken[50] ^= 0x01
        let input = Self.accessUnit([Self.slice, broken])
        let output = try input.withUnsafeBytes { try #require(Profile7Conversion.convert($0, nalLengthSize: 4)) }
        #expect(output.failedRPUs == 1)
        #expect(output.bytes == Self.accessUnit([Self.slice]))
    }

    /// Bytes between the syntax and the CRC stay byte-aligned when the syntax before them changes length.
    @Test func extraBytesSurviveConversion() throws {
        var rpu = try DolbyVisionRPU(nalUnit: try #require(Self.artRPUs().first))
        rpu.remaining = [0xAB]   // One byte: more would be read as a CM v4.0 section (Art has none).
        // Art's metadata ends byte-aligned; a block with a 3-bit length code moves the end off the boundary.
        rpu.displayManagement?.cmv29.append(DolbyVisionRPU.ExtensionBlock(level: 99, lengthBytes: 1, payload: [0x5A]))
        try rpu.convertToProfile81()
        let reparsed = try DolbyVisionRPU(nalUnit: rpu.nalUnit())
        #expect(reparsed.remaining == [0xAB])
        #expect(reparsed.displayManagement == rpu.displayManagement)
    }

    /// Nil: `VideoFormat` drops the packet (counted as a failed RPU) rather than send profile 7 on.
    @Test func malformedAccessUnitsAreRefused() {
        let truncated = Array(Self.accessUnit([Self.slice]).dropLast(2))
        #expect(truncated.withUnsafeBytes { Profile7Conversion.convert($0, nalLengthSize: 4) } == nil)
        #expect([UInt8]([0, 0, 0, 1, 0x02]).withUnsafeBytes { Profile7Conversion.convert($0, nalLengthSize: 4) } == nil)
    }

    // MARK: Building blocks

    @Test func emulationPreventionRoundTrips() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let bytes = (0..<Int.random(in: 1...64, using: &generator)).map { _ in [0, 0, 0, 1, 2, 3, 0x19, 0x80].randomElement(using: &generator)! } as [UInt8]
            let escaped = DolbyVisionRPU.addingEmulationPrevention(bytes)
            // No start-code prefix (00 00 00/01/02) survives escaping.
            for index in 0..<max(0, escaped.count - 2) {
                #expect(!(escaped[index] == 0 && escaped[index + 1] == 0 && escaped[index + 2] <= 2))
            }
            #expect(DolbyVisionRPU.removingEmulationPrevention(escaped) == bytes)
        }
    }

    @Test func expGolombRoundTrips() throws {
        let unsigned: [UInt64] = [0, 1, 2, 3, 7, 8, 255, 256, 1 << 20, 1 << 40]
        let signed: [Int64] = [0, 1, -1, 2, -2, 1000, -1000, 1 << 30, -(1 << 30)]
        var writer = BitWriter()
        for value in unsigned { writer.ue(value) }
        for value in signed { writer.se(value) }
        writer.write(0b101, bits: 3)
        writer.alignWithZeroes()
        var reader = BitReader(writer.bytes)
        for value in unsigned { #expect(try reader.ue() == value) }
        for value in signed { #expect(try reader.se() == value) }
        #expect(try reader.bits(3) == 0b101)
    }

    /// Crafted RPUs carry exp-Golomb values up to 2^64-2. Writing them back (and doubling a signed
    /// one) used to overflow and trap; the extremes must round-trip.
    @Test func expGolombExtremesRoundTripWithoutTrapping() throws {
        let unsigned: [UInt64] = [UInt64.max - 1, 1 << 63]
        let signed: [Int64] = [Int64.max, -Int64.max, Int64.max / 2 + 1]
        var writer = BitWriter()
        for value in unsigned { writer.ue(value) }
        for value in signed { writer.se(value) }
        writer.alignWithZeroes()
        var reader = BitReader(writer.bytes)
        for value in unsigned { #expect(try reader.ue() == value) }
        for value in signed { #expect(try reader.se() == value) }
    }

    /// `coefficient_log2_denom` is read before the header is validated; a huge one used to trap in
    /// `Int(_:)`. A crafted RPU must be rejected (and the packet's RPU dropped), never crash.
    @Test func hugeCoefficientDenominatorIsRejected() throws {
        var rpu = try DolbyVisionRPU(nalUnit: try #require(Self.artRPUs().first))
        try #require(rpu.header.coefficientDataType == 0)
        for denominator: UInt64 in [24, 1 << 40, UInt64.max - 1] {
            rpu.header.coefficientLog2Denom = denominator
            #expect(throws: DolbyVisionRPU.ParseError.self) { try DolbyVisionRPU(nalUnit: rpu.nalUnit()) }
        }
    }

    @Test func crcIsMPEG2() {
        // The standard check value of CRC-32/MPEG-2.
        #expect(CRC32MPEG2.checksum(Array("123456789".utf8)) == 0x0376_E6E7)
    }

    // MARK: HDR10 static metadata

    @Test func masteringDisplayIsInSEIOrder() throws {
        var metadata = AVMasteringDisplayMetadata()
        func rational(_ value: Double) -> AVRational { AVRational(num: Int32((value * 50_000).rounded()), den: 50_000) }
        // BT.2020 primaries (FFmpeg order R, G, B), D65, 1000 / 0.0001 cd/m².
        metadata.display_primaries = ((rational(0.708), rational(0.292)), (rational(0.170), rational(0.797)), (rational(0.131), rational(0.046)))
        metadata.white_point = (rational(0.3127), rational(0.3290))
        metadata.max_luminance = AVRational(num: 1000, den: 1)
        metadata.min_luminance = AVRational(num: 1, den: 10_000)
        metadata.has_primaries = 1
        metadata.has_luminance = 1
        let data = try #require(VideoFormat.masteringDisplayColorVolume(metadata))
        let words = stride(from: 0, to: 16, by: 2).map { Int(data[$0]) << 8 | Int(data[$0 + 1]) }
        #expect(words == [8500, 39850, 6550, 2300, 35400, 14600, 15635, 16450])   // G, B, R, white
        #expect(Array(data[16..<24]) == [0x00, 0x98, 0x96, 0x80, 0x00, 0x00, 0x00, 0x01])    // 10,000,000 and 1
        metadata.has_luminance = 0
        #expect(VideoFormat.masteringDisplayColorVolume(metadata) == nil)
        #expect(VideoFormat.contentLightLevel(maxCLL: 1000, maxFALL: 400) == Data([0x03, 0xE8, 0x01, 0x90]))
    }
}
