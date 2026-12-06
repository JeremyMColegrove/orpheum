public extension Sequence where Element == String? {
    /// The non-empty parts joined with " · " ("Artist · Album"), or nil when there are none.
    var dotJoined: String? {
        let parts = compactMap { $0?.isEmpty == false ? $0 : nil }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
