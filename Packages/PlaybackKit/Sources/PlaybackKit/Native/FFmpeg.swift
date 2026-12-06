import Foundation
import Libavcodec
import Libavformat
import Libavutil
import MediaCore
import Synchronization

/// Small helpers over FFmpeg's C API. FFmpeg's function-like macros don't import into Swift, so the
/// constants they produce are spelled out here.
enum FFmpeg {
    static let noTimestamp = Int64.min                         // AV_NOPTS_VALUE
    static let timeBase: Int64 = 1_000_000                     // AV_TIME_BASE

    static func tag(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Int32 {   // FFERRTAG
        -Int32(bitPattern: UInt32(a) | UInt32(b) << 8 | UInt32(c) << 16 | UInt32(d) << 24)
    }
    static let endOfFile = tag(0x45, 0x4F, 0x46, 0x20)           // AVERROR_EOF  "EOF "
    static let exit = tag(0x45, 0x58, 0x49, 0x54)                // AVERROR_EXIT "EXIT"
    static let invalidData = tag(0x49, 0x4E, 0x44, 0x41)         // AVERROR_INVALIDDATA "INDA"
    static let decoderNotFound = tag(0xF8, 0x44, 0x45, 0x43)     // AVERROR_DECODER_NOT_FOUND
    static let httpBadRequest = tag(0xF8, 0x34, 0x30, 0x30)
    static let httpUnauthorized = tag(0xF8, 0x34, 0x30, 0x31)
    static let httpForbidden = tag(0xF8, 0x34, 0x30, 0x33)
    static let httpNotFound = tag(0xF8, 0x34, 0x30, 0x34)
    static let httpOther4xx = tag(0xF8, 0x34, 0x58, 0x58)
    static let httpServerError = tag(0xF8, 0x35, 0x58, 0x58)
    static let again = -EAGAIN

    static func message(_ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        let result = buffer.withUnsafeMutableBufferPointer { pointer in
            av_strerror(code, pointer.baseAddress, pointer.count)
        }
        guard result >= 0, let end = buffer.firstIndex(of: 0) else { return "error \(code)" }
        return String(decoding: buffer[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Network-ish failures: the connection, not the file.
    static func isNetworkError(_ code: Int32) -> Bool {
        [-EIO, -ETIMEDOUT, -ECONNRESET, -ECONNREFUSED, -ENETDOWN, -ENETUNREACH, -EHOSTUNREACH, -EPIPE,
         httpServerError].contains(code)
    }

    static func seconds(_ value: Int64, _ base: AVRational) -> TimeInterval? {
        guard value != noTimestamp, base.den != 0 else { return nil }
        return Double(value) * Double(base.num) / Double(base.den)
    }

    static func timestamp(_ seconds: TimeInterval, _ base: AVRational) -> Int64 {
        guard base.num != 0 else { return 0 }
        return SafeMath.clampedInt64(seconds * Double(base.den) / Double(base.num), rounding: .down)
    }

    static func codecName(_ id: AVCodecID) -> String {
        avcodec_get_name(id).map { String(cString: $0) } ?? "unknown"
    }
}

/// Lets a blocking FFmpeg call (open, read) be abandoned: FFmpeg polls `callback` while it waits.
final class InterruptFlag: Sendable {
    private let stopped = Atomic<Bool>(false)
    /// Stopping the parent stops this one too (one reader of several that stop together).
    private let parent: InterruptFlag?

    init(parent: InterruptFlag? = nil) {
        self.parent = parent
    }
    /// Uptime in nanoseconds after which the current operation gives up; 0: no deadline.
    private let deadline = Atomic<UInt64>(0)

    func stop() { stopped.store(true, ordering: .relaxed) }
    var isStopped: Bool { stopped.load(ordering: .relaxed) || parent?.isStopped == true }

    func setDeadline(after seconds: TimeInterval?) {
        let value = seconds.map { DispatchTime.now().uptimeNanoseconds + UInt64($0 * 1_000_000_000) } ?? 0
        deadline.store(value, ordering: .relaxed)
    }

    var shouldInterrupt: Bool {
        if isStopped { return true }
        let deadline = deadline.load(ordering: .relaxed)
        return deadline != 0 && DispatchTime.now().uptimeNanoseconds > deadline
    }

    static let callback: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { opaque in
        guard let opaque else { return 0 }
        return Unmanaged<InterruptFlag>.fromOpaque(opaque).takeUnretainedValue().shouldInterrupt ? 1 : 0
    }
}
