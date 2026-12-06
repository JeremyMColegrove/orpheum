import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// Every title's page (movies, shows, seasons, episodes, music): backdrop, logo, metadata,
/// ratings, version badges, actions. Movies and episodes stack Cast, Extras and Reviews below;
/// shows put their seasons, Extras and Cast & crew in the shared pill tabs (owner, 2026-11-28; 2026-12-02).
struct DetailScreen: View {
    @State var model: ItemDetailModel
    /// The spinner waits a moment: the cached title usually arrives first, and a flash of it reads as a stutter.
    @State private var showsSpinner = false
    /// An artist: focus starts on Play, not the first album (as on an album's page).
    @FocusState private var playFocused: Bool
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let item, item.type == .album {
                    // An album is rows of songs: one system list, like a playlist's page.
                    AlbumList(model: model, item: item, topSafeInset: geometry.safeAreaInsets.top)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: metrics.rowSpacing) {
                            if let item {
                                DetailHeader(model: model, item: item, height: headerHeight(geometry.size),
                                             playFocus: $playFocused)
                                sections(for: item)
                            } else {
                                Color.clear.frame(height: headerHeight(geometry.size))
                            }
                        }
                        .padding(.bottom, metrics.screenMarginVertical * 2)
                    }
                    .scrollIndicators(.hidden)
                    .defaultFocus($playFocused, true)
                }
            }
            .reportsScrollOffset()
            .ignoresSafeArea(edges: .top)
        }
        .overlay {
            if item == nil {
                if let error = model.loadError, !model.isLoading {
                    StatusPanel(systemImage: "exclamationmark.triangle", title: error.title, message: error.displayMessage) {
                        Button("Try Again") { Task { await model.load() } }
                            .actionButton(.primary, fillsWidth: true)
                    }
                } else if showsSpinner {
                    LoadingView()
                        .transition(.opacity)
                }
            }
        }
        .background(Palette.background)
        .systemBackButton()
        .task { await model.load() }
        // Once the artist (and so its Play button) is there: set outright as well, since the
        // header can arrive after the page.
        .onChange(of: item?.id, initial: true) {
            if item?.type == .artist { Task { playFocused = true } }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(400))
            withAnimation(.easeIn(duration: 0.2)) { showsSpinner = true }
        }
        .task(id: library.revision) { if model.item != nil { await model.refreshFromServer() } }
    }

    private var item: MediaItem? { model.detail?.item ?? model.item }

    private func headerHeight(_ size: CGSize) -> CGFloat {
        switch metrics.layout {
        case .tv: size.height * 0.68
        case .regular: max(420, min(size.height * 0.62, 620))
        case .compact: size.width * 9 / 16
        }
    }

    @ViewBuilder
    private func sections(for item: MediaItem) -> some View {
        switch item.type {
        case .show:
            ShowTabs(model: model, item: item)
        case .season:
            EpisodeList(model: model, episodes: model.episodes)
            CreditsSections(item: item, cast: model.cast)
        case .artist:
            MusicChildren(items: model.children)
        default:
            StackedSections(model: model, item: item)
        }
    }
}

// MARK: Header

private struct DetailHeader: View {
    let model: ItemDetailModel
    let item: MediaItem
    let height: CGFloat
    /// Focus to start on Play (an artist).
    let playFocus: FocusState<Bool>.Binding
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    @Environment(\.pageTopInset) private var pageTopInset

    var body: some View {
        if metrics.layout == .compact {
            // Narrow: the picture as a banner across the top (the back button floats on it), the
            // details below on the page's background, where they stay readable.
            VStack(alignment: .leading, spacing: 0) {
                BackdropView(url: model.imageURL(backdrop, width: metrics.pixels(1280), height: metrics.pixels(720)),
                             ambient: item.ambientColors?.swiftUIColors, leadingFade: false)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                info
                    .padding(.top, -metrics.rowSpacing)
            }
        } else {
            ZStack(alignment: .bottomLeading) {
                BackdropView(url: model.imageURL(backdrop, width: metrics.pixels(1920), height: metrics.pixels(1080)),
                             ambient: item.ambientColors?.swiftUIColors)
                info
                    // A tall header never runs up under the back button.
                    .padding(.top, pageTopInset)
            }
            .frame(minHeight: height)
        }
    }

    private var info: some View {
            VStack(alignment: .leading, spacing: metrics.bodySize * 0.65) {
                // What the page is, as an album's says ALBUM: opened from Home, it's never taken
                // for a part of Home.
                if item.type == .artist {
                    Text("ARTIST")
                        .font(.system(size: metrics.captionSize, weight: .bold))
                        .tracking(1.2)
                        .foregroundStyle(Palette.textTertiary)
                }
                if let parent = parentLine {
                    Text(parent).textRole(.headline).foregroundStyle(Palette.textSecondary)
                }
                TitleLogo(title: item.title, logoURL: logoURL,
                          maxHeight: metrics.layout == .tv ? 180 : metrics.layout == .regular ? 120 : 80,
                          role: item.type == .episode ? .title : .display)
                    .frame(maxWidth: metrics.heroTextWidth * 0.85, alignment: .leading)
                MetadataLine(ItemText.metadataLine(item) + [ItemText.genres(item)].compactMap(\.self), badges: badges)
                let ratings = ItemText.ratings(item)
                if !ratings.isEmpty {
                    // As many as fit on one line (narrow windows drop the last ones).
                    ViewThatFits(in: .horizontal) {
                        ForEach((1...ratings.count).reversed(), id: \.self) { count in
                            HStack(spacing: metrics.bodySize) {
                                ForEach(ratings.prefix(count), id: \.self) { rating in
                                    RatingChip(label: rating.label, value: rating.value, isPositive: rating.isPositive,
                                               accessibilityLabel: rating.accessibilityLabel)
                                }
                            }
                        }
                    }
                }
                if let summary = item.summary, !summary.isEmpty {
                    SummaryText(text: summary, tagline: item.tagline)
                        .frame(maxWidth: metrics.heroTextWidth, alignment: .leading)
                }
                Group {
                    if item.type == .album || item.type == .artist {
                        MusicActions(item: item, playFocus: playFocus)
                    } else {
                        DetailActions(model: model, item: item)
                    }
                }
                .padding(.top, metrics.bodySize * 0.3)
                if let error = model.loadError {
                    Label(error.message, systemImage: "wifi.exclamationmark")
                        .textRole(.caption)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            .padding(.horizontal, metrics.screenMargin)
            .padding(.bottom, metrics.bodySize * 0.5)
    }

    /// A landscape picture only: the backdrop, or an episode's still. A poster is never stretched
    /// across the header (the ambient colours show instead).
    private var backdrop: ImageRef? {
        item.backdrop ?? (item.type == .episode ? item.primaryImage : nil)
    }

    private var logoURL: URL? {
        // Episodes show their own title, not the show's logo.
        item.type == .episode ? nil : model.imageURL(item.logo, width: metrics.pixels(800), height: metrics.pixels(300))
    }

    private var parentLine: String? {
        switch item.type {
        case .episode: item.grandparentTitle
        case .season: item.parentTitle
        default: nil
        }
    }

    private var badges: [String] {
        guard let version = model.selectedSource?.version ?? item.media.first else { return [] }
        return ItemText.badges(version).filter { $0 != "1080p" && $0 != "720p" && $0 != "SD" }
    }
}

/// The summary, three lines; the rest on request (Mac and iPhone) or in full on TV (where there's room).
/// "More"/"Less" is a real button, so the keyboard, VoiceOver and Voice Control can open it too;
/// it shows only when the text doesn't fit. Clicking the text still toggles it. Also a playlist's
/// description.
struct SummaryText: View {
    let text: String
    var tagline: String?
    /// Lines shown before More (default: 4, or 3 on TV).
    var lines: Int?
    @State private var expanded = false
    /// The text's height in full and as clipped: different means there's more to show.
    @State private var fullHeight: CGFloat = 0
    @State private var clippedHeight: CGFloat = 0
    @Environment(\.metrics) private var metrics

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let tagline, !tagline.isEmpty, metrics.layout != .compact {
                Text(tagline).textRole(.body).italic().foregroundStyle(Palette.textSecondary)
            }
            Text(text)
                .textRole(.body)
                .foregroundStyle(Palette.textBody)
                .lineLimit(expanded ? nil : lineLimit)
                .fixedSize(horizontal: false, vertical: true)
                #if !os(tvOS)
                .textSelection(.enabled)
                .onTapGesture { if truncates { expanded.toggle() } }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if !expanded { clippedHeight = $0 } }
                .background(alignment: .topLeading) {
                    // The same text unclipped, unseen: how tall it would be in full.
                    Text(text).textRole(.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                        .accessibilityHidden(true)
                }
                #endif
            #if !os(tvOS)
            if truncates {
                Button(expanded ? "Less" : "More") { expanded.toggle() }
                    .buttonStyle(.plain)
                    .font(.system(size: metrics.bodySize, weight: .semibold))
                    .foregroundStyle(Palette.text)
                    .accessibilityLabel(expanded ? "Show less summary" : "Show full summary")
            }
            #endif
        }
    }

    private var lineLimit: Int { lines ?? (metrics.layout == .tv ? 3 : 4) }
    private var truncates: Bool { expanded || fullHeight > clippedHeight + 1 }
}

private struct DetailActions: View {
    let model: ItemDetailModel
    let item: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        let compact = metrics.layout == .compact
        VStack(alignment: .leading, spacing: metrics.cardSpacing * 0.6) {
            if let target = model.playTarget {
                Button { model.play() } label: { Label(model.playButtonTitle, systemImage: "play.fill") }
                    .actionButton(.primary, fillsWidth: compact)
                    .defaultAction()
                    .frame(maxWidth: compact ? .infinity : nil)
                    .overlay(alignment: .bottom) {
                        if compact, let progress = ItemText.progress(target) {
                            WatchProgressBar(progress).offset(y: 10)
                        }
                    }
                    .modifier(PrimaryRowLayout(compact: compact, secondary: { secondaryButtons(target: target) }))
            } else {
                HStack(spacing: metrics.cardSpacing * 0.5) { secondaryButtons(target: nil) }
            }
        }
        .focusGroup()
    }

    @ViewBuilder
    private func secondaryButtons(target: MediaItem?) -> some View {
        if let target, (target.resumePosition ?? 0) > 0, !target.isWatched {
            Button { model.play(fromStart: true) } label: { Label("From the Start", systemImage: "backward.end.fill") }
                .actionButton(.secondary)
        }
        if let trailer = model.trailer {
            Button { library.play(PlayRequest(extra: trailer)) } label: { Label("Trailer", systemImage: "film") }
                .actionButton(.secondary)
        }
        if [.movie, .episode, .show, .season].contains(item.type) {
            let watched = ItemText.isWatched(item)
            Button { Task { await model.setWatched(!watched) } } label: {
                Label(watched ? "Unwatched" : "Watched", systemImage: watched ? "eye.slash" : "checkmark")
            }
            .actionButton(.secondary)
            .help(watched ? "Mark as unwatched" : "Mark as watched")
        }
        if model.sources.count > 1 {
            VersionMenu(model: model)
        }
    }
}

/// Play on its own row on iPhone with the others under it; one row elsewhere.
private struct PrimaryRowLayout<Secondary: View>: ViewModifier {
    let compact: Bool
    @ViewBuilder let secondary: () -> Secondary
    @Environment(\.metrics) private var metrics

    func body(content: Content) -> some View {
        if compact {
            VStack(alignment: .leading, spacing: metrics.cardSpacing) {
                content
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: metrics.cardSpacing * 0.6) { secondary() }
                }
                .padding(.top, 6)
            }
        } else {
            HStack(spacing: metrics.cardSpacing * 0.5) {
                content
                secondary()
            }
        }
    }
}

private struct VersionMenu: View {
    let model: ItemDetailModel

    var body: some View {
        GlassMenu {
            Picker("Version", selection: Binding(get: { model.selectedSource?.id ?? "" }, set: { model.selectedSourceID = $0 })) {
                ForEach(model.sources) { source in
                    Text(model.sources.contains { $0.serverName != source.serverName } ? "\(source.title) — \(source.serverName)" : source.title)
                        .tag(source.id)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(shortTitle, systemImage: "square.stack")
        }
        .help("Version")
    }

    private var shortTitle: String {
        guard let source = model.selectedSource else { return "Version" }
        return ItemText.badges(source.version).prefix(2).joined(separator: " · ")
    }
}

// MARK: Movies and episodes

private struct StackedSections: View {
    let model: ItemDetailModel
    let item: MediaItem
    @Environment(\.metrics) private var metrics

    var body: some View {
        if item.type == .episode, !model.episodes.isEmpty {
            EpisodeList(model: model, episodes: model.episodes, title: "More Episodes")
        }
        CreditsSections(item: item, cast: model.cast)
        if !model.extras.isEmpty {
            ExtrasShelf(extras: model.extras)
        }
        if !model.reviews.isEmpty {
            ReviewsShelf(reviews: model.reviews)
        }
    }
}

// MARK: Shows

private struct ShowTabs: View {
    @Bindable var model: ItemDetailModel
    let item: MediaItem
    @State private var tab: ShowTab?
    @Environment(\.metrics) private var metrics

    enum ShowTab: Hashable {
        case season(ItemID)
        case extras
        case cast
    }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.rowSpacing * 0.6) {
            // The shared pill tabs (as Search's scopes), scrolling when a long show has many seasons.
            ScrollView(.horizontal, showsIndicators: false) {
                PillTabBar(tabs.map { PillTabBar.Item($0.tab, title: $0.title) },
                           selection: Binding(get: { current }, set: { select($0) }))
                    .padding(.horizontal, metrics.screenMargin)
                    .padding(.vertical, metrics.layout == .tv ? 12 : 4)
            }
            .scrollClipDisabled()
            switch current {
            case .season:
                EpisodeList(model: model, episodes: model.episodes, title: nil)
            case .extras:
                if model.extras.isEmpty {
                    Text("No extras for this show.").textRole(.body).foregroundStyle(Palette.textTertiary)
                        .padding(.horizontal, metrics.screenMargin)
                } else {
                    ExtrasShelf(extras: model.extras, title: nil)
                }
            case .cast:
                CreditsSections(item: item, cast: model.cast)
            }
        }
    }

    private var tabs: [(tab: ShowTab, title: String)] {
        var tabs: [(tab: ShowTab, title: String)] = model.seasons.map { (.season($0.id), $0.title) }
        if !model.extras.isEmpty { tabs.append((.extras, "Extras")) }
        if !model.cast.isEmpty || !item.directors.isEmpty || !item.writers.isEmpty { tabs.append((.cast, "Cast & Crew")) }
        return tabs
    }

    /// Extras or Cast when picked; otherwise the selected season (the model picks the next one to watch).
    private var current: ShowTab {
        switch tab {
        case .extras: .extras
        case .cast: .cast
        default: model.selectedSeason.map { .season($0) } ?? tabs.first?.tab ?? .cast
        }
    }

    private func select(_ tab: ShowTab) {
        self.tab = tab
        if case let .season(id) = tab { model.selectedSeason = id }
    }
}

/// A season's episodes: a row of stills on TV and Mac, a list on iPhone.
private struct EpisodeList: View {
    let model: ItemDetailModel
    let episodes: [MediaItem]
    var title: String? = nil
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        // The server couldn't be asked: say so (saved episodes, if any, still show below).
        if let error = model.episodesError {
            InlineErrorRow(episodes.isEmpty ? "Couldn't load the episodes. \(error.message)" : "Couldn't refresh the episodes.") {
                Task { await model.reloadEpisodes() }
            }
            .padding(.horizontal, metrics.screenMargin)
        }
        if metrics.layout == .compact {
            VStack(alignment: .leading, spacing: 14) {
                if let title { SectionTitle(title) }
                ForEach(episodes) { episode in
                    EpisodeRow(model: model, episode: episode)
                }
            }
            .padding(.horizontal, metrics.screenMargin)
        } else {
            Shelf(title, data: episodes, cardWidth: metrics.landscapeCardWidth) { episode in
                EpisodeCard(model: model, episode: episode)
            }
        }
    }
}

private struct EpisodeCard: View {
    let model: ItemDetailModel
    let episode: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    @Environment(\.openRoute) private var openRoute

    var body: some View {
        Button { model.play(episode: episode) } label: {
            LandscapeCard(title: "\(episode.index.map { "\($0). " } ?? "")\(episode.title)",
                          caption: ItemText.remaining(episode) ?? ItemText.runtime(episode.duration),
                          imageURL: library.imageURL(episode.primaryImage, serverID: episode.id.serverID, width: metrics.pixels(640), height: metrics.pixels(360)),
                          progress: episode.isWatched ? nil : ItemText.progress(episode), watched: episode.isWatched)
        }
        .buttonStyle(TileButtonStyle())
        .contextMenu { EpisodeMenu(model: model, episode: episode) }
        .accessibilityLabel("Play \(ItemText.episodeLabel(episode, includeTitle: true))")
    }
}

private struct EpisodeRow: View {
    let model: ItemDetailModel
    let episode: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        Button { model.play(episode: episode) } label: {
            HStack(alignment: .center, spacing: 12) {
                CardArtwork(imageURL: library.imageURL(episode.primaryImage, serverID: episode.id.serverID, width: metrics.pixels(320), height: metrics.pixels(180)),
                            aspectRatio: Theme.landscapeAspectRatio, maxPixelSize: 320,
                            progress: episode.isWatched ? nil : ItemText.progress(episode), watched: episode.isWatched,
                            systemImage: "tv")
                    .frame(width: 128)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(episode.index.map { "\($0). " } ?? "")\(episode.title)")
                        .font(.system(size: metrics.bodySize - 1, weight: .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(2)
                    Text(ItemText.remaining(episode) ?? ItemText.runtime(episode.duration) ?? "")
                        .textRole(.caption)
                        .foregroundStyle(Palette.textTertiary)
                    if let summary = episode.summary, !summary.isEmpty {
                        Text(summary)
                            .textRole(.caption)
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(2)
                            .padding(.top, 2)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(TileButtonStyle())
        .contextMenu { EpisodeMenu(model: model, episode: episode) }
    }
}

private struct EpisodeMenu: View {
    let model: ItemDetailModel
    let episode: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.openRoute) private var openRoute

    var body: some View {
        Button { openRoute(.item(episode.id)) } label: { Label("Go to Episode", systemImage: "info.circle") }
        Button { library.play(PlayRequest(item: episode.id, startAt: 0)) } label: { Label("Play from Beginning", systemImage: "backward.end") }
        Button { Task { await model.setWatched(episode, watched: !episode.isWatched) } } label: {
            Label(episode.isWatched ? "Mark Unwatched" : "Mark Watched", systemImage: episode.isWatched ? "eye.slash" : "checkmark")
        }
    }
}

// MARK: Credits, extras, reviews

private struct CreditsSections: View {
    let item: MediaItem
    let cast: [Person]
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    @Environment(\.openRoute) private var openRoute

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.rowSpacing * 0.5) {
            if !cast.isEmpty {
                Shelf("Cast", data: Array(cast.prefix(40).enumerated()), id: \.offset, cardWidth: nil) { entry in
                    Button { openRoute(.person(entry.element.name)) } label: {
                        PersonCard(name: entry.element.name, role: entry.element.role,
                                   imageURL: library.imageURL(entry.element.image, serverID: item.id.serverID,
                                                              width: Int(metrics.castImageSize * 2), height: Int(metrics.castImageSize * 2)))
                    }
                    .buttonStyle(TileButtonStyle())
                }
            }
            if !item.directors.isEmpty || !item.writers.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if !item.directors.isEmpty { PeopleLine(label: "Directed by", names: item.directors) }
                    if !item.writers.isEmpty { PeopleLine(label: "Written by", names: item.writers) }
                }
                .padding(.horizontal, metrics.screenMargin)
            }
        }
    }
}

private struct PeopleLine: View {
    let label: String
    let names: [String]
    @Environment(\.metrics) private var metrics
    @Environment(\.openRoute) private var openRoute

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).foregroundStyle(Palette.textTertiary)
            ForEach(names.prefix(4), id: \.self) { name in
                Button(name) { openRoute(.person(name)) }
                    .buttonStyle(TextLinkStyle())
            }
        }
        .textRole(.caption)
    }
}

/// A name that reads as text and highlights when focused.
private struct TextLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TextLinkBody(configuration: configuration)
    }

    private struct TextLinkBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var isFocused

        var body: some View {
            configuration.label
                .foregroundStyle(isFocused ? Palette.onPrimary : Palette.text)
                .padding(.horizontal, isFocused ? 8 : 0)
                .background(isFocused ? Palette.primaryFill : .clear, in: Capsule())
                .opacity(configuration.isPressed ? 0.6 : 1)
        }
    }
}

private struct ExtrasShelf: View {
    let extras: [MediaItem]
    var title: String? = "Trailers & Extras"
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        Shelf(title, data: extras, cardWidth: metrics.landscapeCardWidth * 0.9) { extra in
            Button { library.play(PlayRequest(extra: extra)) } label: {
                LandscapeCard(title: extra.title, caption: [ItemText.extraKind(extra.extraKind), ItemText.runtime(extra.duration)]
                                .compactMap(\.self).joined(separator: " · "),
                              imageURL: library.imageURL(extra.primaryImage, serverID: extra.id.serverID, width: metrics.pixels(640), height: metrics.pixels(360)))
            }
            .buttonStyle(TileButtonStyle())
        }
    }
}

/// Critics' cards; choosing one shows the whole review in a sheet (Apple TV can't open web pages).
private struct ReviewsShelf: View {
    let reviews: [Review]
    @State private var reading: Int?
    @Environment(\.metrics) private var metrics

    var body: some View {
        Shelf("Critics", data: Array(reviews.prefix(20).enumerated()), id: \.offset, cardWidth: metrics.landscapeCardWidth * 1.25) { entry in
            ReviewCard(review: entry.element) { reading = entry.offset }
        }
        .sheet(isPresented: Binding(get: { reading != nil }, set: { if !$0 { reading = nil } })) {
            if let reading, reviews.indices.contains(reading) {
                ReviewSheet(review: reviews[reading])
                    .adaptiveMetrics()
                    .preferredColorScheme(.dark)
            }
        }
    }
}

private struct ReviewVerdict: View {
    let review: Review
    let size: CGFloat

    var body: some View {
        HStack(spacing: size * 0.5) {
            if let positive = review.isPositive {
                Image(systemName: positive ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                    .foregroundStyle(positive ? Palette.accent : Palette.textTertiary)
                    .accessibilityLabel(positive ? "Fresh" : "Rotten")
            }
            Text(review.author ?? "Critic").font(.system(size: size, weight: .semibold)).lineLimit(1)
        }
    }
}

/// One review in full: the critic, the verdict, the text and the publication. Where the system
/// can open web pages (not Apple TV), also a link to the original.
private struct ReviewSheet: View {
    let review: Review
    @Environment(\.metrics) private var metrics
    @Environment(\.dismiss) private var dismiss
    #if !os(tvOS)
    @Environment(\.openURL) private var openURL
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: metrics.rowSpacing * 0.4) {
                ReviewVerdict(review: review, size: metrics.headlineSize)
                if let source = review.source {
                    Text(source).textRole(.caption).foregroundStyle(Palette.textTertiary)
                }
                Text(review.text)
                    .textRole(.body)
                    .foregroundStyle(Palette.textBody)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: metrics.cardSpacing * 0.5) {
                    #if !os(tvOS)
                    if let link = review.link {
                        Button { openURL(link) } label: { Label("Read Full Review", systemImage: "safari") }
                            .actionButton(.secondary)
                    }
                    #endif
                    Button("Done") { dismiss() }
                        .actionButton(.secondary)
                }
                .padding(.top, metrics.rowSpacing * 0.3)
            }
            .padding(metrics.screenMargin)
            .frame(maxWidth: metrics.layout == .tv ? 1100 : 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Palette.background)
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 280)
        #endif
    }
}

private struct ReviewCard: View {
    let review: Review
    let open: () -> Void
    @Environment(\.metrics) private var metrics

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: metrics.captionSize * 0.6) {
                ReviewVerdict(review: review, size: metrics.captionSize + 1)
                Text(review.text)
                    .textRole(.caption)
                    .foregroundStyle(Palette.textBody)
                    .lineLimit(metrics.layout == .tv ? 5 : 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 0)
                if let source = review.source {
                    Text(source).textRole(.caption).foregroundStyle(Palette.textTertiary).lineLimit(1)
                }
            }
            .padding(metrics.captionSize)
            .frame(height: metrics.landscapeCardWidth * 0.62, alignment: .topLeading)
            .background(Palette.surface)
            .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius))
            .cardFocusTarget()
        }
        .buttonStyle(TileButtonStyle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: Music

/// An artist's albums.
private struct MusicChildren: View {
    let items: [MediaItem]
    @Environment(\.metrics) private var metrics

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: metrics.posterWidth), spacing: metrics.cardSpacing)], spacing: metrics.cardSpacing) {
            ForEach(items) { album in PosterLink(item: album) }
        }
        .padding(.horizontal, metrics.screenMargin)
    }
}
