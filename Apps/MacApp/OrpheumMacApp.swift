import AppCore
import AppKit
import AppUI
import SwiftUI

/// The Mac app: one window of the shared screens (AppUI), Sync Now, and in the Orpheum menu
/// Settings… (⌘,), which opens the in-app Settings page, Switch User… and Sign Out. Everything else is shared with tvOS and iOS.
@main
struct OrpheumMacApp: App {
    @State private var model = AppModel.live(
        deviceName: Host.current().localizedName ?? "Mac",
        version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    )

    var body: some Scene {
        WindowGroup {
            AppRoot()
                // Small enough for a movie-shaped window (2.4:1 is short), which it keeps after
                // the player closes.
                .frame(minWidth: 480, minHeight: 200)
                .environment(model)
                .task { await model.start() }
        }
        // Full-bleed pages under the traffic lights; the app's bar floats over them.
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands {
            // Settings is a page in the app, not a window.
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.showsSettings = true }
                    .keyboardShortcut(",", modifiers: .command)
                    .disabled(!isSignedIn)
            }
            // The profile's items (the window has no profile button).
            CommandGroup(after: .appSettings) {
                Divider()
                Button("Switch User…") { model.showsUserSwitcher = true }
                    .keyboardShortcut("u", modifiers: [.command, .shift])
                    .disabled(!isSignedIn)
                Button("Sign Out") { model.signOut() }
                    .disabled(!isSignedIn)
            }
            // View → Watch / Listen, as the switch at the top of Home.
            CommandGroup(before: .toolbar) {
                Button("Watch") { switchMode(to: .watch) }
                    .keyboardShortcut("1", modifiers: .command)
                    .disabled(!canSwitch(to: .watch))
                Button("Listen") { switchMode(to: .listen) }
                    .keyboardShortcut("2", modifiers: .command)
                    .disabled(!canSwitch(to: .listen))
                Divider()
                // The toolbar's search field (the tab view's `.searchable`).
                Button("Search") { model.showsSearch = true }
                    .keyboardShortcut("f", modifiers: .command)
                    .disabled(model.library == nil)
                Divider()
            }
            CommandGroup(after: .newItem) {
                Button("Sync Now") { model.library?.syncNow() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(model.library == nil)
            }
        }
    }

    /// Another mode the account has (the one in use is greyed out).
    private func canSwitch(to mode: AppMode) -> Bool {
        guard let library = model.library else { return false }
        return library.mode != mode && library.availableModes.contains(mode)
    }

    private func switchMode(to mode: AppMode) {
        guard let library = model.library else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        Task { await library.switchMode(to: mode, minimumDuration: AppMode.switchDuration(reduceMotion: reduceMotion)) }
    }

    private var isSignedIn: Bool {
        if case .signedIn = model.phase { true } else { false }
    }
}
