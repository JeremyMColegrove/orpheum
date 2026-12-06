import Foundation
import Libmpv

/// Thin Swift wrappers over libmpv's C client API. libmpv's API is thread-safe; these are called
/// from the main actor.
struct MPVClient {
    let handle: OpaquePointer

    func setOption(_ name: String, _ value: String) {
        mpv_set_option_string(handle, name, value)
    }

    func setOption(_ name: String, int value: Int64) {
        var value = value
        mpv_set_option(handle, name, MPV_FORMAT_INT64, &value)
    }

    @discardableResult
    func setProperty(_ name: String, _ value: String) -> Int32 {
        mpv_set_property_string(handle, name, value)
    }

    func setProperty(_ name: String, flag: Bool) {
        var value: Int32 = flag ? 1 : 0
        mpv_set_property(handle, name, MPV_FORMAT_FLAG, &value)
    }

    func setProperty(_ name: String, double value: Double) {
        var value = value
        mpv_set_property(handle, name, MPV_FORMAT_DOUBLE, &value)
    }

    func string(_ name: String) -> String? {
        guard let raw = mpv_get_property_string(handle, name) else { return nil }
        defer { mpv_free(raw) }
        return String(cString: raw)
    }

    func double(_ name: String) -> Double? {
        var value = 0.0
        return mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &value) >= 0 ? value : nil
    }

    func flag(_ name: String) -> Bool? {
        var value: Int32 = 0
        return mpv_get_property(handle, name, MPV_FORMAT_FLAG, &value) >= 0 ? value != 0 : nil
    }

    func observe(_ name: String, _ format: mpv_format) {
        mpv_observe_property(handle, 0, name, format)
    }

    /// Sets a property without waiting for mpv's core (its reply comes as an event, ignored with
    /// id 0). Use where the core may be busy and the caller is the main thread.
    func setPropertyAsync(_ name: String, flag: Bool) {
        var value: Int32 = flag ? 1 : 0
        mpv_set_property_async(handle, 0, name, MPV_FORMAT_FLAG, &value)
    }

    func setPropertyAsync(_ name: String, double value: Double) {
        var value = value
        mpv_set_property_async(handle, 0, name, MPV_FORMAT_DOUBLE, &value)
    }

    /// Runs a command and waits for mpv's core to finish it (it blocks the calling thread while
    /// the core is busy). Returns the libmpv status.
    @discardableResult
    func command(_ args: [String]) -> Int32 {
        withCStrings(args) { mpv_command(handle, $0) }
    }

    /// Runs a command on mpv's thread; the reply arrives as MPV_EVENT_COMMAND_REPLY with `id`.
    @discardableResult
    func commandAsync(_ args: [String], id: UInt64) -> Int32 {
        withCStrings(args) { mpv_command_async(handle, id, $0) }
    }

    private func withCStrings(_ args: [String], _ body: (UnsafeMutablePointer<UnsafePointer<CChar>?>) -> Int32) -> Int32 {
        let owned = args.map { strdup($0) }
        defer { owned.forEach { free($0) } }
        var pointers = owned.map { $0.map { UnsafePointer($0) } } + [nil]
        return pointers.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return -1 }
            return body(base)
        }
    }

    static func errorString(_ status: Int32) -> String {
        String(cString: mpv_error_string(status))
    }
}
