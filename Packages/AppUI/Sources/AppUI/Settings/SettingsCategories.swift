import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// How a server is doing, in a few words.
enum ServerStatusText {
    static func text(_ server: LibraryModel.Server, sync: SyncCoordinator.ServerState?) -> String {
        switch server.status {
        case .connecting: return "Connecting…"
        case let .unavailable(message): return message
        case let .online(kind):
            if sync == .syncing { return "Syncing…" }
            if case let .failed(message) = sync { return "Last sync failed: \(message)" }
            switch kind {
            case .local: return "Local"
            case .remote: return "Remote"
            case .relay: return "Relay (slow)"
            case nil: return "Connected"
            }
        }
    }

    static func isProblem(_ server: LibraryModel.Server) -> Bool {
        if case .unavailable = server.status { return true }
        return false
    }
}

/// Account, servers, the library cache and connections.
struct GeneralSettingsSections: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        #if os(tvOS)
        tvSections
        #else
        sections
        #endif
    }

    /// When the library last finished syncing.
    @ViewBuilder
    private func lastUpdated(_ library: LibraryModel) -> some View {
        if library.sync.isSyncing {
            Text("Syncing…")
        } else if let last = library.sync.lastSyncedAt {
            Text("Updated \(last, format: .relative(presentation: .named))")
        } else {
            Text("Never synced")
        }
    }

    private func serverStatus(_ server: LibraryModel.Server, _ library: LibraryModel) -> some View {
        Text(ServerStatusText.text(server, sync: library.sync.states[server.id]))
            .foregroundStyle(ServerStatusText.isProblem(server) ? AnyShapeStyle(Palette.error) : AnyShapeStyle(.secondary))
    }

    #if os(tvOS)
    /// Apple TV scrolls only by moving focus, so the list holds only rows that do something (text
    /// above the first one would be stranded); the account and servers are a footnote under them.
    /// "Signed in as Jeremy · Server: Remote. Orpheum also syncs in the background."
    private func accountSummary(_ library: LibraryModel) -> String {
        var parts: [String] = []
        if case let .signedIn(account) = model.phase { parts.append("Signed in as \(account.displayName)") }
        parts += library.servers.map { "\($0.name): \(ServerStatusText.text($0, sync: library.sync.states[$0.id]))" }
        let first = parts.joined(separator: " · ")
        return (first.isEmpty ? "" : first + ". ") + "Orpheum also syncs in the background."
    }

    @ViewBuilder
    private var tvSections: some View {
        @Bindable var settings = model.settings
        if let library = model.library {
            Section {
                Button { library.syncNow() } label: {
                    LabeledContent("Sync Now") { lastUpdated(library) }
                }
                .disabled(library.sync.isSyncing)
                Button("Rebuild Library Cache") { Task { await library.rebuildCache() } }
            } header: {
                Text("Library")
            } footer: {
                SettingsFooter(accountSummary(library))
            }
        }
        Section {
            Toggle("Allow HTTP connections", isOn: $settings.allowInsecureConnections)
        } header: {
            Text("Connections")
        } footer: {
            SettingsFooter("Only for servers without HTTPS. Takes effect next time Orpheum opens.")
        }
    }
    #else
    @ViewBuilder
    private var sections: some View {
        @Bindable var settings = model.settings
        if case let .signedIn(account) = model.phase {
            Section("Account") {
                LabeledContent("Plex account", value: account.displayName)
            }
        }
        if let library = model.library, !library.servers.isEmpty {
            Section {
                ForEach(library.servers) { server in
                    LabeledContent(server.name) { serverStatus(server, library) }
                }
            } header: {
                Text("Servers")
            } footer: {
                SettingsFooter("Servers shared with your account are added automatically.")
            }
        }
        if let library = model.library {
            Section {
                LabeledContent("Last updated") {
                    if library.sync.isSyncing {
                        Text("Syncing…")
                    } else if let last = library.sync.lastSyncedAt {
                        Text(last, format: .relative(presentation: .named))
                    } else {
                        Text("Never")
                    }
                }
                #if os(macOS)
                // Mac settings put actions at the end of a row, as standard push buttons.
                LabeledContent("Sync every library now") {
                    Button("Sync Now") { library.syncNow() }
                        .disabled(library.sync.isSyncing)
                }
                LabeledContent("Download the library again") {
                    Button("Rebuild Cache") { Task { await library.rebuildCache() } }
                }
                #else
                Button("Sync Now") { library.syncNow() }
                    .disabled(library.sync.isSyncing)
                Button("Rebuild Library Cache") { Task { await library.rebuildCache() } }
                #endif
            } header: {
                Text("Library")
            } footer: {
                SettingsFooter("Orpheum also syncs in the background.")
            }
        }
        Section {
            Toggle("Allow HTTP connections", isOn: $settings.allowInsecureConnections)
        } header: {
            Text("Connections")
        } footer: {
            SettingsFooter("Only for servers without HTTPS. Takes effect next time Orpheum opens.")
        }
    }
    #endif
}

/// Quality, audio, skipping and autoplay.
struct PlaybackSettingsSections: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Section {
            Toggle("Auto quality", isOn: $settings.autoQuality)
            Toggle("Offer lower quality", isOn: $settings.offerLowerQuality)
                .disabled(settings.autoQuality)
        } header: {
            Text("Quality")
        } footer: {
            SettingsFooter("Auto adjusts to your connection so playback doesn't pause. Without it, the original file plays, and when it keeps pausing to load a lower quality can be offered. Both need a server that converts files; on one that doesn't, the original always plays and nothing is offered.")
        }

        Section {
            ChoiceRow(choice: .audioLanguage)
            Toggle("Match sample rate", isOn: $settings.matchSampleRate)
        } header: {
            Text("Audio")
        } footer: {
            SettingsFooter("Switches your audio output to each track's sample rate, so nothing is resampled.")
        }

        Section {
            Toggle("Skip intros", isOn: $settings.autoSkipIntro)
            Toggle("Skip credits", isOn: $settings.autoSkipCredits)
            Toggle("Autoplay next episode", isOn: $settings.autoplayNext)
        } header: {
            Text("Skipping and autoplay")
        } footer: {
            SettingsFooter("Skipping needs intro and credit detection on the server. Final credits are never skipped.")
        }

        Section {
            ChoiceRow(choice: .hideControls)
        } header: {
            Text("Player")
        } footer: {
            SettingsFooter("How long the controls stay on screen without input while a video plays. The sleep timer is in the player's controls.")
        }
    }
}

/// When subtitles appear, in which language, and how they look.
struct SubtitleSettingsSections: View {
    /// False when the page shows the preview beside the list (Apple TV).
    var showsPreview = true
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Section {
            ChoiceRow(choice: .subtitleMode)
            ChoiceRow(choice: .subtitleLanguage)
                .disabled(settings.subtitleMode == .off)
        } footer: {
            SettingsFooter(settings.subtitleMode.explanation)
        }

        Section {
            ChoiceRow(choice: .subtitleSize)
            ChoiceRow(choice: .subtitleColor)
            ChoiceRow(choice: .subtitleEdge)
            ChoiceRow(choice: .subtitleBackground)
            if showsPreview {
                SubtitlePreview(style: settings.subtitleStyle)
            }
        } header: {
            Text("Appearance")
        } footer: {
            SettingsFooter("Styled and picture subtitles keep their own look.")
        }
    }
}

/// A sample line in the chosen style, over a dark picture-like background. In the list it's a
/// short strip; beside the list (Apple TV) a 16:9 "screen" with the line sized as it would be on
/// a picture that size.
struct SubtitlePreview: View {
    let style: SubtitleStyle
    var fillsWidth = false
    @Environment(\.metrics) private var metrics
    @State private var measuredHeight: CGFloat = 0

    var body: some View {
        if fillsWidth {
            screen(videoHeight: max(measuredHeight, 1))
                .aspectRatio(16 / 9, contentMode: .fit)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredHeight = $0 }
                .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius))
                .accessibilityHidden(true)
        } else {
            let height: CGFloat = metrics.isTV ? 200 : 120
            screen(videoHeight: height)
                .frame(height: height)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
        }
    }

    private func screen(videoHeight: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            LinearGradient(colors: [Palette.raised, Palette.background], startPoint: .top, endPoint: .bottom)
            StyledSubtitleText(text: AttributedString("The quick brown fox jumps over the lazy dog."), style: style,
                               videoHeight: videoHeight)
                .padding(.bottom, videoHeight * 0.06)
        }
    }
}

extension SubtitleMode {
    var title: String {
        switch self {
        case .off: "Never"
        case .forcedOnly: "Forced only"
        case .automatic: "Automatically"
        case .always: "Always"
        }
    }

    var explanation: String {
        switch self {
        case .off: "Subtitles stay off until you pick one in the player."
        case .forcedOnly: "Only forced subtitles, for signs and foreign lines."
        case .automatic: "Full subtitles when the audio is in another language; otherwise forced only."
        case .always: "Full subtitles in your language whenever a title has them."
        }
    }
}

extension SubtitleStyle.Size {
    var title: String {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        case .extraLarge: "Extra large"
        }
    }
}

extension SubtitleStyle.Color {
    var title: String {
        switch self {
        case .white: "White"
        case .yellow: "Yellow"
        }
    }
}

extension SubtitleStyle.Edge {
    var title: String {
        switch self {
        case .outline: "Outline"
        case .dropShadow: "Drop shadow"
        case .none: "None"
        }
    }
}

extension SubtitleStyle.Background {
    var title: String {
        switch self {
        case .none: "None"
        case .translucent: "Translucent box"
        case .solid: "Solid box"
        }
    }
}
