#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreGraphics
import Foundation
import MediaCore
import os

/// A CGImage as the platform's image type (Now Playing artwork).
enum PlatformImage {
    #if os(macOS)
    nonisolated static func make(_ image: CGImage) -> NSImage {
        NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height))
    }
    #else
    nonisolated static func make(_ image: CGImage) -> UIImage {
        UIImage(cgImage: image)
    }
    #endif
}

/// Keeps the screen on while a video plays, or while Now Playing shows music playing (the TV at a
/// party): the Apple TV screen saver (and the iPhone's auto-lock, the Mac's display sleep)
/// otherwise starts mid-film, because the app draws video itself rather than through a system
/// player that would hold the screen on. Each reason holds on its own; the screen stays on while
/// any does (the video re-asserts its hold twice a second and must not release Now Playing's).
///
/// Apple TV/iPhone: while held, the idle-timer flag is written again every few seconds, off then
/// on. tvOS can drop the hold while `isIdleTimerDisabled` still reads true; music set it once
/// (Now Playing, untouched for a whole album) and the screen saver came on, then the TV slept
///. Writing only on a change never noticed.
@MainActor
enum ScreenAwake {
    enum Reason: Hashable { case video, nowPlaying }

    private static var reasons: Set<Reason> = []
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "AppCore.ScreenAwake")
    #if os(macOS)
    private static var activity: NSObjectProtocol?
    #else
    private static var refresher: Task<Void, Never>?
    /// Well under the shortest screen-saver delay (2 minutes on Apple TV, 30 s auto-lock on iPhone).
    static let refreshInterval: Duration = .seconds(10)
    #endif

    static func hold(_ hold: Bool, for reason: Reason = .video) {
        let changed = hold ? reasons.insert(reason).inserted : reasons.remove(reason) != nil
        if changed { logger.info("Screen hold \(hold ? "taken" : "released", privacy: .public) for \(String(describing: reason), privacy: .public); holding: \(!reasons.isEmpty)") }
        apply(!reasons.isEmpty)
    }

    private static func apply(_ hold: Bool) {
        #if os(macOS)
        if hold, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated],
                                                             reason: "Playing")
        } else if !hold, let current = activity {
            ProcessInfo.processInfo.endActivity(current)
            activity = nil
        }
        #else
        if UIApplication.shared.isIdleTimerDisabled != hold { UIApplication.shared.isIdleTimerDisabled = hold }
        if hold, refresher == nil {
            refresher = Task { @MainActor in
                while !Task.isCancelled {
                    try? await Task.sleep(for: refreshInterval)
                    guard !Task.isCancelled, !reasons.isEmpty else { return }
                    // A real write each time: setting true over a stale true may do nothing.
                    UIApplication.shared.isIdleTimerDisabled = false
                    UIApplication.shared.isIdleTimerDisabled = true
                }
            }
        } else if !hold {
            refresher?.cancel()
            refresher = nil
        }
        #endif
    }
}
