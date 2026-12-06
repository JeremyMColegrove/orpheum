import AppCore
import DesignSystem
import LibraryStore
import MediaCore
import SwiftUI

/// Listen's Playlists section: every music playlist as a grid of covers, New Playlist first (as
/// on Spotify). The sort and filter menu sits in the top bar on Apple TV and the Mac, in the
/// header on iPhone (as the library grids do).
struct PlaylistsScreen: View {
    let library: LibraryModel
    var optionsInHeader = true
    @Environment(PlaylistCoordinator.self) private var coordinator
    @Environment(\.metrics) private var metrics
    @Environment(\.pageTopInset) private var pageTopInset

    private var playlists: PlaylistsModel { library.playlists }

    var body: some View {
        let shown = playlists.playlists.filter { $0.kind == .audio && coordinator.filter.includes($0) }
        ScrollView {
            VStack(alignment: .leading, spacing: metrics.rowSpacing * 0.6) {
                header(count: shown.count)
                if !playlists.hasLoaded {
                    LazyVGrid(columns: columns, spacing: metrics.cardSpacing * 1.4) {
                        ForEach(0..<12, id: \.self) { _ in SkeletonCard(aspectRatio: 1) }
                    }
                    .padding(.horizontal, metrics.screenMargin)
                    .accessibilityLabel("Loading")
                } else if shown.isEmpty, let error = playlists.loadError {
                    ErrorPanel(error) { Task { await playlists.reload() } }
                        .frame(minHeight: 360)
                } else if shown.isEmpty && coordinator.filter != .all {
                    StatusPanel(systemImage: "line.3.horizontal.decrease.circle", title: "No Matches",
                                message: coordinator.filter == .smart ? "You have no smart playlists."
                                    : "You have no regular playlists yet.")
                        .frame(minHeight: 360)
                } else {
                    LazyVGrid(columns: columns, spacing: metrics.cardSpacing * 1.4) {
                        NewPlaylistTile()
                        ForEach(shown) { playlist in
                            PlaylistTile(playlist: playlist)
                        }
                    }
                    .padding(.horizontal, metrics.screenMargin)
                    .focusGroup()
                    if shown.isEmpty {
                        Text("Make one here, or choose Add to Playlist in any song, album or artist’s menu.")
                            .textRole(.body)
                            .foregroundStyle(Palette.textSecondary)
                            .padding(.horizontal, metrics.screenMargin)
                    }
                }
            }
            .padding(.bottom, metrics.screenMarginVertical)
        }
        .scrollIndicators(.hidden)
        .reportsScrollOffset()
        .task(id: library.revision) { await playlists.reload() }
    }

    private func header(count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: metrics.cardSpacing * 0.6) {
            Text("Playlists").textRole(.title).lineLimit(1)
            if playlists.hasLoaded {
                Text("\(count)").textRole(.headline).foregroundStyle(Palette.textTertiary)
            }
            if let summary {
                Text(summary).textRole(.body).foregroundStyle(Palette.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if optionsInHeader {
                PlaylistOptionsMenu(playlists: playlists)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] }
            }
        }
        .padding(.horizontal, metrics.screenMargin)
        .padding(.top, metrics.screenMarginVertical * 0.5 + pageTopInset)
        .focusGroup()
    }

    /// The filter and sort in force, when not the usual ones.
    private var summary: String? {
        var parts: [String] = []
        if coordinator.filter != .all { parts.append(coordinator.filter.title) }
        if playlists.order != .recentlyPlayed { parts.append(playlists.order.title) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: metrics.posterWidth * 1.1, maximum: metrics.posterWidth * 1.45),
                  spacing: metrics.cardSpacing, alignment: .top)]
    }
}

extension PlaylistOrder {
    static let menuOrder: [PlaylistOrder] = [.recentlyPlayed, .recentlyUpdated, .recentlyAdded, .title]

    var title: String {
        switch self {
        case .recentlyPlayed: "Recently Played"
        case .recentlyUpdated: "Recently Updated"
        case .recentlyAdded: "Recently Added"
        case .title: "Name"
        }
    }
}

/// The Playlists section's sort and filter, in the same round glass button as the library grids'.
struct PlaylistOptionsMenu: View {
    let playlists: PlaylistsModel
    @Environment(PlaylistCoordinator.self) private var coordinator

    var body: some View {
        @Bindable var coordinator = coordinator
        @Bindable var playlists = playlists
        GlassMenu(round: true) {
            Section("Sort By") {
                Picker("Sort By", selection: $playlists.order) {
                    ForEach(PlaylistOrder.menuOrder, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Section("Show") {
                Picker("Show", selection: $coordinator.filter) {
                    ForEach(PlaylistCoordinator.Filter.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        } label: {
            GlassIcon("Sort and Filter", systemImage: coordinator.filter != .all
                      ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
        .help("Sort and Filter")
    }
}

// MARK: Tiles

/// A playlist's picture: the one the user set, else the server's mosaic of its first songs.
struct PlaylistCover: View {
    let playlist: Playlist
    var pixels: Int = 320
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        RemoteImage(url: library.imageURL(playlist.image, serverID: playlist.id.serverID,
                                          width: metrics.pixels(pixels), height: metrics.pixels(pixels)),
                    maxPixelSize: metrics.pixels(pixels)) {
            ZStack {
                Palette.artworkPlaceholder
                Image(systemName: "music.note.list")
                    .font(.system(size: metrics.headlineSize * 1.6, weight: .light))
                    .foregroundStyle(Palette.textTertiary)
            }
        }
        .aspectRatio(1, contentMode: .fill)
        .accessibilityHidden(true)
    }
}

/// A playlist's cover, name and song count, opening its page; Play, Shuffle, Edit and Delete in
/// its context menu.
struct PlaylistTile: View {
    let playlist: Playlist
    @Environment(\.metrics) private var metrics

    var body: some View {
        RouteLink(.playlist(playlist.id)) {
            VStack(alignment: .leading, spacing: metrics.captionSize * 0.5) {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay { PlaylistCover(playlist: playlist, pixels: 360) }
                    .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius))
                    .cardFocusTarget()
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.title)
                        .font(.system(size: metrics.captionSize * 1.08, weight: .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    Text(PlaylistText.caption(playlist))
                        .font(.system(size: metrics.captionSize))
                        .foregroundStyle(Palette.textTertiary)
                        .lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(TileButtonStyle())
        .contextMenu { PlaylistMenuItems(playlist: playlist) }
    }
}

/// The Playlists section's first tile: a new, empty playlist (asking which server when more than
/// one has music), whose page opens once it's made.
private struct NewPlaylistTile: View {
    @Environment(PlaylistCoordinator.self) private var coordinator
    @Environment(\.metrics) private var metrics

    var body: some View {
        Button { coordinator.newPlaylist(opensPage: true) } label: {
            VStack(alignment: .leading, spacing: metrics.captionSize * 0.5) {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        ZStack {
                            Palette.surface
                            Image(systemName: "plus")
                                .font(.system(size: metrics.headlineSize * 1.8, weight: .light))
                                .foregroundStyle(Palette.textSecondary)
                        }
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: metrics.cardRadius)
                            .strokeBorder(Palette.stroke, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius))
                    .cardFocusTarget()
                Text("New Playlist")
                    .font(.system(size: metrics.captionSize * 1.08, weight: .semibold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
            }
        }
        .buttonStyle(TileButtonStyle())
    }
}

/// Play, Shuffle, and (not for smart playlists, which are read-only) Edit and Delete.
struct PlaylistMenuItems: View {
    let playlist: Playlist
    @Environment(LibraryModel.self) private var library
    @Environment(PlaylistCoordinator.self) private var coordinator

    var body: some View {
        let playlists: PlaylistsModel = library.playlists
        let id = playlist.id
        Button { Task { await playlists.play(id) } } label: { Label("Play", systemImage: "play.fill") }
        Button { Task { await playlists.play(id, shuffled: true) } } label: { Label("Shuffle", systemImage: "shuffle") }
        if playlist.contentsAreEditable {
            Divider()
            Button { coordinator.edit(id) } label: { Label("Edit", systemImage: "pencil") }
            Button(role: .destructive) { coordinator.confirmDelete(playlist) } label: {
                Label("Delete Playlist…", systemImage: "trash")
            }
        }
    }
}

enum PlaylistText {
    /// "Smart · 24 songs", "1 song", "Empty".
    static func caption(_ playlist: Playlist) -> String {
        let count = songs(playlist.itemCount, kind: playlist.kind)
        return playlist.isSmart ? "Smart · \(count)" : count
    }

    /// "24 songs, 1 hr 32 min".
    static func summary(_ playlist: Playlist) -> String {
        [songs(playlist.itemCount, kind: playlist.kind), playlist.itemCount > 0 ? ItemText.runtime(playlist.duration) : nil]
            .compactMap(\.self).joined(separator: ", ")
    }

    static func songs(_ count: Int, kind: Playlist.Kind) -> String {
        if count == 0 { return "Empty" }
        let noun = kind == .audio ? (count == 1 ? "song" : "songs") : (count == 1 ? "video" : "videos")
        return "\(count) \(noun)"
    }
}

/// Music's Home: the playlists played most recently, after the first row.
struct PlaylistShelf: View {
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        let recent = library.playlists.recent
        if !recent.isEmpty {
            Shelf("Your Playlists", data: recent, cardWidth: metrics.posterWidth * 1.25) { playlist in
                PlaylistTile(playlist: playlist)
            }
        }
    }
}
