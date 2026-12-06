import AppCore
import AppUI
import SwiftUI
import UIKit

/// The iPhone app: the shared screens (AppUI) with a bottom tab bar.
@main
struct OrpheumiOSApp: App {
    @State private var model = AppModel.live(deviceName: UIDevice.current.name)

    var body: some Scene {
        WindowGroup {
            AppRoot()
                .environment(model)
                .task { await model.start() }
        }
    }
}
