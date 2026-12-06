import AppCore
import DesignSystem
import MediaCore
import SwiftUI

// An album's page, one system list: the cover beside its title, artist and Play/Shuffle (stacked
// and centred on iPhone) over a blur of the cover; the songs across the page's width; then the
// release, the length and the label, and the artist's other albums, so even a single isn't an
// empty page.

struct AlbumHeader: View {
    let model: ItemDetailModel
    let item: MediaItem
    /// The status bar's height on iPhone (the page runs up under it).
    let topSafeInset: CGFloat
    /// Focus starts on Play, not the first song.
    var playFocus: FocusState<Bool>.Binding?
    @Environment(\.metrics) private var metrics
    @Environment(\.pageTopInset) private var pageTopInset

    var body: some View {
        Group {
            if metrics.layout == .compact {
                VStack(spacing: metrics.bodySize * 0.6) {
                    cover(size: 260)
                        .padding(.bottom, metrics.bodySize * 0.4)
                    titleBlock(alignment: .center)
                    MusicActions(item: item, playFocus: playFocus)
                        .padding(.top, metrics.bodySize * 0.4)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, metrics.screenMargin)
                .padding(.top, topSafeInset + metrics.pageHeaderTop)
            } else {
                HStack(alignment: .bottom, spacing: metrics.cardSpacing * 1.6) {
                    cover(size: metrics.isTV ? 380 : 232)
                    VStack(alignment: .leading, spacing: metrics.bodySize * 0.55) {
                        titleBlock(alignment: .leading)
                        MusicActions(item: item, playFocus: playFocus)
                            .padding(.top, metrics.bodySize * 0.5)
                    }
                    .frame(maxWidth: metrics.heroTextWidth, alignment: .leading)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, metrics.screenMargin)
                .padding(.top, pageTopInset + metrics.pageHeaderTop)
            }
        }
        .padding(.bottom, metrics.bodySize * 0.5)
        .background(alignment: .top) { BlurredCover(url: coverURL(pixels: 200)) }
    }

    private func cover(size: CGFloat) -> some View {
        RemoteImage(url: coverURL(pixels: Int(size * 2)), maxPixelSize: metrics.pixels(Int(size * 2)), systemImage: "music.note")
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: metrics.cardRadius, style: .continuous).strokeBorder(Palette.stroke, lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func titleBlock(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: metrics.bodySize * 0.35) {
            if metrics.layout != .compact {
                Text(kind.uppercased())
                    .font(.system(size: metrics.captionSize, weight: .bold))
                    .tracking(1.2)
                    .foregroundStyle(Palette.textTertiary)
            }
            Text(item.title)
                .textRole(metrics.layout == .compact ? .title : .display)
                .foregroundStyle(Palette.text)
                .multilineTextAlignment(alignment == .center ? .center : .leading)
                .lineLimit(2)
                .minimumScaleFactor(0.6)
                .accessibilityAddTraits(.isHeader)
            // Plain text, not a link: nothing in the header but its buttons takes focus.
            if let artist = item.parentTitle, !artist.isEmpty {
                Text(artist).textRole(.headline).foregroundStyle(Palette.accent).lineLimit(1)
            }
            MetadataLine(metadata)
            if let error = model.loadError {
                Label(error.message, systemImage: "wifi.exclamationmark")
                    .textRole(.caption)
                    .foregroundStyle(Palette.textSecondary)
            }
        }
    }

    private var tracks: [MediaItem] { model.children.filter { $0.type == .track } }

    /// "Single" for one song, "EP" for a handful, else "Album".
    private var kind: String {
        switch tracks.count {
        case 1: "Single"
        case 2...4: "EP"
        default: "Album"
        }
    }

    private var metadata: [String] {
        var parts: [String] = []
        if metrics.layout == .compact, kind != "Album" { parts.append(kind) }
        if let genre = item.genres.first { parts.append(genre) }
        if let year = item.year { parts.append(String(year)) }
        return parts
    }

    private func coverURL(pixels: Int) -> URL? {
        model.imageURL(item.primaryImage, width: metrics.pixels(pixels), height: metrics.pixels(pixels))
    }
}

/// The cover, blurred and darkened, behind the header, fading into the page (albums, playlists).
struct BlurredCover: View {
    let url: URL?

    var body: some View {
        // Exactly the header's size: the square cover, filled across a wide header, is taller
        // than it and would otherwise spill past its bottom (over the gap before the songs, cut
        // off by the list row).
        Color.clear
            .overlay {
                RemoteImage(url: url, maxPixelSize: 200) { Color.clear }
                    .scaleEffect(1.4)
                    .blur(radius: 70)
                    .opacity(0.55)
            }
            .clipped()
            // Fades into the page by the header's bottom edge: no seam where the songs start.
            .overlay {
                LinearGradient(stops: [
                    .init(color: Palette.background.opacity(0.2), location: 0),
                    .init(color: Palette.background, location: 1),
                ], startPoint: .top, endPoint: .bottom)
            }
            .accessibilityHidden(true)
    }
}

/// An album's page as one system list: the header, the songs disc by disc across the page, then
/// the release, the length, the label, and the artist's other albums.
struct AlbumList: View {
    let model: ItemDetailModel
    let item: MediaItem
    let topSafeInset: CGFloat
    @Environment(\.metrics) private var metrics
    @FocusState private var playFocused: Bool

    var body: some View {
        let songs = MusicPlayer.inAlbumOrder(model.children)
        let discs = Set(songs.map { $0.parentIndex ?? 1 })
        List {
            AlbumHeader(model: model, item: item, topSafeInset: topSafeInset,
                        playFocus: $playFocused)
                .padding(.bottom, metrics.rowSpacing * 1.5)
                .plainListRow(inset: 0)
            ForEach(Indexed(songs), id: \.element.id) { row in
                let index = row.index
                let song = row.element
                if discs.count > 1, index == 0 || songs[index - 1].parentIndex != song.parentIndex {
                    Label("Disc \(song.parentIndex ?? 1)", systemImage: "opticaldisc")
                        .textRole(.headline)
                        .foregroundStyle(Palette.textSecondary)
                        .padding(.top, index == 0 ? 0 : metrics.bodySize)
                        .padding(.bottom, 6)
                        .plainListRow(inset: metrics.screenMargin)
                }
                SongListRow(song: song, leading: .number(song.index), showsArtist: namesOwnArtist(song),
                            striped: index.isMultiple(of: 2)) { music in
                    music.play(songs, startingAt: index)
                }
                .plainListRow(inset: metrics.screenMargin - rowInset)
            }
            AlbumFooter(item: item, songs: songs)
                .padding(.top, metrics.rowSpacing)
                .plainListRow(inset: metrics.screenMargin)
            if !model.moreByArtist.isEmpty {
                Shelf(item.parentTitle.map { "More by \($0)" } ?? "More by This Artist",
                      data: model.moreByArtist, cardWidth: metrics.posterWidth) { album in
                    PosterLink(item: album)
                }
                .padding(.top, metrics.rowSpacing)
                .plainListRow(inset: 0)
            }
            Color.clear.frame(height: metrics.screenMarginVertical * 2).plainListRow(inset: 0)
        }
        .pageList()
        // Focus starts on Play, not the first song (the list would pick its first row). Set
        // outright once the header exists as well, as Now Playing does.
        .defaultFocus($playFocused, true)
        .onAppear { Task { playFocused = true } }
    }

    private var rowInset: CGFloat { metrics.isTV ? 20 : 12 }

    /// A compilation's song names its own artist; a song by the album's artist doesn't repeat it.
    private func namesOwnArtist(_ song: MediaItem) -> Bool {
        guard let own = song.originalTitle?.trimmingCharacters(in: .whitespaces), !own.isEmpty else { return false }
        return own != item.parentTitle
    }
}

/// "March 3, 2021", "12 songs, 48 min", "℗ Label".
private struct AlbumFooter: View {
    let item: MediaItem
    let songs: [MediaItem]
    @Environment(\.metrics) private var metrics

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let released { Text(released) }
            Text(summary)
            if let studio = item.studio, !studio.isEmpty { Text("℗ \(studio)") }
        }
        .textRole(.caption)
        .foregroundStyle(Palette.textTertiary)
        .accessibilityElement(children: .combine)
    }

    private var released: String? {
        if let date = item.releaseDate,
           let day = Calendar.current.date(from: DateComponents(year: date.year, month: date.month, day: date.day)) {
            return day.formatted(date: .long, time: .omitted)
        }
        return item.year.map(String.init)
    }

    private var summary: String {
        let count = songs.isEmpty ? (item.leafCount ?? 0) : songs.count
        let total = songs.compactMap(\.duration).reduce(0, +)
        let length = ItemText.runtime(total > 0 ? total : item.duration)
        return ["\(count) \(count == 1 ? "song" : "songs")", length].compactMap(\.self).joined(separator: ", ")
    }
}
