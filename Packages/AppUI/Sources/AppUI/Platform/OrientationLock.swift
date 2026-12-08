import SwiftUI
#if os(iOS)
import UIKit

/// The orientations the iPhone app allows now: landscape while a video plays, else what the app
/// lists. The app delegate answers the system with it (`supportedInterfaceOrientationsFor`).
@MainActor
public enum OrientationLock {
    public private(set) static var allowed: UIInterfaceOrientationMask = .allButUpsideDown

    static func set(_ mask: UIInterfaceOrientationMask) {
        guard mask != allowed else { return }
        allowed = mask
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            // The system asks the topmost presented screen (the player's full-screen cover).
            for window in scene.windows {
                var controller = window.rootViewController
                while let current = controller {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    controller = current.presentedViewController
                }
            }
            // Turns the screen now, even with the phone held upright; and back to portrait on
            // the way out, since allowing it again doesn't turn the screen until the phone moves.
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask == .landscape ? .landscape : .portrait)) { _ in }
        }
    }
}
#endif

extension View {
    /// iPhone: landscape only while this view is up (the player). iPad keeps every orientation
    /// (it may share the screen with another app); other platforms have none to lock.
    func landscapeOnPhone() -> some View {
        #if os(iOS)
        onAppear {
            if UIDevice.current.userInterfaceIdiom == .phone { OrientationLock.set(.landscape) }
        }
        .onDisappear { OrientationLock.set(.allButUpsideDown) }
        #else
        self
        #endif
    }
}
