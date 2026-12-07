import CryptoKit
import Foundation
import Synchronization

/// Image files as the server sent them, named by a hash of the image's stable address (never the
/// fetch URL: that holds a connection's address and a credential, which change). Lives in Caches,
/// which the system may purge; past `capacity` the least recently used files go.
final class ImageDiskCache: Sendable {
    let folder: URL
    let capacity: Int
    /// Bytes written since the last trim: a full listing of the folder runs only every so often.
    private let written = Mutex(0)
    /// A hit refreshes its file's date (what trimming orders by) at most this often, so scrolling
    /// a grid isn't a stream of writes.
    private static let touchInterval: TimeInterval = 24 * 60 * 60

    init(folder: URL, capacity: Int) {
        self.folder = folder
        self.capacity = capacity
    }

    func data(for key: String) -> Data? {
        let url = fileURL(key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let fileManager = FileManager.default
        if let modified = (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) > Self.touchInterval {
            try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
        return data
    }

    func store(_ data: Data, for key: String) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: fileURL(key), options: .atomic)
        } catch {
            return
        }
        let due = written.withLock { total in
            total += data.count
            guard total > capacity / 8 else { return false }
            total = 0
            return true
        }
        if due { trim() }
    }

    /// Deletes the oldest files until the folder is back to three quarters of `capacity`, when it
    /// is over.
    func trim() {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .totalFileAllocatedSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        var entries = files.compactMap { url -> (url: URL, date: Date, size: Int)? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, values.contentModificationDate ?? .distantPast, values.totalFileAllocatedSize ?? 0)
        }
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > capacity else { return }
        entries.sort { $0.date < $1.date }
        for entry in entries where total > capacity / 4 * 3 {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func fileURL(_ key: String) -> URL {
        folder.appendingPathComponent(Self.fileName(key))
    }

    static func fileName(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
