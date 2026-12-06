import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// The settings tab (a gear left of Home), laid
/// out like a settings page: on the left the user's picture with a few watch
/// stats under it; on the right a Watch / Listen switch (a primary glass button above the list), then the settings categories (each opens
/// the same category page Settings does: its symbol on the left, its options on the right), then
/// Switch User and Sign Out. iPhone: the picture and stats head the list.
struct ProfileScreen: View {
    let library: LibraryModel
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmsSignOut = false
    @State private var stats: WatchStats?

    var body: some View {
        // "Settings", the tab's name (not the user's: that's under the picture).
        SettingsPage(title: "Settings",
                     side: .profile(name: account?.displayName ?? "?", imageURL: account?.avatar, stats: stats)) {
            // The page's primary action: the shared primary glass button.
            if library.availableModes.count > 1 {
                let target = library.mode.other
                Button { switchMode(library, to: target, reduceMotion: reduceMotion) } label: {
                    Label("Switch to \(target.title)", systemImage: target.systemImage)
                }
                .actionButton(.primary, fillsWidth: true)
                .disabled(library.isSwitchingMode)
            }
            #if os(tvOS)
            // Apple TV has no mini player: a way back into Now Playing from here too.
            if library.music.isActive {
                Button { library.music.showsNowPlaying = true } label: {
                    Label("Now Playing", systemImage: library.music.isPlaying ? "waveform" : "music.note")
                }
                .actionButton(.secondary, fillsWidth: true)
            }
            #endif
        } content: {
            Section {
                ForEach(SettingsCategory.allCases) { category in
                    RouteLink(.settingsCategory(category), isRow: true) {
                        Label(category.title, systemImage: category.systemImage)
                    }
                }
            }
            Section {
                Button { model.showsUserSwitcher = true } label: {
                    Label("Switch User…", systemImage: "person.2").profileRow()
                }
                .profileRowButton()
                Button(role: .destructive) { confirmsSignOut = true } label: {
                    Label("Sign Out…", systemImage: "rectangle.portrait.and.arrow.right").profileRow()
                }
                .profileRowButton()
            }
        }
        // Re-read whenever the cache changes (a sync, something marked watched).
        .task(id: library.revision) {
            if let fresh = try? await library.store.watchStats() { stats = fresh }
        }
        .alert("Sign out of Plex?", isPresented: $confirmsSignOut) {
            Button("Sign Out", role: .destructive) { model.signOut() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Orpheum forgets your servers and library on this device. You'll need to sign in with Plex again.")
        }
    }

    private var account: Account? {
        if case let .signedIn(account) = model.phase { return account }
        return nil
    }
}

/// The left side of the profile page (the top of it on iPhone): the picture, the name, and watch
/// time, movies and shows in a row under them.
struct ProfileSummary: View {
    let name: String
    let imageURL: URL?
    let stats: WatchStats?
    @Environment(\.metrics) private var metrics

    private var isTV: Bool { metrics.layout == .tv }
    private var isCompact: Bool { metrics.layout == .compact }

    var body: some View {
        VStack(spacing: isTV ? 40 : 20) {
            Avatar(name: name, imageURL: imageURL, size: isTV ? 240 : isCompact ? 96 : 128)
                .accessibilityHidden(true)
            Text(name)
                .font(isTV ? .title2.weight(.semibold) : .title.bold())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            HStack(alignment: .top, spacing: isTV ? 72 : 32) {
                stat(stats.map { Self.hours($0.watchTime) }, label: "Watch Time",
                     spoken: stats.map { Self.spokenHours($0.watchTime) })
                stat(stats.map { $0.movies.formatted() }, label: stats?.movies == 1 ? "Movie" : "Movies")
                stat(stats.map { $0.shows.formatted() }, label: stats?.shows == 1 ? "Show" : "Shows")
            }
            .redacted(reason: stats == nil ? .placeholder : [])
        }
        .multilineTextAlignment(.center)
    }

    private func stat(_ value: String?, label: String, spoken: String? = nil) -> some View {
        VStack(spacing: 4) {
            Text(value ?? "000")
                .font((isTV ? Font.title3 : .title2).weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
            Text(label)
                .font(isTV ? .caption : .footnote)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label): \(spoken ?? value ?? "")")
    }

    /// "142h", or "45m" under an hour.
    static func hours(_ seconds: TimeInterval) -> String {
        let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 3600 ? [.minutes] : [.hours]
        return Duration.seconds(seconds).formatted(.units(allowed: units, width: .narrow))
    }

    /// "142 hours", for VoiceOver.
    static func spokenHours(_ seconds: TimeInterval) -> String {
        let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 3600 ? [.minutes] : [.hours]
        return Duration.seconds(seconds).formatted(.units(allowed: units, width: .wide))
    }
}

private extension View {
    /// The whole row is the target.
    func profileRow() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    /// Mac: a list row, not a push button (a Mac form draws buttons as bordered push buttons in
    /// the app's tint). iPhone and Apple TV: the list's own row style.
    @ViewBuilder
    func profileRowButton() -> some View {
        #if os(macOS)
        buttonStyle(.plain)
        #else
        self
        #endif
    }
}
