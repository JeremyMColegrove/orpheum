import AppCore
import DesignSystem
import MediaCore
import SwiftUI

// One look for a song wherever songs are listed (the Songs page, an album, Music's shelves): a
// row with its own soft band, a leading slot (the cover, or the track number on an album) that
// turns into play/pause when pointed at or focused, and the song playing marked in amber with a
// moving waveform. Choosing a row plays it; choosing the song that's playing pauses or resumes it.

/// What the leading slot shows when the row is at rest.
enum SongRowLeading {
    /// The album cover (the Songs page, shelves).
    case cover
    /// The track number (an album's page).
    case number(Int?)
    /// A rank beside the cover (Top Songs).
    case rankedCover(Int)
}

struct SongListRow: View {
    let song: MediaItem
    var leading: SongRowLeading = .cover
    /// An Album column (the Songs page on wide screens); elsewhere the album joins the artist line.
    var showsAlbumColumn = false
    /// The album in the artist line, when there's no column for it.
    var showsAlbumInLine = false
    /// Whether the artist line shows at all (on an album, only a compilation's songs name theirs).
    var showsArtist = true
    /// Every other row gets a faint band, so long lists read row by row.
    var striped = false
    /// A playlist's page: Remove from This Playlist in the menu.
    var onRemove: (() -> Void)?
    /// A playlist's page: Move Up and Move Down in the menu (nil at the top or bottom).
    var onMoveUp: (() -> Void)?
    var onMoveDown: (() -> Void)?
    let play: (MusicPlayer) -> Void

    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    @Environment(\.openRoute) private var openRoute
    @State private var hovering = false

    var body: some View {
        let music: MusicPlayer = library.music
        let isCurrent = music.current?.id == song.id
        Button {
            if isCurrent { music.togglePlayPause() } else { play(music) }
        } label: {
            SongRowLabel(song: song, leading: leading, isCurrent: isCurrent, isPlaying: music.isPlaying,
                         hovering: hovering, showsAlbumColumn: showsAlbumColumn && metrics.layout != .compact,
                         detailLine: detailLine, artworkURL: music.artworkURL(for: song, size: metrics.pixels(Int(coverSize * 2))),
                         coverSize: coverSize, trailingInset: menuWidth, downloaded: library.downloadedIDs.contains(song.id))
        }
        .buttonStyle(SongRowButtonStyle(striped: striped, hovering: hovering, isCurrent: isCurrent))
        .playableOffline(isCurrent || library.canPlay(song))
        #if !os(tvOS)
        .overlay(alignment: .trailing) {
            // "…" sits over the row's right end, outside its button, so it opens a menu rather than
            // playing. Always there on iPhone (no pointer to reveal it); on the Mac, with the pointer.
            if metrics.layout == .compact || hovering {
                Menu { menuItems } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: metrics.bodySize * 0.9, weight: .semibold))
                        .foregroundStyle(Palette.textSecondary)
                        .frame(width: menuWidth, height: menuWidth)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.trailing, rowInset * 0.5)
                .accessibilityLabel("More for \(song.title)")
            }
        }
        .onHover { hovering = $0 }
        #endif
        .contextMenu { menuItems }
        .accessibilityLabel(accessibilityLabel(isCurrent: isCurrent, isPlaying: music.isPlaying))
        .accessibilityHint(isCurrent ? (music.isPlaying ? "Pauses" : "Resumes") : "Plays. More actions in the context menu.")
    }

    @ViewBuilder
    private var menuItems: some View {
        Button { play(library.music) } label: { Label("Play", systemImage: "play.fill") }
        QueueMenuItems(item: song)
        if let album = song.parentID {
            Button { openRoute(.item(album)) } label: { Label("Go to Album", systemImage: "square.stack") }
        }
        if let artist = song.grandparentID {
            Button { openRoute(.item(artist)) } label: { Label("Go to Artist", systemImage: "music.mic") }
        }
        if onMoveUp != nil || onMoveDown != nil || onRemove != nil {
            Divider()
        }
        if let onMoveUp {
            Button(action: onMoveUp) { Label("Move Up", systemImage: "arrow.up") }
        }
        if let onMoveDown {
            Button(action: onMoveDown) { Label("Move Down", systemImage: "arrow.down") }
        }
        if let onRemove {
            Button(role: .destructive, action: onRemove) { Label("Remove from This Playlist", systemImage: "minus.circle") }
        }
    }

    private var coverSize: CGFloat { metrics.isTV ? 64 : 40 }
    private var rowInset: CGFloat { metrics.isTV ? 20 : 12 }
    /// Room kept at the row's right end for "…" (none on Apple TV, which uses the context menu).
    private var menuWidth: CGFloat {
        #if os(tvOS)
        0
        #else
        metrics.layout == .compact ? 32 : 28
        #endif
    }

    private var detailLine: String? {
        let album = showsAlbumInLine || (showsAlbumColumn && metrics.layout == .compact) ? song.parentTitle : nil
        return [showsArtist ? MusicPlayer.artist(of: song) : nil, album].dotJoined
    }

    private func accessibilityLabel(isCurrent: Bool, isPlaying: Bool) -> String {
        var parts = [song.title]
        if let detailLine { parts.append(detailLine) }
        if let duration = song.duration, duration > 0 { parts.append(ItemText.spokenDuration(duration)) }
        if isCurrent { parts.append(isPlaying ? "Playing" : "Paused") }
        return parts.joined(separator: ", ")
    }
}

/// The row's contents; `isFocused` comes from the button it's in (Apple TV, keyboard).
private struct SongRowLabel: View {
    let song: MediaItem
    let leading: SongRowLeading
    let isCurrent: Bool
    let isPlaying: Bool
    let hovering: Bool
    let showsAlbumColumn: Bool
    let detailLine: String?
    let artworkURL: URL?
    let coverSize: CGFloat
    let trailingInset: CGFloat
    var downloaded = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.metrics) private var metrics

    var body: some View {
        let active = hovering || isFocused
        HStack(spacing: metrics.bodySize * 0.8) {
            if case let .rankedCover(rank) = leading {
                Text("\(rank)")
                    .monospacedDigit()
                    .foregroundStyle(Palette.textTertiary)
                    .frame(width: metrics.bodySize * 1.4, alignment: .trailing)
            }
            SongLeadingSlot(leading: leading, isCurrent: isCurrent, isPlaying: isPlaying, active: active,
                            artworkURL: artworkURL, size: coverSize)
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .fontWeight(isCurrent ? .semibold : .medium)
                    .foregroundStyle(isCurrent ? Palette.accent : Palette.text)
                if let detailLine {
                    Text(detailLine).textRole(.caption).foregroundStyle(Palette.textSecondary)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            if downloaded {
                DownloadedMark(onArtwork: false)
            }
            if showsAlbumColumn {
                SongAlbumColumn(title: song.parentTitle)
            }
            if let duration = song.duration, duration > 0 {
                SongDurationText(duration)
            }
            Color.clear.frame(width: trailingInset, height: 1)
        }
        .textRole(.body)
    }
}

/// The cover or track number; play/pause over it when the row is pointed at or focused, and a
/// moving waveform on the song playing.
private struct SongLeadingSlot: View {
    let leading: SongRowLeading
    let isCurrent: Bool
    let isPlaying: Bool
    let active: Bool
    let artworkURL: URL?
    let size: CGFloat
    @Environment(\.metrics) private var metrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        switch leading {
        case .cover, .rankedCover:
            RemoteImage(url: artworkURL, maxPixelSize: metrics.pixels(Int(size * 2)), systemImage: "music.note")
                .frame(width: size, height: size)
                .overlay {
                    if let glyph {
                        Palette.scrim
                        glyphView(glyph).foregroundStyle(isCurrent && !active ? Palette.accent : Palette.text)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius * 0.45, style: .continuous))
        case let .number(number):
            ZStack {
                if let glyph {
                    glyphView(glyph).foregroundStyle(isCurrent ? Palette.accent : Palette.text)
                } else {
                    Text(number.map(String.init) ?? "")
                        .monospacedDigit()
                        .foregroundStyle(Palette.textTertiary)
                }
            }
            .frame(width: metrics.bodySize * 2, height: size * 0.75)
        }
    }

    /// Play or pause when the row is pointed at; otherwise the waveform on the current song.
    private var glyph: String? {
        if active { return isCurrent && isPlaying ? "pause.fill" : "play.fill" }
        if isCurrent { return "waveform" }
        return nil
    }

    @ViewBuilder
    private func glyphView(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: metrics.bodySize * (name == "waveform" ? 1 : 0.85), weight: .bold))
            .symbolEffect(.variableColor.iterative.dimInactiveLayers, isActive: name == "waveform" && isPlaying && !reduceMotion)
            .contentTransition(.symbolEffect(.replace))
            .accessibilityHidden(true)
    }
}

/// A song row's band: a faint stripe on every other row, brighter under the pointer or focus, an
/// amber wash on the song playing.
struct SongRowButtonStyle: ButtonStyle {
    let striped: Bool
    let hovering: Bool
    let isCurrent: Bool

    func makeBody(configuration: Configuration) -> some View {
        RowBand(configuration: configuration, striped: striped, hovering: hovering, isCurrent: isCurrent)
    }

    private struct RowBand: View {
        let configuration: ButtonStyleConfiguration
        let striped: Bool
        let hovering: Bool
        let isCurrent: Bool
        @Environment(\.isFocused) private var isFocused
        @Environment(\.metrics) private var metrics
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let tv = metrics.isTV
            configuration.label
                .padding(.vertical, tv ? 12 : 7)
                .padding(.horizontal, tv ? 20 : 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(fill, in: RoundedRectangle(cornerRadius: tv ? metrics.buttonRadius : 8, style: .continuous))
                .scaleEffect(isFocused && tv && !reduceMotion ? 1.02 : 1)
                .animation(Motion.focus(reduced: reduceMotion), value: isFocused)
                .animation(.easeOut(duration: 0.12), value: hovering)
                .contentShape(Rectangle())
        }

        private var fill: Color {
            if configuration.isPressed { return Palette.raised }
            if isFocused { return metrics.isTV ? Palette.raised : Palette.surface }
            if hovering { return Palette.surface }
            if isCurrent { return Palette.accent.opacity(0.08) }
            return striped ? Palette.surface.opacity(0.55) : .clear
        }
    }
}

/// Column headings over the Songs page's rows (Mac, iPad, Apple TV): Title, Album, Time.
struct SongListHeader: View {
    var showsAlbumColumn = true
    var coverSize: CGFloat
    @Environment(\.metrics) private var metrics

    var body: some View {
        HStack(spacing: metrics.bodySize * 0.8) {
            Text("Title")
                .padding(.leading, coverSize + metrics.bodySize * 0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
            if showsAlbumColumn {
                Text("Album").frame(maxWidth: metrics.albumColumnWidth, alignment: .leading)
            }
            Text("Time")
                .frame(minWidth: metrics.bodySize * 3, alignment: .trailing)
            #if !os(tvOS)
            Color.clear.frame(width: 28, height: 1)
            #endif
        }
        .font(.system(size: metrics.captionSize, weight: .semibold))
        .foregroundStyle(Palette.textTertiary)
        .padding(.horizontal, metrics.isTV ? 20 : 12)
        .padding(.bottom, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.stroke).frame(height: 1) }
        .accessibilityElement(children: .combine)
    }
}

extension Metrics {
    /// The Songs page's Album column: at most this wide, so on a wide window the extra room goes
    /// to the title (narrow windows share the width evenly).
    var albumColumnWidth: CGFloat { layout == .tv ? 480 : 320 }
}

/// A song row's length, in its own right-aligned column.
struct SongDurationText: View {
    let duration: TimeInterval
    @Environment(\.metrics) private var metrics

    init(_ duration: TimeInterval) { self.duration = duration }

    var body: some View {
        Text(ItemText.clock(duration))
            .textRole(.caption)
            .monospacedDigit()
            .foregroundStyle(Palette.textTertiary)
            .frame(minWidth: metrics.bodySize * 3, alignment: .trailing)
    }
}

/// A song row's Album column, on screens wide enough for one.
struct SongAlbumColumn: View {
    let title: String?
    @Environment(\.metrics) private var metrics

    var body: some View {
        Text(title ?? "")
            .textRole(.caption)
            .foregroundStyle(Palette.textSecondary)
            .lineLimit(1)
            .frame(maxWidth: metrics.albumColumnWidth, alignment: .leading)
    }
}
