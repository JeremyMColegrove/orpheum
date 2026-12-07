import AppCore
import DesignSystem
import MediaCore
import PlaybackKit
import SwiftUI

/// TV, Mac, iPad (beside the cover) and iPhone (in its place): the queue as a system list; swipe a
/// song left to remove it (Apple TV: long press). Put away by the chevron at the top, Esc, Back,
/// or the Up Next button.
struct UpNextList: View {
    let music: MusicPlayer
    @Environment(\.metrics) private var metrics
    @Environment(PlaylistCoordinator.self) private var playlistCoordinator
    /// Apple TV: the list opens on its first song (what plays next), not on whichever row is
    /// nearest the button focus came from.
    @FocusState private var focusedRow: MusicQueue.Entry.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.bodySize * 0.6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Up Next").textRole(.rowTitle).foregroundStyle(Palette.text)
                Spacer(minLength: 8)
                if !queueSongs.isEmpty {
                    Button { playlistCoordinator.newPlaylist(with: queueSongs) } label: {
                        Label("Save as Playlist", systemImage: "text.badge.plus")
                    }
                    .buttonStyle(ListRowButtonStyle())
                    .fixedSize()
                    .textRole(.caption)
                    .foregroundStyle(Palette.textSecondary)
                    .help("Save the song playing and Up Next as a new playlist")
                }
            }
            if music.queue.upNext.isEmpty {
                Text(music.queue.repeatMode == .all ? "The queue starts over after this song." : "Nothing after this song.")
                    .textRole(.body)
                    .foregroundStyle(Palette.textSecondary)
                Spacer(minLength: 0)
            } else {
                // A system list: swipe a song left for Remove.
                List {
                    ForEach(music.queue.upNext) { entry in
                        QueueRow(music: music, entry: entry)
                            .focused($focusedRow, equals: entry.id)
                            .id(entry.id)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
                            #if !os(tvOS)
                            .listRowSeparator(.hidden)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) { music.remove(entry.id) } label: {
                                    Label("Remove", systemImage: "xmark")
                                }
                            }
                            #endif
                    }
                }
                .listStyle(.plain)
                #if os(tvOS)
                .defaultFocus($focusedRow, music.queue.upNext.first?.id)
                #endif
                #if !os(tvOS)
                .scrollContentBackground(.hidden)
                #endif
                .scrollIndicators(.hidden)
                #if os(tvOS)
                .onAppear {
                    // Once the rows exist (the next update).
                    Task { focusedRow = music.queue.upNext.first?.id }
                }
                #endif
            }
        }
        .focusGroup()
    }

    /// The song playing and Up Next, as a playlist can hold them: songs, from the playing song's
    /// server (a playlist belongs to one server).
    private var queueSongs: [MediaItem] {
        guard let current = music.queue.current?.item else { return [] }
        let songs = [current] + music.queue.upNext.map(\.item)
        var seen = Set<ItemID>()
        return songs.filter { $0.type == .track && $0.id.serverID == current.id.serverID && seen.insert($0.id).inserted }
    }
}

private struct QueueRow: View {
    let music: MusicPlayer
    let entry: MusicQueue.Entry
    @Environment(\.metrics) private var metrics

    var body: some View {
        let size: CGFloat = metrics.isTV ? 64 : 44
        Button { music.playNow(entry.id) } label: {
            HStack(spacing: metrics.bodySize * 0.8) {
                RemoteImage(url: music.artworkURL(for: entry.item, size: 120), maxPixelSize: 120, systemImage: "music.note")
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.item.title).textRole(.body).foregroundStyle(Palette.text).lineLimit(1)
                    if let artist = MusicPlayer.artist(of: entry.item) {
                        Text(artist).textRole(.caption).foregroundStyle(Palette.textSecondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Text(ItemText.clock(entry.item.duration ?? 0)).textRole(.caption).monospacedDigit().foregroundStyle(Palette.textTertiary)
            }
        }
        .buttonStyle(ListRowButtonStyle())
        .contextMenu {
            Button(role: .destructive) { music.remove(entry.id) } label: { Label("Remove from Queue", systemImage: "minus.circle") }
        }
        .accessibilityHint("Plays this song now; the rest of Up Next stays")
    }
}
