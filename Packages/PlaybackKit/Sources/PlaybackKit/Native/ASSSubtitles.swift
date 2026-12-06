import CoreGraphics
import Foundation
import Libass
import MediaCore

/// Styled ASS/SSA subtitles through libass: fonts, colours, positioning, karaoke, typesetting,
/// as the subtitle's author made them. Embedded tracks are fed event by event by the demux thread
/// (`process`), sidecar files are loaded whole (`addSidecar`). `render` draws one moment at the
/// on-screen size of the picture and returns it as images on the subtitle canvas, for the app to
/// draw like picture subtitles.
///
/// Thread-safe: one lock guards libass (the demux thread adds events, the render queue renders).
final class ASSSubtitles: @unchecked Sendable {
    enum Key: Hashable, Sendable {
        case embedded(Int32)
        case sidecar(String)
    }

    /// The family used when a style's font isn't installed or attached (CoreText falls back by
    /// script after that).
    static let defaultFamily = "Helvetica Neue"

    private let lock = NSLock()
    private var library: OpaquePointer?
    /// Made on the first render: setting up the system font provider takes a moment, kept off the
    /// demux thread while the file opens.
    private var renderer: OpaquePointer?
    private var tracks: [Key: UnsafeMutablePointer<ASS_Track>] = [:]
    private var storageSize: CGSize?
    private var frameSize: (width: Int32, height: Int32) = (0, 0)
    private var lastRendered: Key?

    init() {
        library = ass_library_init()
        guard let library else { return }
        // libass logs to stderr by default; quiet, like FFmpeg.
        ass_set_message_cb(library, { _, _, _, _ in }, nil)
        ass_set_extract_fonts(library, 1)   // fonts inside a script's [Fonts] section
    }

    deinit {
        for track in tracks.values { ass_free_track(track) }
        if let renderer { ass_renderer_done(renderer) }
        if let library { ass_library_done(library) }
    }

    /// For the file just opened: its attached fonts, and the video's size (storage size), which
    /// libass needs to place and scale correctly on anamorphic video.
    func prepare(fonts: [(name: String, data: Data)], videoSize: CGSize?) {
        lock.withLock {
            storageSize = videoSize
            guard let library else { return }
            for font in fonts {
                font.data.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                    ass_add_font(library, font.name, base, Int32(bytes.count))
                }
            }
        }
    }

    /// An embedded stream, from its script header (codec private data).
    func addEmbedded(_ stream: Int32, header: Data?) {
        lock.withLock {
            guard let library, tracks[.embedded(stream)] == nil, let track = ass_new_track(library) else { return }
            if let header {
                header.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                    ass_process_codec_private(track, base, Int32(bytes.count))
                }
            }
            tracks[.embedded(stream)] = track
        }
    }

    func hasEmbedded(_ stream: Int32) -> Bool {
        lock.withLock { tracks[.embedded(stream)] != nil }
    }

    /// One event of an embedded stream (a Matroska ASS block: "ReadOrder,Layer,Style,…,Text").
    /// Events read again after a seek are recognised by their ReadOrder and not added twice.
    func process(_ stream: Int32, data: UnsafePointer<UInt8>, size: Int, start: TimeInterval, duration: TimeInterval) {
        lock.withLock {
            guard let track = tracks[.embedded(stream)], size > 0 else { return }
            data.withMemoryRebound(to: CChar.self, capacity: size) { chars in
                ass_process_chunk(track, chars, Int32(size), Self.milliseconds(start), Self.milliseconds(max(duration, 0)))
            }
        }
    }

    /// A whole .ass/.ssa file. Throws when libass can't read it.
    func addSidecar(_ id: String, data: Data) throws {
        try lock.withLock {
            guard tracks[.sidecar(id)] == nil else { return }
            guard let library else { throw PlaybackError.cannotOpen("subtitle: libass unavailable") }
            var buffer = [CChar](repeating: 0, count: data.count + 1)
            buffer.withUnsafeMutableBytes { _ = data.copyBytes(to: $0) }
            guard let track = buffer.withUnsafeMutableBufferPointer({ ass_read_memory(library, $0.baseAddress, data.count, nil) }) else {
                throw PlaybackError.cannotOpen("subtitle: not a readable ASS file")
            }
            tracks[.sidecar(id)] = track
        }
    }

    func hasSidecar(_ id: String) -> Bool {
        lock.withLock { tracks[.sidecar(id)] != nil }
    }

    /// The subtitle of `key` at `time`, drawn for a canvas of `canvas` pixels (the picture's size
    /// on screen). Nil when nothing changed since the last render of the same track at the same
    /// size (unless `force`); an empty array when nothing shows.
    func render(_ key: Key, at time: TimeInterval, canvas: CGSize, force: Bool = false) -> [SubtitleImage]? {
        lock.withLock {
            guard let track = tracks[key], let renderer = ensureRenderer() else { return nil }
            let width = Int32(canvas.width.rounded()), height = Int32(canvas.height.rounded())
            guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
            var force = force || lastRendered != key
            if (width, height) != frameSize {
                frameSize = (width, height)
                ass_set_frame_size(renderer, width, height)
                force = true
            }
            lastRendered = key
            var change: Int32 = 0
            let head = ass_render_frame(renderer, track, Self.milliseconds(time), &change)
            guard change != 0 || force else { return nil }
            return Self.composite(head, canvas: CGSize(width: Int(width), height: Int(height)))
        }
    }

    // MARK: Drawing

    /// Under `lock`.
    private func ensureRenderer() -> OpaquePointer? {
        if let renderer { return renderer }
        guard let library, let made = ass_renderer_init(library) else { return nil }
        ass_set_fonts(made, nil, Self.defaultFamily, Int32(ASS_FONTPROVIDER_AUTODETECT.rawValue), nil, 1)
        ass_set_shaper(made, ASS_SHAPING_COMPLEX)
        if let storageSize, storageSize.width > 0, storageSize.height > 0 {
            ass_set_storage_size(made, Int32(storageSize.width), Int32(storageSize.height))
        }
        renderer = made
        return made
    }

    /// libass's output is a list of one-colour alpha masks (fill, outline and shadow of each line
    /// are separate masks). Masks that touch are drawn together, in order, into one picture, so
    /// lines at the top and bottom don't make one picture as big as the screen.
    static func composite(_ head: UnsafeMutablePointer<ASS_Image>?, canvas: CGSize) -> [SubtitleImage] {
        var parts: [(rect: CGRect, image: UnsafeMutablePointer<ASS_Image>)] = []
        var node = head
        while let current = node {
            let image = current.pointee
            if image.w > 0, image.h > 0, image.bitmap != nil, image.color & 0xFF != 0xFF {
                parts.append((CGRect(x: Int(image.dst_x), y: Int(image.dst_y), width: Int(image.w), height: Int(image.h)), current))
            }
            node = image.next
        }
        guard !parts.isEmpty else { return [] }
        return groups(parts.map(\.rect)).compactMap { group in
            draw(group.members.map { parts[$0].image }, in: group.rect, canvas: canvas)
        }
    }

    /// Rectangles that overlap (or nearly) grouped, members in their original order.
    static func groups(_ rects: [CGRect], gap: CGFloat = 8) -> [(rect: CGRect, members: [Int])] {
        var groups: [(rect: CGRect, members: [Int])] = []
        for (index, rect) in rects.enumerated() {
            var merged = (rect: rect, members: [index])
            var remaining: [(rect: CGRect, members: [Int])] = []
            for group in groups {
                if group.rect.insetBy(dx: -gap, dy: -gap).intersects(merged.rect) {
                    merged = (group.rect.union(merged.rect), group.members + merged.members)
                } else {
                    remaining.append(group)
                }
            }
            merged.members.sort()
            groups = remaining + [merged]
        }
        // A merge can make a group reach one it skipped: repeat until stable.
        var changed = true
        while changed {
            changed = false
            outer: for first in groups.indices {
                for second in groups.indices where second > first
                    && groups[first].rect.insetBy(dx: -gap, dy: -gap).intersects(groups[second].rect) {
                    groups[first] = (groups[first].rect.union(groups[second].rect),
                                     (groups[first].members + groups[second].members).sorted())
                    groups.remove(at: second)
                    changed = true
                    break outer
                }
            }
        }
        return groups.sorted { $0.members[0] < $1.members[0] }
    }

    private static func draw(_ images: [UnsafeMutablePointer<ASS_Image>], in rect: CGRect, canvas: CGSize) -> SubtitleImage? {
        let width = Int(rect.width), height = Int(rect.height)
        guard width > 0, height > 0, let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        let gray = CGColorSpaceCreateDeviceGray()
        for pointer in images {
            let image = pointer.pointee
            guard let bitmap = image.bitmap else { continue }
            let w = Int(image.w), h = Int(image.h), stride = Int(image.stride)
            // Copied: libass reuses its buffers on the next render. Whole rows (libass allocates
            // stride × h), as CoreGraphics reads bytesPerRow × height.
            let data = Data(bytes: bitmap, count: stride * h) as CFData
            guard let provider = CGDataProvider(data: data),
                  let mask = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: stride, space: gray,
                                     bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                                     decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { continue }
            // Context origin is bottom left; libass's is top left.
            let target = CGRect(x: CGFloat(Int(image.dst_x)) - rect.minX,
                                y: rect.maxY - CGFloat(Int(image.dst_y)) - CGFloat(h),
                                width: CGFloat(w), height: CGFloat(h))
            let color = image.color   // RRGGBBAA, AA = transparency
            context.saveGState()
            context.clip(to: target, mask: mask)
            context.setFillColor(CGColor(srgbRed: CGFloat(color >> 24 & 0xFF) / 255, green: CGFloat(color >> 16 & 0xFF) / 255,
                                         blue: CGFloat(color >> 8 & 0xFF) / 255, alpha: CGFloat(255 - color & 0xFF) / 255))
            context.fill(target)
            context.restoreGState()
        }
        guard let picture = context.makeImage() else { return nil }
        let frame = CGRect(x: rect.minX / canvas.width, y: rect.minY / canvas.height,
                           width: rect.width / canvas.width, height: rect.height / canvas.height)
        return SubtitleImage(image: picture, frame: frame)
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Int64 {
        SafeMath.clampedInt64(seconds * 1000)   // cue times come from the file
    }
}
