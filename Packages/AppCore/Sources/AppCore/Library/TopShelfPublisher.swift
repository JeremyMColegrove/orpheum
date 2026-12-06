import CoreGraphics
import DesignSystem
import Foundation
import ImageIO
import MediaCore
import os
#if os(tvOS)
import TVServices
#endif
import UniformTypeIdentifiers

/// Keeps the Apple TV Top Shelf in step with Home: Continue Watching (with next episodes), written to the
/// app group as `TopShelfSnapshot` with their 16:9 artwork as JPEG files, then the system is told
/// to ask the extension again. Does nothing in a build without the app group (Mac, iPhone,
/// unsigned builds).
actor TopShelfPublisher {
    struct Entry: Sendable {
        let item: MediaItem
        let title: String
        let imageURL: URL?
    }

    struct Section: Sendable {
        let title: String
        let entries: [Entry]
    }

    /// One for the app: every library (a sign-out, a Home user switch) writes the same folder,
    /// so one actor keeps a clear and the next account's first write in order.
    static let shared = TopShelfPublisher()
    static let itemsPerSection = 10
    /// The artwork's longest side: the Top Shelf's 16:9 tiles are about 800 px wide at 4K.
    static let imagePixels = 1280

    nonisolated let folder: URL?
    private var published: TopShelfSnapshot?
    private var latest = 0
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.TopShelf")

    init(folder: URL? = TopShelfSnapshot.folder()) {
        self.folder = folder
    }

    nonisolated var isAvailable: Bool { folder != nil }

    /// Writes the sections (empty: Top Shelf falls back to the app's static image). A newer call
    /// overtakes an older one still downloading artwork.
    func publish(_ sections: [Section]) async {
        guard let folder else { return }
        latest += 1
        let generation = latest
        let files = FileManager.default
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            Self.logger.error("No Top Shelf folder: \(String(describing: error), privacy: .public)")
            return
        }
        var snapshotSections: [TopShelfSnapshot.Section] = []
        var keep: Set<String> = []
        for section in sections {
            var items: [TopShelfSnapshot.Item] = []
            for entry in section.entries.prefix(Self.itemsPerSection) {
                let name = entry.imageURL.map { _ in Self.fileName(for: entry.item.id) }
                if let name, let url = entry.imageURL {
                    let path = folder.appendingPathComponent(name)
                    // An item's artwork is fetched once; it's deleted when the item leaves the shelf.
                    if !files.fileExists(atPath: path.path),
                       let image = await ImagePipeline.shared.image(for: url, maxPixelSize: Self.imagePixels) {
                        Self.writeJPEG(image, to: path)
                    }
                    guard generation == latest else { return }
                }
                let hasImage = name.map { files.fileExists(atPath: folder.appendingPathComponent($0).path) } ?? false
                if let name, hasImage { keep.insert(name) }
                items.append(.init(id: entry.item.id, title: entry.title, image: hasImage ? name : nil,
                                   progress: Self.progress(entry.item)))
            }
            if !items.isEmpty { snapshotSections.append(.init(title: section.title, items: items)) }
        }
        let snapshot = TopShelfSnapshot(sections: snapshotSections)
        removeFiles(in: folder, except: keep)
        guard snapshot != published else { return }
        do {
            try JSONEncoder().encode(snapshot).write(to: folder.appendingPathComponent(TopShelfSnapshot.fileName), options: .atomic)
            published = snapshot
            Self.logger.info("Top Shelf: \(snapshotSections.map { "\($0.title) \($0.items.count)" }.joined(separator: ", "), privacy: .public)")
            #if os(tvOS)
            TVTopShelfContentProvider.topShelfContentDidChange()
            #endif
        } catch {
            Self.logger.error("Couldn't write the Top Shelf: \(String(describing: error), privacy: .public)")
        }
    }

    /// Signed out: nothing of the account stays on the Home Screen.
    func clear() async {
        latest += 1
        guard let folder else { return }
        do {
            try FileManager.default.removeItem(at: folder)
        } catch CocoaError.fileNoSuchFile {
            // Nothing was published.
        } catch {
            // The account's titles would stay on the Home Screen: try once more, then record it.
            ErrorReporter.shared.record(error, context: "TopShelf.clear")
            do {
                try FileManager.default.removeItem(at: folder)
            } catch {
                ErrorReporter.shared.record(error, context: "TopShelf.clear.retry")
            }
        }
        published = nil
        #if os(tvOS)
        TVTopShelfContentProvider.topShelfContentDidChange()
        #endif
    }

    static func progress(_ item: MediaItem) -> Double? {
        guard let position = item.resumePosition, let duration = item.duration, duration > 0, position > 0 else { return nil }
        return min(1, position / duration)
    }

    /// A stable name per item that never contains a server address.
    static func fileName(for id: ItemID) -> String {
        let safe = "\(id.serverID)-\(id.key)".unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }.joined()
        return "\(safe).jpg"
    }

    private func removeFiles(in folder: URL, except keep: Set<String>) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasSuffix(".jpg") && !keep.contains(name) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private static func writeJPEG(_ image: CGImage, to url: URL) {
        let temporary = url.appendingPathExtension("partial")
        guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return }
        do {
            try FileManager.default.moveItem(at: temporary, to: url)
        } catch {
            ErrorReporter.shared.record(error, context: "TopShelf.writeImage")   // that tile goes without its picture
            try? FileManager.default.removeItem(at: temporary)
        }
    }
}
