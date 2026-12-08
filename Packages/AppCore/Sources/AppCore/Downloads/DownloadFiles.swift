import CryptoKit
import Foundation

/// The downloads folder: partial files while downloading, finished files beside them. An actor so
/// that copying pieces (up to `DownloadManager.Policy.pieceSize`) never runs on the main thread.
///
/// Layout: `<folder>/<id>.<ext>` finished, `<folder>/Partial/<id>` in progress,
/// `<folder>/Staging/` pieces handed over by the transport, `<folder>/Artwork/` the pictures the
/// downloaded titles show offline (one file per image, shared by every title that shows it),
/// `<folder>/Subtitles/<id>/` a download's sidecar subtitles, `<folder>/downloads.sqlite` the list.
actor DownloadFiles {
    let folder: URL
    private let fileManager = FileManager.default

    /// Application Support, not Caches: the system must not delete downloads to free space.
    static var defaultFolder: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Downloads", isDirectory: true)
    }

    init(folder: URL) {
        self.folder = folder
    }

    nonisolated var partialFolder: URL { folder.appendingPathComponent("Partial", isDirectory: true) }
    nonisolated var stagingFolder: URL { folder.appendingPathComponent("Staging", isDirectory: true) }
    nonisolated func partialURL(_ id: String) -> URL { partialFolder.appendingPathComponent(id) }
    nonisolated func fileURL(_ name: String) -> URL { folder.appendingPathComponent(name) }

    nonisolated var artworkFolder: URL { folder.appendingPathComponent("Artwork", isDirectory: true) }

    /// The file for a server's image: named by a hash, as image references are paths on the server.
    nonisolated func artworkURL(serverID: String, image: String) -> URL {
        artworkFolder.appendingPathComponent(Self.artworkName(serverID: serverID, image: image))
    }

    nonisolated static func artworkName(serverID: String, image: String) -> String {
        SHA256.hash(data: Data("\(serverID)\n\(image)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Saves an image, kept out of device backups (it can be downloaded again).
    func saveArtwork(_ data: Data, to url: URL) throws {
        try fileManager.createDirectory(at: artworkFolder, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        var destination = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try destination.setResourceValues(values)
    }

    /// Deletes the images no download shows any more (`keeping` holds the names still needed).
    func removeArtwork(keeping names: Set<String>) {
        for url in (try? fileManager.contentsOfDirectory(at: artworkFolder, includingPropertiesForKeys: nil)) ?? []
        where !names.contains(url.lastPathComponent) {
            try? fileManager.removeItem(at: url)
        }
    }

    nonisolated var subtitleFolder: URL { folder.appendingPathComponent("Subtitles", isDirectory: true) }

    /// The file for one of a download's sidecar subtitles. Stream IDs and formats come from the
    /// server: only letters and digits are kept, so neither can leave the folder.
    nonisolated func subtitleURL(_ id: String, stream: String, format: String) -> URL {
        let clean = { (text: String) in String(text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII }) }
        let name = clean(stream).isEmpty ? "subtitle" : clean(stream)
        let ext = clean(format.lowercased()).isEmpty ? "srt" : clean(format.lowercased())
        return subtitleFolder.appendingPathComponent(id, isDirectory: true).appendingPathComponent("\(name).\(ext)")
    }

    /// Saves a subtitle, kept out of device backups (it can be downloaded again).
    func saveSubtitle(_ data: Data, to url: URL) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        var destination = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try destination.setResourceValues(values)
    }

    func removeSubtitles(_ id: String) {
        try? fileManager.removeItem(at: subtitleFolder.appendingPathComponent(id, isDirectory: true))
    }

    /// Bytes in the download's partial file (0 when there is none).
    func partialSize(_ id: String) -> Int64 {
        let size = try? fileManager.attributesOfItem(atPath: partialURL(id).path)[.size] as? NSNumber
        return size?.int64Value ?? 0
    }

    /// Cuts the partial file back to `length` bytes (what the list says was kept).
    func truncatePartial(_ id: String, to length: Int64) throws {
        let url = partialURL(id)
        guard fileManager.fileExists(atPath: url.path) else { return }
        if length == 0 { return try fileManager.removeItem(at: url) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(length))
    }

    /// Appends `piece` at `offset` of the partial file (cutting anything after it first), deletes
    /// the piece, and returns the partial file's new length.
    func append(_ piece: URL, to id: String, at offset: Int64) throws -> Int64 {
        defer { try? fileManager.removeItem(at: piece) }
        try fileManager.createDirectory(at: partialFolder, withIntermediateDirectories: true)
        let url = partialURL(id)
        if offset == 0 {
            try? fileManager.removeItem(at: url)
            try fileManager.moveItem(at: piece, to: url)
            return partialSize(id)
        }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try output.truncate(atOffset: UInt64(offset))
        try output.seek(toOffset: UInt64(offset))
        let input = try FileHandle(forReadingFrom: piece)
        defer { try? input.close() }
        while let block = try input.read(upToCount: 4 << 20), !block.isEmpty {
            try output.write(contentsOf: block)
        }
        return Int64(try output.offset())
    }

    /// Moves the finished partial file into place as `<id>.<ext>`, kept out of device backups (it
    /// can be downloaded again), and returns its name.
    func finish(_ id: String, fileExtension: String) throws -> String {
        let name = "\(id).\(fileExtension)"
        var destination = fileURL(name)
        try? fileManager.removeItem(at: destination)
        try fileManager.moveItem(at: partialURL(id), to: destination)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try destination.setResourceValues(values)
        return name
    }

    func fileExists(_ name: String) -> Bool {
        fileManager.fileExists(atPath: fileURL(name).path)
    }

    /// Deletes the download's partial and finished files.
    func delete(_ id: String, fileName: String?) {
        try? fileManager.removeItem(at: partialURL(id))
        if let fileName { try? fileManager.removeItem(at: fileURL(fileName)) }
        removeSubtitles(id)
    }

    /// Deletes files that no download names (left by a crash, or a record that was cleared), and
    /// the staging folder's leftovers.
    func removeUnknownFiles(keeping ids: Set<String>) {
        let isKnown: (URL) -> Bool = { url in
            let base = url.lastPathComponent.split(separator: ".").first.map(String.init) ?? ""
            return ids.contains(base)
        }
        for url in (try? fileManager.contentsOfDirectory(at: partialFolder, includingPropertiesForKeys: nil)) ?? [] where !isKnown(url) {
            try? fileManager.removeItem(at: url)
        }
        for url in (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? [] {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard !isDirectory, !url.lastPathComponent.hasPrefix("downloads.sqlite"), !isKnown(url) else { continue }
            try? fileManager.removeItem(at: url)
        }
        for url in (try? fileManager.contentsOfDirectory(at: subtitleFolder, includingPropertiesForKeys: nil)) ?? []
        where !ids.contains(url.lastPathComponent) {
            try? fileManager.removeItem(at: url)
        }
    }

    /// Deletes every download file (sign-out), leaving the list's database to its owner.
    func deleteAll() {
        for url in (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where !url.lastPathComponent.hasPrefix("downloads.sqlite") {
            try? fileManager.removeItem(at: url)
        }
    }

    /// Space the system will give the app for files it needs (it may purge caches for it).
    func freeSpace() -> Int64? {
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        #if os(tvOS)
        // No downloads on Apple TV (`DownloadManager.isSupported`); the shared code still builds there.
        return (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
        #else
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
        #endif
    }

    /// Total bytes of finished downloads.
    func usedSpace(_ names: [String]) -> Int64 {
        names.reduce(0) { total, name in
            let size = try? fileManager.attributesOfItem(atPath: fileURL(name).path)[.size] as? NSNumber
            return total + (size?.int64Value ?? 0)
        }
    }
}
