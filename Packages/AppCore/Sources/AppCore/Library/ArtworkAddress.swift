import Foundation
import MediaCore

/// A server's image at a size, as a URL that stays the same across connections:
/// `orpheum-image:/?server=…&image=…&w=…&h=…`. Views and `ImagePipeline`'s caches key on it, so a
/// cached picture shows offline and before the server connects; the pipeline asks
/// `LibraryModel.imageSource(for:)` where to fetch it from only on a miss.
struct ArtworkAddress: Hashable, Sendable {
    static let scheme = "orpheum-image"

    let serverID: String
    let image: ImageRef
    let width: Int
    let height: Int

    var url: URL? {
        URL(string: "\(Self.scheme):/?server=\(Self.encode(serverID))&image=\(Self.encode(image.rawValue))&w=\(width)&h=\(height)")
    }

    init(serverID: String, image: ImageRef, width: Int, height: Int) {
        self.serverID = serverID
        self.image = image
        self.width = width
        self.height = height
    }

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == Self.scheme,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        let values = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        guard let serverID = values["server"], !serverID.isEmpty, let image = values["image"], !image.isEmpty,
              let width = values["w"].flatMap(Int.init), let height = values["h"].flatMap(Int.init) else { return nil }
        self.init(serverID: serverID, image: ImageRef(rawValue: image), width: width, height: height)
    }

    /// Only unreserved characters stay as they are, so `&`, `=` and `+` in a path can't change the query.
    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    private static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
}
