/// A string-valued enum that keeps values it doesn't know (`case other(String)`), so a backend
/// adding one never fails decoding. Encodes as its raw value.
public protocol OpenEnum: Hashable, Sendable, Codable {
    /// The named cases.
    static var known: [Self] { get }
    static func other(_ value: String) -> Self
    var rawValue: String { get }
}

public extension OpenEnum {
    init(rawValue: String) {
        self = Self.known.first { $0.rawValue == rawValue } ?? .other(rawValue)
    }

    init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
