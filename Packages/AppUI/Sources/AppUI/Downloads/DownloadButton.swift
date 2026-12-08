import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// A title page's Download button: Download, then the download's progress, then Downloaded; once
/// started, a menu to pause, resume or remove it. Absent where downloads aren't offered (Apple TV).
///
/// Video asks which quality to keep, in the system's dialog; music follows the Space Saver setting.
struct DownloadButton: View {
    let item: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.openRoute) private var openRoute
    @State private var asksQuality = false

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
                Button {
                    if Self.isVideo(item) { asksQuality = true } else { Task { await library.download(item) } }
                } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                }
                .actionButton(.secondary)
                .help("Keep a copy on this device to watch or listen without a connection")
                .downloadQualityDialog(item, isPresented: $asksQuality)
            } else {
                GlassMenu {
                    DownloadActions(item: item, summary: summary)
                    Divider()
                    Button { openRoute(.settingsCategory(.downloads)) } label: {
                        Label("Show Downloads", systemImage: "list.bullet")
                    }
                } label: {
                    Label(Self.title(summary), systemImage: Self.symbol(summary))
                }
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

/// Starts downloading `item` from a menu: for video, a submenu of the qualities it can be kept at;
/// for music, one item (the Space Saver setting decides).
private struct DownloadStartItems: View {
    let item: MediaItem
    let title: String
    @Environment(LibraryModel.self) private var library

    var body: some View {
        if DownloadButton.isVideo(item) {
            Menu {
                DownloadQualityChoices(item: item)
            } label: {
                Label(title, systemImage: "arrow.down.circle")
            }
        } else {
            Button { Task { await library.download(item) } } label: { Label(title, systemImage: "arrow.down.circle") }
        }
    }
}

/// One button per quality `item` can be downloaded at, each with its likely size.
private struct DownloadQualityChoices: View {
    let item: MediaItem
    @Environment(LibraryModel.self) private var library

    var body: some View {
        ForEach(library.downloadChoices(for: item)) { choice in
            Button(DownloadText.choice(choice)) { Task { await library.download(item, quality: choice.quality) } }
        }
    }
}

extension View {
    /// The system's dialog asking which quality to download a video at.
    func downloadQualityDialog(_ item: MediaItem, isPresented: Binding<Bool>) -> some View {
        confirmationDialog("Download Quality", isPresented: isPresented, titleVisibility: .visible) {
            DownloadQualityChoices(item: item)
        } message: {
            Text(DownloadButton.qualityMessage(item))
        }
    }
}

extension DownloadButton {
    static func qualityMessage(_ item: MediaItem) -> String {
        let lower = "Lower qualities are converted by the server first and take less space."
        guard item.type == .show || item.type == .season else { return lower }
        return "\(lower) Sizes are per hour; episodes already at or below the quality chosen download as they are."
    }
}
