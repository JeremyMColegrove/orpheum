import Foundation

/// What a diagnostics report says about where it came from: the app's version, the system and the
/// device model. Nothing that identifies the person or the device itself.
public enum DeviceInfo {
    public static var platform: String {
        #if os(macOS)
        "macOS"
        #elseif os(tvOS)
        "tvOS"
        #else
        "iOS"
        #endif
    }

    /// "macOS Version 15.1 (Build 24B83)".
    public static var system: String { "\(platform) \(ProcessInfo.processInfo.operatingSystemVersionString)" }

    /// "1.0.0 (12)", from the app's bundle.
    public static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(version) (\($0))" } ?? version
    }

    /// "Mac14,2", "AppleTV14,1", "iPhone16,1".
    public static var model: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return "\(simulated) (Simulator)" }
        #if os(macOS)
        return sysctlString("hw.model") ?? "unknown"
        #else
        return sysctlString("hw.machine") ?? "unknown"
        #endif
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var value = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        let bytes = value.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
