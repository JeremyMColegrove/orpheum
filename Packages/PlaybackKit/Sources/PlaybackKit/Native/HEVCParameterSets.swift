import Foundation

/// HEVC configuration records (`hvcC`) and the parameter sets (VPS/SPS/PPS) in them.
///
/// Some files (the Dolby demo MKVs among them) store an `hvcC` with no parameter sets and carry
/// them only in-band, in the packets. Apple's decoders take `hvc1`/`dvh1` streams, which need the
/// parameter sets in the record: with an empty one the Dolby Vision decoder isn't even found
/// (`-12906`). So the engine rebuilds the record from the first packet's in-band units.
enum HEVCParameterSets {
    static let vps: UInt8 = 32, sps: UInt8 = 33, pps: UInt8 = 34
    static let types: Set<UInt8> = [vps, sps, pps]

    /// The parameter-set NAL units in a record, by type, in record order. Nil if malformed.
    static func units(inConfiguration record: Data) -> [(type: UInt8, unit: [UInt8])]? {
        let bytes = [UInt8](record)
        guard bytes.count >= 23, bytes[0] == 1 else { return nil }
        var units: [(UInt8, [UInt8])] = []
        var position = 23
        for _ in 0..<Int(bytes[22]) {
            guard position + 3 <= bytes.count else { return nil }
            let type = bytes[position] & 0x3F
            let count = Int(bytes[position + 1]) << 8 | Int(bytes[position + 2])
            position += 3
            for _ in 0..<count {
                guard position + 2 <= bytes.count else { return nil }
                let length = Int(bytes[position]) << 8 | Int(bytes[position + 1])
                position += 2
                guard position + length <= bytes.count else { return nil }
                if types.contains(type) { units.append((type, Array(bytes[position..<(position + length)]))) }
                position += length
            }
        }
        return units
    }

    /// Whether the record has a VPS, an SPS and a PPS.
    static func isComplete(_ record: Data) -> Bool {
        guard let units = units(inConfiguration: record) else { return false }
        return Set(units.map(\.type)) == types
    }

    /// The NAL length size the record declares (1, 2 or 4).
    static func nalLengthSize(_ record: Data) -> Int? {
        record.count >= 23 ? Int(record[record.startIndex + 21] & 0x03) + 1 : nil
    }

    /// The parameter-set units in a length-prefixed access unit, in order. Nil if the lengths don't add up.
    static func units(inAccessUnit bytes: [UInt8], nalLengthSize: Int) -> [(type: UInt8, unit: [UInt8])]? {
        guard (1...4).contains(nalLengthSize) else { return nil }
        var units: [(UInt8, [UInt8])] = []
        var position = 0
        while position + nalLengthSize <= bytes.count {
            var length = 0
            for index in 0..<nalLengthSize { length = length << 8 | Int(bytes[position + index]) }
            position += nalLengthSize
            guard length >= 2, position + length <= bytes.count else { return nil }
            let type = (bytes[position] >> 1) & 0x3F
            if types.contains(type) { units.append((type, Array(bytes[position..<(position + length)]))) }
            position += length
        }
        return position == bytes.count ? units : nil
    }

    /// `record`'s header with arrays of `units` (VPS, SPS, PPS; complete), or nil without all three.
    static func configuration(header record: Data, units: [(type: UInt8, unit: [UInt8])]) -> Data? {
        guard record.count >= 23, Set(units.map(\.type)) == types else { return nil }
        var bytes = [UInt8](record.prefix(22))
        bytes.append(3)
        for type in [vps, sps, pps] {
            let ofType = units.filter { $0.type == type }.map(\.unit).reduce(into: [[UInt8]]()) { list, unit in
                if !list.contains(unit) { list.append(unit) }
            }
            guard ofType.count <= 0xFFFF else { return nil }   // the count is 16 bits; a crafted stream could exceed it
            bytes += [0x80 | type, UInt8(ofType.count >> 8), UInt8(ofType.count & 0xFF)]
            for unit in ofType {
                guard unit.count <= 0xFFFF else { return nil }
                bytes += [UInt8(unit.count >> 8), UInt8(unit.count & 0xFF)] + unit
            }
        }
        return Data(bytes)
    }
}
