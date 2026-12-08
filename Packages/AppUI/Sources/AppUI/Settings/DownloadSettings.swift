import AppCore
import DesignSystem
import SwiftUI

/// Settings → Downloads: what's downloading, what was downloaded (and what failed or was removed),
/// the space it takes, and whether it may use cellular data.
struct DownloadSettingsSections: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let downloads = model.library?.downloads {
            DownloadLists(downloads: downloads)
        } else {
            Section {
                Text("Downloads aren't available right now.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct DownloadLists: View {
    let downloads: DownloadManager
    @Environment(AppModel.self) private var model
    @State private var usedSpace: Int64?
    @State private var confirmsRemoveAll = false

    var body: some View {
        @Bindable var settings = model.settings
        #if os(iOS)
        Section {
            Toggle("Download over cellular", isOn: $settings.downloadsOverCellular)
                .onChange(of: settings.downloadsOverCellular) { downloads.cellularSettingChanged() }
        } footer: {
            SettingsFooter("Otherwise downloads wait for Wi-Fi, and pause when only cellular is left.")
        }
        #endif

        Section {
            Picker("Music", selection: $settings.musicDownloads) {
                Text("Original").tag(MusicDownloadQuality.original)
                Text("Space Saver").tag(MusicDownloadQuality.spaceSaver)
            }
        } header: {
            Text("Quality")
        } footer: {
            SettingsFooter("Space Saver keeps lossless songs (FLAC, ALAC) as AAC at 256 kbps, about a third of the size or less. Songs already compressed download as they are. Movies and episodes ask each time.")
        }

        Section {
            if downloads.active.isEmpty {
                Text("Nothing is downloading.")
                    .foregroundStyle(.secondary)
            }
            ForEach(downloads.active) { record in
                DownloadRow(record: record, downloads: downloads)
            }
        } header: {
            Text("Downloading")
        } footer: {
            SettingsFooter("Downloads carry on in the background and pick up where they stopped after a lost connection.")
        }

        Section {
            if downloads.history.isEmpty {
                Text("Nothing downloaded yet.")
                    .foregroundStyle(.secondary)
            }
            ForEach(downloads.history) { record in
                DownloadRow(record: record, downloads: downloads)
            }
            if downloads.history.contains(where: { $0.status != .completed }) {
                Button("Clear History") { downloads.clearHistory() }
            }
        } header: {
            Text("History")
        } footer: {
            SettingsFooter("Downloaded titles play from this device, also without a connection. Clearing the history keeps what's downloaded.")
        }

        Section {
            LabeledContent("Downloads use", value: usedSpace.map(DownloadText.size) ?? "…")
            Button("Remove All Downloads", role: .destructive) { confirmsRemoveAll = true }
                .disabled(downloads.completed.isEmpty && downloads.active.isEmpty)
                .confirmationDialog("Remove all downloads from this device?", isPresented: $confirmsRemoveAll, titleVisibility: .visible) {
                    Button("Remove All Downloads", role: .destructive) { downloads.removeAll() }
                }
        } header: {
            Text("Storage")
        }
        .task(id: downloads.completed.count) { usedSpace = await downloads.usedSpace() }
    }
}

/// One download: its title, where it is, its progress, and what can be done with it.
private struct DownloadRow: View {
    let record: DownloadRecord
    let downloads: DownloadManager
    @Environment(LibraryModel.self) private var library

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(DownloadText.title(record))
                    .lineLimit(1)
                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if record.status.isActive {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            actions
        }
        .accessibilityElement(children: .combine)
    }

    private var fraction: Double {
        if case let .converting(progress) = record.status { return progress }
        guard let expected = record.bytesExpected, expected > 0 else { return 0 }
        return min(1, Double(downloads.bytesKept(record)) / Double(expected))
    }

    private var statusLine: String {
        let status = DownloadText.status(record, bytesKept: downloads.bytesKept(record))
        guard !record.status.isActive else { return status }
        let date = (record.completedAt ?? record.updatedAt).formatted(date: .abbreviated, time: .shortened)
        return "\(status) · \(date)"
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 14) {
            switch record.status {
            case .paused, .waiting:
                icon("Resume", "arrow.down.circle") { downloads.resume(record.id) }
                icon("Cancel Download", "xmark.circle") { downloads.remove(record.id) }
            case .queued, .downloading, .converting:
                icon("Pause", "pause.circle") { downloads.pause(record.id) }
                icon("Cancel Download", "xmark.circle") { downloads.remove(record.id) }
            case .completed:
                icon("Remove Download", "trash") { downloads.remove(record.id) }
            case .failed:
                icon("Try Again", "arrow.clockwise.circle") { downloads.resume(record.id) }
            case .removed:
                icon("Download Again", "arrow.down.circle") { Task { await library.download(record.item, quality: record.quality) } }
            }
        }
    }

    private func icon(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: symbol).labelStyle(.iconOnly) }
            .buttonStyle(.borderless)
            .help(title)
            .accessibilityLabel(title)
    }
}
