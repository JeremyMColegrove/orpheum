import AppCore
import AppUI
import SwiftUI
import UIKit

/// The Apple TV app: the shared screens (AppUI), plus the Top Shelf's links (`orpheum://`,
/// from the TVTopShelf extension).
@main
struct OrpheumTVApp: App {
    @State private var model = AppModel.live(deviceName: UIDevice.current.name)

    var body: some Scene {
        WindowGroup {
            AppRoot()
                .environment(model)
                .task { await model.start() }
                .onOpenURL { model.open($0) }
        }
    }
}
