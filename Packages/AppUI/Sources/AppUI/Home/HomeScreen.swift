import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// Home: a full-bleed hero cycling through a few new titles, then Continue Watching (in progress and
/// next episodes), Recently Added and the planned rows (`HomeRowPlanner`). Continue Watching tiles
/// play straight away; posters and album covers open their page.
///
/// The rows live on `LibraryModel.home`, which loads them while the launch logo shows and on every
/// cache change, so Home appears with its content (and keeps it across tabs). Until the first read
/// finishes, placeholders of the same size hold the hero and rows in place.
struct HomeScreen: View {
    let library: LibraryModel
    @Environment(\.metrics) private var metrics
    @Environment(\.pageTopInset) private var pageTopInset

    private var model: HomeModel { library.home }

    var body: some View {
        GeometryReader { geometry in
            let heroHeight = max(320, geometry.size.height * metrics.heroHeightFraction)
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: metrics.rowSpacing) {
                    if !model.hasLoaded {
                        HomeSkeleton(heroHeight: metrics.layout == .compact ? heroHeight
                                     : pageTopInset + metrics.pageHeaderTop + (metrics.isTV ? 440 : 280))
                    } else if !model.featured.isEmpty {
                        HeroCarousel(items: model.featured, height: heroHeight)
                    } else {
                        // No hero: the rows start below the top bar.
                        Color.clear.frame(height: max(metrics.isTV ? 140 : 80, pageTopInset + 12))
                    }
                    ForEach(model.rows) { row in
                        HomeRow(row: row)
                            // Planned rows are read a page at a time, as the end comes into view.
                            .onAppear {
                                if row.id == model.rows.last?.id, model.hasMoreRows {
                                    Task { await model.loadMoreRows() }
                                }
                            }
                    }
                    if model.hasLoaded && model.rows.isEmpty {
                        if let error = model.loadError {
                            ErrorPanel(error) { Task { await model.reload() } }
                                .frame(height: 360)
                        } else {
                            StatusPanel(systemImage: "sparkles.tv", title: "Nothing Here Yet",
                                        message: "Titles appear here once your libraries have synced.")
                                .frame(height: 360)
                        }
                    }
                }
                .padding(.bottom, metrics.screenMarginVertical * 2)
            }
            .scrollIndicators(.hidden)
            .reportsScrollOffset()
            .ignoresSafeArea(edges: .top)
            #if os(tvOS)
            // The scroll view would otherwise inset its content by the TV's side margins again.
            .contentMargins(.horizontal, 0, for: .scrollContent)
            .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
            #endif
        }
    }
}

/// Home before its first read: the hero's space and two rows of placeholders.
private struct HomeSkeleton: View {
    let heroHeight: CGFloat
    @Environment(\.metrics) private var metrics

    var body: some View {
        BackdropView(url: nil, ambient: nil, leadingFade: metrics.layout != .compact)
            .frame(height: heroHeight)
            .frame(maxWidth: .infinity)
        ShelfSkeleton(cardWidth: metrics.landscapeCardWidth, aspectRatio: Theme.landscapeAspectRatio)
        ShelfSkeleton(cardWidth: metrics.posterWidth, aspectRatio: Theme.posterAspectRatio)
    }
}

/// One featured title at a time, crossfading every few seconds (paused while its buttons have focus).
/// With Reduce Motion or VoiceOver on it never moves by itself (App Store "Reduced Motion": no
/// auto-advancing carousels; VoiceOver: the title mustn't change while it's being read). The dots
/// (Mac, iPhone) and the hero's Next/Previous accessibility actions page by hand.
private struct HeroCarousel: View {
    let items: [MediaItem]
    let height: CGFloat
    @State private var index = 0
    @FocusState private var focusedButton: HeroButton?
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    @Environment(\.openRoute) private var openRoute
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.pageTopInset) private var pageTopInset
    /// The tallest featured title's details so far (wide layouts): the hero keeps that height, so
    /// the rows under it never move as it pages; a shorter title's sit at the bottom.
    @State private var tallest: CGFloat = 0

    enum HeroButton: Hashable { case play, info }

    var body: some View {
        let item = items[min(index, items.count - 1)]
        ZStack(alignment: .bottomLeading) {
            BackdropView(url: library.imageURL(item.backdrop, serverID: item.id.serverID, width: metrics.pixels(1920), height: metrics.pixels(1080)),
                         ambient: item.ambientColors?.swiftUIColors, leadingFade: metrics.layout != .compact)
                .id(item.id)
                .transition(.opacity)
            VStack(alignment: .leading, spacing: metrics.bodySize * 0.7) {
                TitleLogo(title: item.title,
                          logoURL: library.imageURL(item.logo, serverID: item.id.serverID, width: metrics.pixels(800), height: metrics.pixels(300)),
                          maxHeight: metrics.isTV ? 200 : metrics.layout == .regular ? 120 : 90)
                    .frame(maxWidth: metrics.layout == .compact ? 300 : metrics.heroTextWidth * 0.8, alignment: .leading)
                MetadataLine(ItemText.metadataLine(item) + [ItemText.genres(item)].compactMap(\.self),
                             badges: ItemText.titleBadges(item))
                if metrics.layout != .compact, let summary = item.summary, !summary.isEmpty {
                    Text(summary)
                        .textRole(.body)
                        .foregroundStyle(Palette.textBody)
                        .lineLimit(3)
                        .frame(maxWidth: metrics.heroTextWidth, alignment: .leading)
                }
                HStack(spacing: metrics.cardSpacing * 0.5) {
                    Button { library.playTitle(item) } label: { Label("Play", systemImage: "play.fill") }
                        .actionButton(.primary, fillsWidth: metrics.layout == .compact)
                        .focused($focusedButton, equals: .play)
                        .disabled(!library.canPlay(item))
                    Button { openRoute(.item(item.id)) } label: { Label("More Info", systemImage: "info.circle") }
                        .actionButton(.secondary, fillsWidth: metrics.layout == .compact)
                        .focused($focusedButton, equals: .info)
                }
                .padding(.top, metrics.bodySize * 0.3)
                .focusGroup()
                if items.count > 1 {
                    PageDots(count: items.count, index: $index)
                }
            }
            .padding(.horizontal, metrics.screenMargin)
            .padding(.bottom, metrics.rowSpacing * 0.5)
            // Measured at their own height, not the space offered: `tallest` sets the hero's
            // minHeight, so a measurement that follows the offer (a resizable logo, title text
            // that scales to fit) feeds back into itself and re-lays out Home forever (a freeze).
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { height in
                // Write only when it grows: every write is a new transaction and layout pass.
                if height > tallest + 0.5 { tallest = height }
            }
            // Wide: a fixed distance below the top bar, as on album and playlist pages, not a share
            // of the screen. iPhone: never under the top bar; the hero is a
            // share of the screen.
            .padding(.top, pageTopInset + (metrics.layout == .compact ? 0 : metrics.pageHeaderTop))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: metrics.layout == .compact ? height : pageTopInset + metrics.pageHeaderTop + tallest)
        .frame(maxWidth: .infinity)
        .clipped()
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : Motion.heroCrossfade, value: index)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Featured: \(item.title)")
        .accessibilityAction(named: "Next featured title") { page(by: 1) }
        .accessibilityAction(named: "Previous featured title") { page(by: -1) }
        // Never under the player: a full-screen crossfade (and the next title's pictures loading)
        // every few seconds there takes GPU time from the video and the player's controls.
        .task(id: focusedButton == nil && library.nowPlaying == nil && autoAdvances) {
            guard items.count > 1, library.nowPlaying == nil, autoAdvances else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: Motion.heroInterval)
                guard !Task.isCancelled, focusedButton == nil, library.nowPlaying == nil, autoAdvances else { return }
                index = (index + 1) % items.count
            }
        }
        .onChange(of: items.map(\.id)) { index = 0; tallest = 0 }
        // The next title's pictures load while this one shows, so the crossfade has them.
        .task(id: index) { library.prefetchHero(items[(index + 1) % items.count], metrics: metrics) }
    }

    private var autoAdvances: Bool { !reduceMotion && !voiceOver }

    private func page(by step: Int) {
        guard items.count > 1 else { return }
        index = (index + step + items.count) % items.count
    }
}

extension LibraryModel {
    /// Loads a hero title's backdrop and logo into the memory cache (needs its server connected).
    func prefetchHero(_ item: MediaItem, metrics: Metrics) {
        BackdropView.prefetch(imageURL(item.backdrop, serverID: item.id.serverID, width: metrics.pixels(1920), height: metrics.pixels(1080)),
                              metrics: metrics)
        TitleLogo.prefetch(imageURL(item.logo, serverID: item.id.serverID, width: metrics.pixels(800), height: metrics.pixels(300)),
                           metrics: metrics)
    }
}

/// Which featured title is showing. Mac and iPhone: each dot is a button to that title (the only
/// way to page when the hero doesn't move by itself). Apple TV: drawing only, never focusable.
struct PageDots: View {
    let count: Int
    @Binding var index: Int
    @Environment(\.metrics) private var metrics

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { dot in
                #if os(tvOS)
                capsule(dot)
                #else
                Button { index = dot } label: {
                    capsule(dot)
                        .padding(.vertical, 6)   // a click target taller than the line
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Featured title \(dot + 1) of \(count)")
                .accessibilityAddTraits(dot == index ? .isSelected : [])
                #endif
            }
        }
        .padding(.top, metrics.captionSize * 0.4)
        #if os(tvOS)
        .accessibilityHidden(true)
        #endif
    }

    private func capsule(_ dot: Int) -> some View {
        Capsule()
            .fill(dot == index ? Palette.text : Palette.text.opacity(0.35))
            .frame(width: dot == index ? metrics.captionSize * 1.2 : metrics.captionSize * 0.45, height: metrics.captionSize * 0.26)
    }
}

private struct HomeRow: View {
    let row: HomeModel.Row
    @Environment(\.metrics) private var metrics

    var body: some View {
        switch row.style {
        case .landscape:
            Shelf(row.title, data: row.items, cardWidth: metrics.landscapeCardWidth) { item in
                ResumeTile(item: item)
            }
        case .poster:
            Shelf(row.title, data: row.items, cardWidth: metrics.posterWidth) { item in
                PosterLink(item: item)
            }
        case .square:
            // A little wider than a poster, so a cover's height stays near a poster row's.
            Shelf(row.title, data: row.items, cardWidth: metrics.posterWidth * 1.25) { item in
                PosterLink(item: item)
            }
        }
    }
}

/// Continue Watching: plays at once (resuming). Its page and other actions are in the
/// context menu (long press on TV and iPhone, right-click or Control-click on the Mac).
struct ResumeTile: View {
    let item: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    @Environment(\.openRoute) private var openRoute

    var body: some View {
        Button { library.play(PlayRequest(item: item.id)) } label: { card }
            .buttonStyle(TileButtonStyle())
            .playableOffline(library.canPlay(item))
            .stillPreviewMenu(width: metrics.landscapeCardWidth) {
                Button { openRoute(.item(item.id)) } label: { Label("Go to Page", systemImage: "info.circle") }
                if let show = item.grandparentID {
                    Button { openRoute(.item(show)) } label: { Label("Go to Show", systemImage: "tv") }
                }
                Button { library.play(PlayRequest(item: item.id, startAt: 0)) } label: {
                    Label("Play from Beginning", systemImage: "backward.end")
                }
            } preview: {
                card
            }
            .accessibilityHint("Plays. More actions in the context menu.")
    }

    private var card: some View {
        LandscapeCard(title: ItemText.tileTitle(item), caption: ItemText.tileCaption(item),
                      imageURL: library.imageURL(item.primaryImage ?? item.backdrop, serverID: item.id.serverID, width: metrics.pixels(640), height: metrics.pixels(360)),
                      progress: ItemText.progress(item), downloaded: library.downloadedIDs.contains(item.id))
    }
}

/// A poster that opens its title's page.
struct PosterLink: View {
    let item: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.openRoute) private var openRoute

    var body: some View {
        switch item.type {
        case .track:
            // A song plays (on its own; its album is one step away in the menu).
            Button { library.music.play([item]) } label: { ItemPoster(item: item) }
                .buttonStyle(TileButtonStyle())
                .contextMenu {
                    QueueMenuItems(item: item)
                    if let album = item.parentID {
                        Button { openRoute(.item(album)) } label: { Label("Go to Album", systemImage: "square.stack") }
                    }
                }
        case .album, .artist:
            RouteLink(.item(item.id)) { ItemPoster(item: item) }
                .buttonStyle(TileButtonStyle())
                .contextMenu {
                    Button { Task { await library.music.play(item) } } label: { Label("Play", systemImage: "play.fill") }
                    Button { Task { await library.music.play(item, shuffled: true) } } label: { Label("Shuffle", systemImage: "shuffle") }
                    QueueMenuItems(item: item)
                }
        default:
            RouteLink(.item(item.id)) { ItemPoster(item: item) }
                .buttonStyle(TileButtonStyle())
        }
    }
}

extension AmbientColors {
    /// Top-left, top-right, bottom-left, bottom-right, for `AmbientBackground`.
    var swiftUIColors: [Color] {
        [topLeft, topRight, bottomLeft, bottomRight].map { Palette.color(red: $0.red, green: $0.green, blue: $0.blue) }
    }
}
