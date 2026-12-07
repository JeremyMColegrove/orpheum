import Foundation

/// Decodes `T`, or nil if that one element is malformed, so a single bad item can't fail a whole page.
struct Failable<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

/// A flag Plex sends as `true`/`false` or as `1`/`0`. Nil when it's neither.
struct LenientBool: Decodable, Equatable {
    let value: Bool?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        value = (try? container.decode(Bool.self)) ?? (try? container.decode(Int.self)).map { $0 != 0 }
    }
}

/// An ID Plex sends as a number in library listings but as a string in a download queue item's
/// decision (`"id": "6773"`, verified).
struct PlexID: Decodable, Equatable {
    let value: String

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Int.self) {
            value = String(number)
        } else {
            value = try container.decode(String.self)
        }
    }
}

extension Array {
    func compactValues<T>() -> [T] where Element == Failable<T> {
        compactMap(\.value)
    }
}

extension Date {
    /// Plex server timestamps are Unix seconds.
    init?(plexSeconds: Int?) {
        guard let plexSeconds else { return nil }
        self.init(timeIntervalSince1970: TimeInterval(plexSeconds))
    }
}

extension TimeInterval {
    /// Plex durations and offsets are milliseconds.
    init?(plexMilliseconds: Int?) {
        guard let plexMilliseconds else { return nil }
        self = TimeInterval(plexMilliseconds) / 1000
    }
}
