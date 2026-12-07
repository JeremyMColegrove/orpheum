import Observation

/// Tells images that failed to load to try again: a server connected, so addresses that couldn't
/// be fetched a moment ago may load now. Images already showing don't reload.
@MainActor
@Observable
public final class ImageSources {
    public static let shared = ImageSources()

    /// Bumped by `changed()`; `RemoteImage` reloads a failed image when it moves.
    public private(set) var generation = 0

    public func changed() {
        generation += 1
    }
}
