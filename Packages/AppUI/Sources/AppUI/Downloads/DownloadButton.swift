import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// A title page's Download button: Download, then the download's progress, then Downloaded; once
/// started, a menu to pause, resume or remove it. Absent where downloads aren't offered (Apple TV).
struct DownloadButton: View {
    let item: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.openRoute) private var openRoute

    static func isDownloadable(_ item: MediaItem) -> Bool {
        [.movie, .episode, .show, .season, .album, .artist, .track].contains(item.type)
    }

    var body: some View {
        if library.downloads != nil, Self.isDownloadable(item) {
            let summary = library.downloadSummary(for: item)
            if summary.isEmpty {
                Button { Task { await library.download(item) } } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                }
                .actionButton(.secondary)
                .help("Keep a copy on this device to watch or listen without a connection")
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
        if summary.isComplete { return "Downloaded" }
        if summary.isPaused { return "Paused" }
        return "Downloading \(DownloadText.percent(summary.fraction))"
    }

    static func symbol(_ summary: DownloadSummary) -> String {
        if summary.isComplete { return "arrow.down.circle.fill" }
        if summary.isPaused { return "pause.circle" }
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
            if summary.inProgress > 0 {
                Button { summary.ids.forEach(downloads.pause) } label: { Label("Pause", systemImage: "pause") }
            }
            if summary.paused > 0 {
                Button { summary.ids.forEach(downloads.resume) } label: { Label("Resume", systemImage: "arrow.down") }
            }
            if isContainer {
                // Adds only what isn't downloaded yet (new episodes, songs left out).
                Button { Task { await library.download(item) } } label: {
                    Label(item.type == .album || item.type == .artist ? "Download All Songs" : "Download All Episodes",
                          systemImage: "arrow.down.circle")
                }
            }
            Button(role: .destructive) { Task { await library.removeDownloads(of: item) } } label: {
                Label(summary.isComplete ? "Remove Download" : "Cancel Download", systemImage: "trash")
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
                Button { Task { await library.download(item) } } label: { Label("Download", systemImage: "arrow.down.circle") }
            } else {
                DownloadActions(item: item, summary: summary)
            }
        }
    }
}
