import Foundation
import LibraryStore
import MediaCore

/// The pictures a downloaded title shows, kept beside its file so they show offline. The image
/// cache in Caches can't be relied on for them: it drops what was least recently seen, and the
/// system may empty it.
extension DownloadManager {
    /// One image of a title, at the size kept.
    struct KeptImage: Equatable {
        let image: ImageRef
        let width: Int
        let height: Int
    }

    /// A title's poster, still or cover, its show's poster or album's cover, its backdrop and
    /// logo. Sizes are generous: views scale the one copy down to whatever they draw.
    static func keptImages(of item: MediaItem) -> [KeptImage] {
        var images: [KeptImage] = []
        for image in [item.primaryImage, item.grandparentImage].compactMap(\.self) {
            images.append(KeptImage(image: image, width: 1000, height: 1000))
        }
        if let backdrop = item.backdrop { images.append(KeptImage(image: backdrop, width: 1920, height: 1080)) }
        if let logo = item.logo { images.append(KeptImage(image: logo, width: 1200, height: 450)) }
        var seen = Set<ImageRef>()
        return images.filter { seen.insert($0.image).inserted }
    }

    /// The kept copy of a server's image, if a download holds it.
    func artworkFile(for image: ImageRef, serverID: String) -> URL? {
        let url = files.artworkURL(serverID: serverID, image: image.rawValue)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Fetches the images of `record` that aren't kept yet. Best effort: a title whose pictures
    /// couldn't be fetched still plays, and the next attempt (or its completion) tries again.
    func keepArtwork(of record: DownloadRecord, from backend: any MediaServerBackend) {
        let serverID = record.itemID.serverID
        var wanted: [(source: URL, file: URL)] = []
        for kept in Self.keptImages(of: record.item) {
            let file = files.artworkURL(serverID: serverID, image: kept.image.rawValue)
            guard !fetchingArtwork.contains(file.lastPathComponent), !FileManager.default.fileExists(atPath: file.path),
                  let source = backend.imageURL(for: kept.image, width: kept.width, height: kept.height) else { continue }
            fetchingArtwork.insert(file.lastPathComponent)
            wanted.append((source, file))
        }
        guard !wanted.isEmpty else { return }
        let files = files, fetch = fetchArtwork
        Task { [weak self] in
            for (source, file) in wanted {
                if let data = await fetch(source) {
                    do {
                        try await files.saveArtwork(data, to: file)
                    } catch {
                        Self.logger.info("Couldn't keep a download's artwork: \(String(describing: error), privacy: .public)")
                    }
                }
                self?.fetchingArtwork.remove(file.lastPathComponent)
            }
            // The title may have been removed while its pictures were on their way.
            self?.removeUnusedArtwork()
        }
    }

    /// Deletes the kept images that no download in progress or finished shows any more.
    func removeUnusedArtwork() {
        var names = Set<String>()
        for record in records where record.status.isActive || record.status == .completed {
            for kept in Self.keptImages(of: record.item) {
                names.insert(DownloadFiles.artworkName(serverID: record.itemID.serverID, image: kept.image.rawValue))
            }
        }
        names.formUnion(fetchingArtwork)
        let files = files
        Task { await files.removeArtwork(keeping: names) }
    }

    /// The live fetch: no HTTP cache, as the URL holds a credential.
    nonisolated static let fetchArtwork: @Sendable (URL) async -> Data? = { url in
        guard let (data, response) = try? await artworkSession.data(from: url),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true else { return nil }
        return data
    }

    private nonisolated static let artworkSession = URLSession(configuration: .ephemeral)
}
