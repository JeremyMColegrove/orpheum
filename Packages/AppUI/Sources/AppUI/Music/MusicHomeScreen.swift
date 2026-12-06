import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// Listen's Home: Watch's Home layout, songs first. A hero (On Repeat, then new albums) with Play
/// and Shuffle, then rows: songs in columns
/// (choosing one plays the row from there), mixes (choosing one plays it shuffled), albums and
/// round artists (choosing one opens its page). See `MusicHomeModel` for what each row holds.
struct MusicHomeScreen: View {
    let library: LibraryModel
    @Environment(\.metrics) private var metrics
    @Environment(\.pageTopInset) private var pageTopInset

    private var model: MusicHomeModel { library.musicHome }

    var body: some View {
        GeometryReader { geometry in
            let heroHeight = max(320, geometry.size.height * metrics.heroHeightFraction)
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: metrics.rowSpacing) {
                    if !model.hasLoaded {
                        BackdropView(url: nil, ambient: nil, leadingFade: metrics.layout != .compact)
                            .frame(height: metrics.layout == .compact ? heroHeight
                                   : pageTopInset + metrics.pageHeaderTop + (metrics.layout == .tv ? 410 : 250))
                            .frame(maxWidth: .infinity)
                        ShelfSkeleton(cardWidth: metrics.posterWidth * 1.25, aspectRatio: 1)
                    } else {
                        if !model.featured.isEmpty {
                            MusicHero(items: model.featured, topSafeInset: geometry.safeAreaInsets.top)
                        } else {
                            Color.clear.frame(height: max(metrics.layout == .tv ? 140 : 80, pageTopInset + 12))
                        }
                        #if os(tvOS)
                        // Apple TV has no mini player: once Back closes Now Playing, this reopens it.
                        NowPlayingCard(music: library.music)
                        #endif
                        // Your playlists after the first row (or alone, before anything else has synced).
                        ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
                            MusicHomeRow(row: row)
                            if index == 0 { PlaylistShelf() }
                        }
                        if model.rows.isEmpty { PlaylistShelf() }
                        if model.rows.isEmpty && model.featured.isEmpty && library.playlists.recent.isEmpty {
                            if let error = model.loadError {
                                // A read failed: say so, rather than "nothing synced yet".
                                ErrorPanel(error) { Task { await model.reload() } }
                                    .frame(height: 360)
                            } else {
                                StatusPanel(systemImage: "music.note", title: "Nothing Here Yet",
                                            message: "Your music appears here once your libraries have synced.")
                                    .frame(height: 360)
                            }
                        }
                    }
                }
                .padding(.bottom, metrics.screenMarginVertical * 2)
            }
            .scrollIndicators(.hidden)
            .reportsScrollOffset()
            .ignoresSafeArea(edges: .top)
            #if os(tvOS)
            .contentMargins(.horizontal, 0, for: .scrollContent)
            .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
            #endif
        }
    }
}

// MARK: Hero

/// The featured mix or album: its backdrop (the album's art, else a blur of its cover), the cover,
/// what it is, and Play / Shuffle. Several featured items crossfade like Home's hero, with the
/// same rules (never while its buttons have focus, with Reduce Motion or VoiceOver, or under video).
private struct MusicHero: View {
    let items: [MusicHomeModel.Featured]
    /// The status bar's height on iPhone (the page runs up under it).
    let topSafeInset: CGFloat
    @State private var index = 0
    @FocusState private var buttonFocused: Bool
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    @Environment(\.openRoute) private var openRoute
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.pageTopInset) private var pageTopInset
    /// The tallest featured item's cover and details so far: the hero keeps that height, so the
    /// rows under it never move as it pages.
    @State private var tallest: CGFloat = 0

    var body: some View {
        let item = items[min(index, items.count - 1)]
        let compact = metrics.layout == .compact
        // iPhone: the cover keeps its distance from the top; a shorter item leaves room below.
        ZStack(alignment: compact ? .top : .bottomLeading) {
            MusicBackdrop(album: item.album)
                .id(item.id)
                .transition(.opacity)
            Group {
                if compact {
                    VStack(spacing: metrics.bodySize) {
                        cover(item, size: 220)
                        details(item)
                    }
                } else {
                    HStack(alignment: .bottom, spacing: metrics.cardSpacing * 1.5) {
                        cover(item, size: metrics.layout == .tv ? 380 : 232)
                        details(item)
                    }
                }
            }
            .padding(.horizontal, metrics.screenMargin)
            .padding(.bottom, metrics.rowSpacing * 0.5)
            // Measured at its own height, and written only when it grows: `tallest` sets the
            // hero's minHeight, so measuring the offered space loops (as Home's hero did, 2026-12-04).
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { height in
                if height > tallest + 0.5 { tallest = height }
            }
            // A fixed distance from the top, as on album and playlist pages (owner, 2026-12-01).
            // iPhone: below the status bar, as the album page's header (owner, 2026-12-02: the
            // cover sat under the Dynamic Island when it outgrew a share of the screen).
            .padding(.top, compact ? topSafeInset + metrics.pageHeaderTop : pageTopInset + metrics.pageHeaderTop)
            .frame(maxWidth: .infinity, alignment: compact ? .center : .leading)
        }
        .frame(minHeight: (compact ? topSafeInset : pageTopInset) + metrics.pageHeaderTop + tallest)
        .frame(maxWidth: .infinity)
        .clipped()
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : Motion.heroCrossfade, value: index)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Featured: \(item.title)")
        .accessibilityAction(named: "Next featured item") { page(by: 1) }
        .accessibilityAction(named: "Previous featured item") { page(by: -1) }
        .task(id: !buttonFocused && library.nowPlaying == nil && autoAdvances) {
            guard items.count > 1, !buttonFocused, library.nowPlaying == nil, autoAdvances else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: Motion.heroInterval)
                guard !Task.isCancelled, !buttonFocused, library.nowPlaying == nil, autoAdvances else { return }
                index = (index + 1) % items.count
            }
        }
        .onChange(of: items.map(\.id)) { index = 0; tallest = 0 }
    }

    private var autoAdvances: Bool { !reduceMotion && !voiceOver }

    private func page(by step: Int) {
        guard items.count > 1 else { return }
        index = (index + step + items.count) % items.count
    }

    private func cover(_ item: MusicHomeModel.Featured, size: CGFloat) -> some View {
        RemoteImage(url: library.music.artworkURL(for: item.album, size: metrics.pixels(Int(size * 2))),
                    maxPixelSize: metrics.pixels(Int(size * 2)), systemImage: "music.note")
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius))
            .shadow(color: .black.opacity(0.5), radius: 24, y: 12)
            .accessibilityHidden(true)
    }

    private func details(_ item: MusicHomeModel.Featured) -> some View {
        let compact = metrics.layout == .compact
        return VStack(alignment: compact ? .center : .leading, spacing: metrics.bodySize * 0.6) {
            Text(item.eyebrow)
                .textRole(.caption)
                .fontWeight(.bold)
                .textCase(.uppercase)
                .tracking(1.2)
                .foregroundStyle(Palette.textBody)
            Text(item.title)
                .textRole(.display)
                .textCase(.uppercase)
                .foregroundStyle(Palette.text)
                .lineLimit(2)
                .minimumScaleFactor(0.6)
                .multilineTextAlignment(compact ? .center : .leading)
            if let subtitle = item.subtitle {
                Text(subtitle)
                    .textRole(.headline)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(2)
                    .multilineTextAlignment(compact ? .center : .leading)
            }
            HStack(spacing: metrics.cardSpacing * 0.5) {
                Button { play(item, shuffled: false) } label: { Label("Play", systemImage: "play.fill") }
                    .actionButton(.primary, fillsWidth: compact)
                    .focused($buttonFocused)
                Button { play(item, shuffled: true) } label: { Label("Shuffle", systemImage: "shuffle") }
                    .actionButton(.secondary, fillsWidth: compact)
                if item.songs == nil, !compact {
                    Button { openRoute(.item(item.album.id)) } label: { Label("Go to Album", systemImage: "square.stack") }
                        .actionButton(.secondary)
                }
            }
            .padding(.top, metrics.bodySize * 0.3)
            .focusGroup()
            if items.count > 1 {
                PageDots(count: items.count, index: $index)
            }
        }
        .frame(maxWidth: compact ? .infinity : metrics.heroTextWidth, alignment: compact ? .center : .leading)
    }

    private func play(_ item: MusicHomeModel.Featured, shuffled: Bool) {
        if let songs = item.songs {
            library.music.play(songs, startingAt: shuffled ? nil : 0, shuffled: shuffled)
        } else {
            Task { await library.music.play(item.album, shuffled: shuffled) }
        }
    }
}

/// The album's backdrop (on Plex usually its artist's picture), fading into the page like a
/// movie's. Without one, a blur of the cover over the album's colours: a cover is never stretched
/// sharp across the screen.
private struct MusicBackdrop: View {
    let album: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        if album.backdrop != nil {
            BackdropView(url: library.imageURL(album.backdrop, serverID: album.id.serverID,
                                               width: metrics.pixels(1920), height: metrics.pixels(1080)),
                         ambient: album.ambientColors?.swiftUIColors, leadingFade: metrics.layout != .compact)
        } else {
            BackdropView(url: nil, ambient: album.ambientColors?.swiftUIColors, leadingFade: metrics.layout != .compact)
                .background {
                    RemoteImage(url: library.music.artworkURL(for: album, size: 600), maxPixelSize: 600) { Color.clear }
                        .blur(radius: 80)
                        .scaleEffect(1.3)
                        .opacity(0.7)
                }
                .clipped()
        }
    }
}

// MARK: Rows

private struct MusicHomeRow: View {
    let row: MusicHomeModel.Row
    @Environment(\.metrics) private var metrics

    var body: some View {
        switch row.content {
        case let .songs(songs, ranked):
            SongShelf(title: row.title, subtitle: row.subtitle, songs: songs, ranked: ranked)
        case let .albums(albums):
            Shelf(row.title, data: albums, cardWidth: metrics.posterWidth * 1.25) { album in
                PosterLink(item: album)
            }
        case let .artists(artists):
            Shelf(row.title, data: artists, cardWidth: nil) { artist in
                ArtistLink(artist: artist)
            }
        case let .mixes(mixes):
            Shelf(row.title, data: mixes, cardWidth: metrics.posterWidth * 1.25) { mix in
                MixTile(mix: mix)
            }
        }
    }
}

/// Songs four to a column, the columns scrolling sideways (a row of single songs would waste the
/// screen; a list would push everything else down).
private struct SongShelf: View {
    let title: String
    let subtitle: String?
    let songs: [MediaItem]
    let ranked: Bool
    @Environment(\.metrics) private var metrics

    private static let perColumn = 4

    var body: some View {
        let columns = stride(from: 0, to: songs.count, by: Self.perColumn).map { start in
            Array(start..<min(start + Self.perColumn, songs.count))
        }
        VStack(alignment: .leading, spacing: metrics.rowTitleSize * 0.55) {
            VStack(alignment: .leading, spacing: 2) {
                SectionTitle(title)
                if let subtitle {
                    Text(subtitle).textRole(.caption).foregroundStyle(Palette.textTertiary)
                }
            }
            .padding(.horizontal, metrics.screenMargin)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: metrics.cardSpacing) {
                    ForEach(columns, id: \.first) { column in
                        VStack(spacing: 2) {
                            ForEach(column, id: \.self) { index in
                                SongRow(song: songs[index], rank: ranked ? index + 1 : nil) { music in
                                    music.play(songs, startingAt: index)
                                }
                            }
                        }
                        .frame(width: columnWidth, alignment: .top)
                    }
                }
                .padding(.horizontal, metrics.screenMargin - rowInset)
                .padding(.vertical, metrics.layout == .tv ? 16 : 4)
            }
            .scrollClipDisabled()
            .focusGroup()
        }
    }

    /// The row highlight reaches a little past the text, so the first column's artwork lines up
    /// with the screen margin.
    private var rowInset: CGFloat { metrics.layout == .tv ? 20 : 12 }

    private var columnWidth: CGFloat {
        switch metrics.layout {
        case .tv: 640
        case .regular: 380
        case .compact: 320
        }
    }
}

/// A song on Music's shelves: cover (and rank), title, artist, length. See `SongListRow`.
struct SongRow: View {
    let song: MediaItem
    var rank: Int?
    var showsAlbum = false
    let play: (MusicPlayer) -> Void

    var body: some View {
        SongListRow(song: song, leading: rank.map { .rankedCover($0) } ?? .cover,
                    showsAlbumInLine: showsAlbum, play: play)
    }
}

/// A mix: up to four of its album covers in a square, its name on them; choosing it plays the
/// mix shuffled.
private struct MixTile: View {
    let mix: MusicHomeModel.Mix
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        Button(action: play) {
            VStack(alignment: .leading, spacing: metrics.captionSize * 0.5) {
                cover
                    .overlay(alignment: .bottomLeading) {
                        Text(mix.title)
                            .font(.system(size: metrics.headlineSize, weight: .heavy))
                            .foregroundStyle(Palette.text)
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                            .padding(metrics.cardRadius * 1.2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background {
                                LinearGradient(colors: [.clear, Palette.scrim], startPoint: .top, endPoint: .bottom)
                            }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius))
                    .cardFocusTarget()
                Text(mix.subtitle)
                    .font(.system(size: metrics.captionSize))
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(2)
            }
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(TileButtonStyle())
        .accessibilityHint("Plays the mix shuffled")
    }

    @ViewBuilder
    private var cover: some View {
        let urls = mix.covers.map { library.music.artworkURL(for: $0, size: metrics.pixels(320)) }
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if urls.count >= 4 {
                    Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                        GridRow { image(urls[0]); image(urls[1]) }
                        GridRow { image(urls[2]); image(urls[3]) }
                    }
                } else {
                    image(urls.first ?? nil)
                }
            }
            .clipped()
    }

    private func image(_ url: URL?) -> some View {
        RemoteImage(url: url, maxPixelSize: metrics.pixels(320), systemImage: "music.note")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
    }

    private func play() {
        let model = library.musicHome
        let music: MusicPlayer = library.music
        Task {
            do {
                let songs = try await model.songs(of: mix)
                guard !songs.isEmpty else {
                    return library.showAlert(AlertContent(title: "Nothing to Play", message: "This mix has no songs right now.", code: "MU-EMPTY"))
                }
                music.play(songs, startingAt: nil, shuffled: true)
            } catch {
                ErrorReporter.shared.record(error, context: "MusicHome.playMix", shown: true)
                library.showAlert(.forError(error)) { play() }
            }
        }
    }
}

/// An artist's round picture and name, opening their page (the shape cast members have).
private struct ArtistLink: View {
    let artist: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        RouteLink(.item(artist.id)) {
            PersonCard(name: artist.title, role: nil,
                       imageURL: library.imageURL(artist.primaryImage, serverID: artist.id.serverID,
                                                  width: metrics.pixels(320), height: metrics.pixels(320)))
        }
        .buttonStyle(TileButtonStyle())
        .contextMenu {
            Button { Task { await library.music.play(artist) } } label: { Label("Play", systemImage: "play.fill") }
            Button { Task { await library.music.play(artist, shuffled: true) } } label: { Label("Shuffle", systemImage: "shuffle") }
            QueueMenuItems(item: artist)
        }
    }
}

// MARK: Songs page

/// Every song, a page at a time as it scrolls (the grid's sort and filter menu applies), as rows of
/// the Songs page's system list. Choosing one plays the songs listed from there.
struct SongList: View {
    let model: BrowseModel
    @Environment(\.metrics) private var metrics

    var body: some View {
        if !model.hasLoaded {
            LoadingView().frame(maxWidth: .infinity, minHeight: 360).plainListRow(inset: 0)
        } else if model.items.isEmpty {
            StatusPanel(systemImage: "music.note", title: model.options.isFiltered ? "No Matches" : "Nothing Here Yet",
                        message: model.options.isFiltered ? "No songs match these filters."
                            : "Songs appear here once the library has synced.")
                .frame(minHeight: 360)
                .plainListRow(inset: 0)
        } else {
            let songs = model.items
            let inset = metrics.screenMargin - (metrics.layout == .tv ? 20 : 12)
            // The page's full width, like a table: Title and Album columns share what's left after
            // the cover and the time (iPhone puts the album under the title instead).
            if metrics.layout != .compact {
                SongListHeader(coverSize: metrics.layout == .tv ? 64 : 40)
                    .padding(.bottom, 4)
                    .plainListRow(inset: inset)
            }
            // Numbered without copying the list (it can be thousands long).
            ForEach(Indexed(songs), id: \.element.id) { row in
                SongListRow(song: row.element, showsAlbumColumn: true, striped: row.index.isMultiple(of: 2)) { music in
                    music.play(songs, startingAt: row.index)
                }
                .plainListRow(inset: inset)
                .task { await model.itemAppeared(at: row.index) }
            }
        }
    }
}
