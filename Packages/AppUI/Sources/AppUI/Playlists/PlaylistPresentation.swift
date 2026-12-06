import AppCore
import DesignSystem
import ImageIO
import MediaCore
import SwiftUI
import UniformTypeIdentifiers

// What any screen can ask of playlists without owning a sheet: the "Add to Playlist"
// picker, New Playlist, editing (on the playlist's page), deleting (asked first), and opening a playlist's page
// (a toast's View). One coordinator per signed-in session; `playlistPresentation` shows it all,
// with the toast for `PlaylistsModel.notice` and the model's alerts.

@MainActor
@Observable
final class PlaylistCoordinator {
    /// The Playlists section's filter (the sort is `PlaylistsModel.order`).
    enum Filter: String, CaseIterable, Hashable {
        case all, regular, smart

        var title: String {
            switch self {
            case .all: "All Playlists"
            case .regular: "Regular"
            case .smart: "Smart"
            }
        }

        func includes(_ playlist: Playlist) -> Bool {
            switch self {
            case .all: true
            case .regular: !playlist.isSmart
            case .smart: playlist.isSmart
            }
        }
    }

    /// The picker for `items`.
    struct Picking: Identifiable {
        let id = UUID()
        let items: [MediaItem]
    }

    /// New Playlist on its own (the Playlists section, Save Queue as Playlist).
    struct Creating: Identifiable {
        let id = UUID()
        let items: [MediaItem]
        /// Open the new playlist's page once made (made empty, from the Playlists section).
        let opensPage: Bool
    }

    var picking: Picking?
    var creating: Creating?
    /// A playlist to edit: its page opens (if it isn't showing) and goes into edit mode.
    var editRequest: PlaylistID?
    /// Asks before deleting it.
    var deleting: Playlist?
    /// A page to open on the current tab (MainShell pushes it and clears this).
    var opening: PlaylistID?
    var filter: Filter = .all

    var isPresentingSheet: Bool { picking != nil }

    func addToPlaylist(_ items: [MediaItem]) {
        guard !items.isEmpty else { return }
        picking = Picking(items: items)
    }

    func newPlaylist(with items: [MediaItem] = [], opensPage: Bool = false) {
        creating = Creating(items: items, opensPage: opensPage)
    }

    func edit(_ id: PlaylistID) {
        editRequest = id
        opening = id
    }

    func confirmDelete(_ playlist: Playlist) { deleting = playlist }

    func open(_ id: PlaylistID) { opening = id }
}

extension View {
    /// The playlist sheets, the delete question, the toast and the playlists' alerts. `isActive`
    /// false leaves them to another copy (Apple TV: the Now Playing cover has its own while up).
    func playlistPresentation(_ library: LibraryModel, coordinator: PlaylistCoordinator, isActive: Bool = true) -> some View {
        modifier(PlaylistPresentation(library: library, coordinator: coordinator, isActive: isActive))
    }
}

private struct PlaylistPresentation: ViewModifier {
    let library: LibraryModel
    @Bindable var coordinator: PlaylistCoordinator
    let isActive: Bool

    func body(content: Content) -> some View {
        let playlists: PlaylistsModel = library.playlists
        // Read while the alert is up: `creating` is cleared as it closes, before the server answers.
        let opensPage = coordinator.creating?.opensPage ?? false
        content
            .overlay(alignment: .bottom) {
                if isActive { PlaylistToast(playlists: playlists) }
            }
            .sheet(item: active($coordinator.picking)) { picking in
                AddToPlaylistSheet(items: picking.items)
                    .playlistSheetStyle(library, coordinator: coordinator)
            }
            .newPlaylistAlert(isPresented: Binding(get: { isActive && coordinator.creating != nil },
                                                   set: { if !$0 { coordinator.creating = nil } }),
                              library: library, items: coordinator.creating?.items ?? []) { [coordinator] playlist in
                if opensPage { coordinator.open(playlist.id) }
            }
            .alert(coordinator.deleting.map { "Delete “\($0.title)”?" } ?? "",
                   isPresented: Binding(get: { isActive && coordinator.deleting != nil },
                                        set: { if !$0 { coordinator.deleting = nil } }),
                   presenting: coordinator.deleting) { playlist in
                Button("Delete", role: .destructive) { Task { await playlists.delete(playlist.id) } }
                Button("Cancel", role: .cancel) {}
            } message: { playlist in
                Text(playlist.isSmart ? "The smart playlist goes from \(serverName(playlist)). Your music stays."
                     : "The playlist goes from \(serverName(playlist)). Its songs stay in your library.")
            }
            // While a sheet is up its own copy shows the alert (a view under a sheet can't).
            .errorAlert(Binding(get: { isActive && !coordinator.isPresentingSheet ? playlists.alert : nil },
                                set: { playlists.alert = $0 }))
    }

    private func active<T>(_ binding: Binding<T?>) -> Binding<T?> {
        Binding(get: { isActive ? binding.wrappedValue : nil }, set: { binding.wrappedValue = $0 })
    }

    private func serverName(_ playlist: Playlist) -> String {
        library.serverName(playlist.id.serverID) ?? "the server"
    }
}

extension View {
    /// What every playlist sheet needs: the app's metrics and look, the models, and the playlists'
    /// alerts (shown from the sheet, which the screen under it can't).
    func playlistSheetStyle(_ library: LibraryModel, coordinator: PlaylistCoordinator) -> some View {
        modifier(PlaylistSheetStyle(library: library, coordinator: coordinator))
    }
}

private struct PlaylistSheetStyle: ViewModifier {
    let library: LibraryModel
    let coordinator: PlaylistCoordinator

    func body(content: Content) -> some View {
        @Bindable var playlists = library.playlists
        content
            .errorAlert($playlists.alert)
            .environment(library)
            .environment(coordinator)
            .adaptiveMetrics()
            .preferredColorScheme(.dark)
            .tint(Palette.accent)
            #if os(macOS)
            .frame(minWidth: 480, idealWidth: 540, minHeight: 520, idealHeight: 640)
            #endif
    }
}

// MARK: Menu items

/// "Add to Playlist…" for a song, album or artist's menus (next to Play Next and Add to Queue).
struct AddToPlaylistMenuItem: View {
    let items: [MediaItem]
    @Environment(PlaylistCoordinator.self) private var coordinator

    var body: some View {
        if let first = items.first, Playlist.Kind(for: first.type) == .audio {
            Button { coordinator.addToPlaylist(items) } label: {
                Label("Add to Playlist…", systemImage: "text.badge.plus")
            }
        }
    }
}

// MARK: Toast

/// The latest playlist confirmation at the bottom of the screen ("Added to “Road Trip”"): a
/// message only, no buttons. Goes by itself after a few seconds; VoiceOver
/// reads it as it appears.
private struct PlaylistToast: View {
    let playlists: PlaylistsModel
    @Environment(\.metrics) private var metrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let notice = playlists.notice {
                HStack(spacing: metrics.bodySize * 0.9) {
                    Image(systemName: notice.isRemoval ? "minus.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(notice.isRemoval ? Palette.textSecondary : Palette.accent)
                        .accessibilityHidden(true)
                    Text(notice.message)
                        .textRole(.body)
                        .fontWeight(.semibold)
                        .foregroundStyle(Palette.text)
                        .lineLimit(2)
                }
                .padding(.horizontal, metrics.bodySize * 1.1)
                .padding(.vertical, metrics.layout == .tv ? 14 : 8)
                .frame(minHeight: metrics.layout == .tv ? 72 : 44)
                .glassSurface(in: Capsule())
                .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
                .frame(maxWidth: metrics.layout == .tv ? 900 : 520)
                .padding(.horizontal, metrics.screenMargin)
                .padding(.bottom, Self.bottomClearance(metrics))
                .id(notice.id)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                .task(id: notice.id) {
                    AccessibilityNotification.Announcement(notice.message).post()
                    try? await Task.sleep(for: .seconds(4))
                    if playlists.notice?.id == notice.id { playlists.notice = nil }
                }
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.4, dampingFraction: 0.85),
                   value: playlists.notice?.id)
    }

    /// Above the tab bar and mini player (iPhone), the pill or banner (Mac).
    private static func bottomClearance(_ metrics: Metrics) -> CGFloat {
        #if os(iOS)
        metrics.layout == .compact ? 118 : 90
        #elseif os(macOS)
        84
        #else
        60
        #endif
    }
}

// MARK: Pictures

enum PlaylistImage {
    /// A picture chosen for a playlist as JPEG, at most `maxPixels` on its longer side (photos can
    /// be HEIC and huge; the server takes JPEG or PNG).
    static func jpeg(from data: Data, maxPixels: Int = 1200) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels,
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// For showing a picture just chosen, before the server has it.
    static func cgImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
