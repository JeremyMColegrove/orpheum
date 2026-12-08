import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// A title page's Download button: Download, then the download's progress, then Downloaded; once
/// started, a menu to pause, resume or remove it. Absent where downloads aren't offered (Apple TV).
///
/// Video asks for a quality (`DownloadQualityItem`); music follows the Space Saver setting.
struct DownloadButton: View {
    let item: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.openRoute) private var openRoute
    @Environment(\.askDownloadQuality) private var askDownloadQuality
    @Environment(\.metrics) private var metrics

    static func isDownloadable(_ item: MediaItem) -> Bool {
        [.movie, .episode, .show, .season, .album, .artist, .track].contains(item.type)
    }

    /// Movies and TV: the quality is chosen for each download.
    static func isVideo(_ item: MediaItem) -> Bool {
        [.movie, .episode, .show, .season].contains(item.type)
    }

    var body: some View {
        if library.downloads != nil, Self.isDownloadable(item) {
            let summary = library.downloadSummary(for: item)
            if summary.isEmpty, !summary.hasOnlyFailures {
                if Self.isVideo(item) {
                    Button { askDownloadQuality(DownloadQualityRequest(item: item)) } label: {
                        Label("Download", systemImage: "arrow.down.circle")
                    }
                    .actionButton(.secondary)
                    .help("Keep a copy on this device; lower qualities are converted by the server first")
                } else {
                    Button { Task { await library.download(item) } } label: {
                        Label("Download", systemImage: "arrow.down.circle")
                    }
                    .actionButton(.secondary)
                    .help("Keep a copy on this device to listen without a connection")
                }
            } else {
                // Narrow (iPhone): the icon and the percentage only, so the row fits the screen.
                let short = metrics.layout == .compact ? DownloadText.shortSummary(summary) : nil
                let iconOnly = metrics.layout == .compact && short == nil
                GlassMenu(round: iconOnly) {
                    DownloadActions(item: item, summary: summary)
                    Divider()
                    Button { openRoute(.settingsCategory(.downloads)) } label: {
                        Label("Show Downloads", systemImage: "list.bullet")
                    }
                } label: {
                    if iconOnly {
                        GlassIcon(Self.title(summary), systemImage: Self.symbol(summary))
                    } else {
                        Label(short ?? Self.title(summary), systemImage: Self.symbol(summary))
                            .monospacedDigit()
                    }
                }
                .accessibilityLabel(Self.title(summary))
                .help("Download options")
            }
        }
    }

    static func title(_ summary: DownloadSummary) -> String {
        DownloadText.summary(summary)
    }

    static func symbol(_ summary: DownloadSummary) -> String {
        if summary.isComplete { return "arrow.down.circle.fill" }
        if summary.isPaused { return "pause.circle" }
        if summary.isConverting { return "arrow.triangle.2.circlepath" }
        if summary.hasOnlyFailures { return "exclamationmark.circle" }
        return "arrow.down.circle.dotted"
    }
}

/// Pause, resume and remove for a title's downloads (or a show's, an album's): in its Download
/// menu and in context menus.
struct DownloadActions: View {
    let item: MediaItem
    let summary: DownloadSummary
    @Environment(LibraryModel.self) private var library

    private var isContainer: Bool { ![.movie, .episode, .track].contains(item.type) }

    var body: some View {
        if let downloads = library.downloads {
            if summary.hasOnlyFailures {
                if let failure = summary.failure {
                    Text("\(failure.message) (\(failure.code))")
                }
                Button { summary.failedIDs.forEach(downloads.resume) } label: { Label("Try Again", systemImage: "arrow.clockwise") }
                Button { summary.failedIDs.forEach(downloads.remove) } label: { Label("Dismiss", systemImage: "xmark") }
            } else {
                if summary.inProgress > 0 {
                    Button { summary.ids.forEach(downloads.pause) } label: { Label("Pause", systemImage: "pause") }
                }
                if summary.paused > 0 {
                    Button { summary.ids.forEach(downloads.resume) } label: { Label("Resume", systemImage: "arrow.down") }
                }
                if isContainer {
                    // Adds only what isn't downloaded yet (new episodes, songs left out).
                    DownloadStartItems(item: item, title: DownloadButton.isVideo(item) ? "Download All Episodes" : "Download All Songs")
                } else if DownloadButton.isVideo(item) {
                    // Another quality replaces this copy once it is complete.
                    DownloadQualityItem(item: item, title: "Change Quality", systemImage: "slider.horizontal.3",
                                        downloaded: library.downloadedQuality(of: item.id))
                }
                Button(role: .destructive) { Task { await library.removeDownloads(of: item) } } label: {
                    Label(summary.isComplete ? "Remove Download" : "Cancel Download", systemImage: "trash")
                }
            }
        }
    }
}

/// Download items for a title's context menu.
struct DownloadMenuItems: View {
    let item: MediaItem
    @Environment(LibraryModel.self) private var library

    var body: some View {
        if library.downloads != nil, DownloadButton.isDownloadable(item) {
            let summary = library.downloadSummary(for: item)
            if summary.isEmpty {
                DownloadStartItems(item: item, title: "Download")
            } else {
                DownloadActions(item: item, summary: summary)
            }
        }
    }
}

/// Starts downloading `item` from a menu: for video, an item that asks for the quality; for music,
/// one that starts it (the Space Saver setting decides).
struct DownloadStartItems: View {
    let item: MediaItem
    let title: String
    @Environment(LibraryModel.self) private var library

    var body: some View {
        if DownloadButton.isVideo(item) {
            DownloadQualityItem(item: item, title: title, systemImage: "arrow.down.circle")
        } else {
            Button { Task { await library.download(item) } } label: { Label(title, systemImage: "arrow.down.circle") }
        }
    }
}

/// A menu item that asks which quality to download a video at, in a popup rather than a
/// submenu: a submenu inside a menu redraws and loses focus (iOS and macOS). The popup is hosted
/// outside the menu (`downloadQualityDialogHost`), since one inside closes with it.
struct DownloadQualityItem: View {
    let item: MediaItem
    let title: String
    let systemImage: String
    var downloaded: DownloadQuality?
    @Environment(\.askDownloadQuality) private var askDownloadQuality

    var body: some View {
        Button { askDownloadQuality(DownloadQualityRequest(item: item, downloaded: downloaded)) } label: {
            Label(title, systemImage: systemImage)
        }
    }
}

/// A video to choose a download quality for, and the quality of the copy already kept.
struct DownloadQualityRequest: Identifiable {
    let item: MediaItem
    var downloaded: DownloadQuality?
    var id: ItemID { item.id }
}

struct AskDownloadQualityAction {
    let action: @MainActor (DownloadQualityRequest) -> Void

    @MainActor func callAsFunction(_ request: DownloadQualityRequest) { action(request) }
}

private struct AskDownloadQualityKey: EnvironmentKey {
    static let defaultValue = AskDownloadQualityAction { _ in }
}

extension EnvironmentValues {
    var askDownloadQuality: AskDownloadQualityAction {
        get { self[AskDownloadQualityKey.self] }
        set { self[AskDownloadQualityKey.self] = newValue }
    }
}

extension View {
    /// Shows the download quality dialog that `askDownloadQuality` asks for, below this view.
    func downloadQualityDialogHost() -> some View {
        modifier(DownloadQualityDialogHost())
    }
}

/// The quality popup: a sheet on every device. Not the system's dialog: the Mac's shows only
/// three actions and drops the rest.
private struct DownloadQualityDialogHost: ViewModifier {
    @State private var request: DownloadQualityRequest?

    func body(content: Content) -> some View {
        content
            .environment(\.askDownloadQuality, AskDownloadQualityAction { request = $0 })
            .sheet(item: $request) { request in
                DownloadQualitySheet(request: request)
            }
    }
}

/// Title, what a lower quality means, one button per quality (each with its likely size), Cancel.
private struct DownloadQualitySheet: View {
    let request: DownloadQualityRequest
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: metrics.cardSpacing * 0.6) {
                Text(DownloadButton.qualityTitle(request)).textRole(.headline)
                Text(DownloadButton.qualityMessage(request.item))
                    .textRole(.body)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(library.downloadChoices(for: request.item)) { choice in
                    Button {
                        dismiss()
                        Task { await library.download(request.item, quality: choice.quality) }
                    } label: {
                        Text(DownloadText.choice(choice) + (choice.quality == request.downloaded ? " (Downloaded)" : ""))
                    }
                    .actionButton(.secondary, fillsWidth: true)
                }
                Button("Cancel", role: .cancel) { dismiss() }
                    .actionButton(.secondary, fillsWidth: true)
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
                    .padding(.top, 6)
            }
            .padding(metrics.screenMargin)
        }
        .frame(minWidth: 320, idealWidth: 380)
        .presentationDetents([.medium, .large])
        .presentationBackground(Palette.background)
    }
}

extension DownloadButton {
    static func qualityTitle(_ request: DownloadQualityRequest) -> String {
        request.downloaded == nil ? "Download Quality" : "Change Quality"
    }

    /// What a lower quality means, under the popup's title.
    static func qualityMessage(_ item: MediaItem) -> String {
        item.type == .show || item.type == .season
            ? "Sizes are per hour. Lower qualities are converted by the server first; episodes already small enough download as they are."
            : "Lower qualities are converted by the server first."
    }
}
