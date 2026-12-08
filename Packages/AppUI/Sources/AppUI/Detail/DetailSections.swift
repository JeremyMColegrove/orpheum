import AppCore
import DesignSystem
import MediaCore
import SwiftUI

// MARK: Movies and episodes

struct StackedSections: View {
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

struct ShowTabs: View {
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
                    .padding(.vertical, metrics.isTV ? 12 : 4)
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
struct EpisodeList: View {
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
        Button { model.play(episode: episode) } label: { card }
            .buttonStyle(TileButtonStyle())
            .playableOffline(library.canPlay(episode))
            .stillPreviewMenu(width: metrics.landscapeCardWidth) {
                EpisodeMenu(model: model, episode: episode)
            } preview: {
                card
            }
            .accessibilityLabel("Play \(ItemText.episodeLabel(episode, includeTitle: true))")
    }

    private var card: some View {
        LandscapeCard(title: "\(episode.index.map { "\($0). " } ?? "")\(episode.title)",
                      caption: ItemText.remaining(episode) ?? ItemText.runtime(episode.duration),
                      imageURL: library.imageURL(episode.primaryImage, serverID: episode.id.serverID, width: metrics.pixels(640), height: metrics.pixels(360)),
                      progress: episode.isWatched ? nil : ItemText.progress(episode), watched: episode.isWatched,
                      downloaded: library.downloadedIDs.contains(episode.id))
    }
}

private struct EpisodeRow: View {
    let model: ItemDetailModel
    let episode: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    /// The row's width, for its still copy in the context menu.
    @State private var width: CGFloat = 0

    var body: some View {
        Button { model.play(episode: episode) } label: { content }
            .buttonStyle(TileButtonStyle())
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .stillPreviewMenu(width: width) {
                EpisodeMenu(model: model, episode: episode)
            } preview: {
                content
            }
    }

    private var content: some View {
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

struct CreditsSections: View {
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
            .frame(maxWidth: metrics.isTV ? 1100 : 640, alignment: .leading)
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
                    .lineLimit(metrics.isTV ? 5 : 4)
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
struct MusicChildren: View {
    let items: [MediaItem]
    @Environment(\.metrics) private var metrics

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: metrics.posterWidth), spacing: metrics.cardSpacing)], spacing: metrics.cardSpacing) {
            ForEach(items) { album in PosterLink(item: album) }
        }
        .padding(.horizontal, metrics.screenMargin)
    }
}
