import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

#if os(macOS)
/// While the player is open in a window, the window takes the movie's shape and keeps it when
/// resized, so the picture fills it with no bars. Full screen is left alone
/// (bars where the screen's shape differs). On close the window keeps its shape, only unlocked
/// (snapping back to the old size was jarring).
struct WindowAspectLock: NSViewRepresentable {
    let aspectRatio: Double?

    func makeNSView(context: Context) -> LockView { LockView() }

    func updateNSView(_ view: LockView, context: Context) {
        view.aspectRatio = aspectRatio
    }

    static func dismantleNSView(_ view: LockView, coordinator: ()) {
        view.release()
    }

    final class LockView: NSView {
        var aspectRatio: Double? {
            didSet { if aspectRatio != oldValue { apply(reshape: true) } }
        }
        private weak var lockedWindow: NSWindow?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window !== lockedWindow else { return }
            release()
            lockedWindow = window
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.unlock() }
                },
                center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.apply(reshape: true) }
                },
            ]
            apply(reshape: true)
        }

        /// Locks the window to the movie's shape; `reshape` also resizes it now (same area-ish:
        /// keeps the width unless the height wouldn't fit the screen).
        private func apply(reshape: Bool) {
            guard let window = lockedWindow, let aspectRatio, aspectRatio > 0,
                  !window.styleMask.contains(.fullScreen) else { return }
            window.contentAspectRatio = NSSize(width: aspectRatio, height: 1)
            guard reshape else { return }
            let content = window.contentRect(forFrameRect: window.frame)
            var size = NSSize(width: content.width, height: (content.width / aspectRatio).rounded())
            if let visible = window.screen?.visibleFrame {
                let chrome = window.frame.height - content.height
                let maxHeight = visible.height - chrome
                if size.height > maxHeight {
                    size = NSSize(width: (maxHeight * aspectRatio).rounded(), height: maxHeight)
                }
            }
            var frame = window.frameRect(forContentRect: NSRect(origin: content.origin, size: size))
            frame.origin.y = window.frame.maxY - frame.height   // keep the top edge where it was
            if let visible = window.screen?.visibleFrame, frame.minY < visible.minY { frame.origin.y = visible.minY }
            window.setFrame(frame, display: true, animate: true)
        }

        private func unlock() {
            // Setting resize increments clears an aspect-ratio lock.
            lockedWindow?.contentResizeIncrements = NSSize(width: 1, height: 1)
        }

        /// The player closed: the window keeps its size, free to resize to any shape again.
        func release() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            unlock()
            lockedWindow = nil
        }
    }
}

#else
/// Only Mac windows take the movie's shape.
struct WindowAspectLock: View {
    let aspectRatio: Double?
    var body: some View { EmptyView() }
}
#endif

/// The few things the shared screens need from the platform: full screen, the pointer, the
/// pasteboard, a picture of the window.
@MainActor
enum PlatformActions {
    /// Whether the app runs in windows that can go full screen (the Mac).
    nonisolated static var hasWindows: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    static var isFullScreen: Bool {
        #if os(macOS)
        NSApp.keyWindow?.styleMask.contains(.fullScreen) ?? false
        #else
        true
        #endif
    }

    /// Space kept clear above the top row of controls for the Mac window's traffic lights. Every
    /// top row (tab bar, back button, the player's close button) starts at the screen margin
    /// below them, so its left edge lines up with the content underneath.
    static var windowTopInset: CGFloat {
        #if os(macOS)
        30
        #else
        0
        #endif
    }

    static func toggleFullScreen() {
        #if os(macOS)
        NSApp.keyWindow?.toggleFullScreen(nil)
        #endif
    }

    /// Hides the pointer until it moves (player chrome fading away).
    static func hidePointer() {
        #if os(macOS)
        NSCursor.setHiddenUntilMouseMoves(true)
        #endif
    }

    static var canCopy: Bool {
        #if os(tvOS)
        false
        #else
        true
        #endif
    }

    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = text
        #endif
    }

    /// PNG of the key window as the screen shows it (Debug diagnostics, Mac only).
    static func windowSnapshotPNG() -> Data? {
        #if os(macOS)
        guard let window = NSApp.keyWindow, let image = WindowCapture.image(of: window) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        #else
        nil
        #endif
    }

    static func reveal(_ folder: URL) {
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([folder])
        #endif
    }

    static func beep() {
        #if os(macOS)
        NSSound.beep()
        #endif
    }
}

#if os(macOS)
/// The window server's picture of one of the app's own windows (no permission needed for a
/// process's own windows). `CGWindowListCreateImage` is obsoleted in Swift, so it's looked up at
/// run time; Debug diagnostics only.
enum WindowCapture {
    private typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    @MainActor static func image(of window: NSWindow) -> CGImage? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let create = unsafeBitCast(symbol, to: Create.self)
        // kCGWindowListOptionIncludingWindow = 8, kCGWindowImageBoundsIgnoreFraming = 1
        return create(.null, 8, UInt32(window.windowNumber), 1)?.takeRetainedValue()
    }
}

#endif
