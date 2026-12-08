import AppCore
import AppUI
import SwiftUI
import UIKit

/// The iPhone app: the shared screens (AppUI) with a bottom tab bar.
@main
struct OrpheumiOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.live(deviceName: UIDevice.current.name)

    var body: some Scene {
        WindowGroup {
            AppRoot()
                .environment(model)
                .task { await model.start() }
        }
        // Downloads finish while the app is suspended: the system wakes it to hand them over.
        .backgroundTask(.urlSession(BackgroundDownloads.identifier)) {
            await BackgroundDownloads.deliverEvents()
        }
    }
}

/// Answers which orientations the app allows: landscape only while a video plays (`OrientationLock`).
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationLock.allowed
    }
}
