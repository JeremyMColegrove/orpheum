import AppCore
import DesignSystem
import MediaCore
import SwiftUI

struct DetailHeader: View {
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
                          maxHeight: metrics.isTV ? 180 : metrics.layout == .regular ? 120 : 80,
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

    private var lineLimit: Int { lines ?? (metrics.isTV ? 3 : 4) }
    private var truncates: Bool { expanded || fullHeight > clippedHeight + 1 }
}

private struct DetailActions: View {
    let model: ItemDetailModel
    let item: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    /// Download, from the More menu, asks which quality to keep a video at.
    @State private var asksDownloadQuality = false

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
        .downloadQualityDialog(item, isPresented: $asksDownloadQuality)
    }

    /// Trailer beside Play; everything else under ⋯, so the row stays short. A download that has
    /// started keeps its own button: its progress is worth seeing at a glance.
    @ViewBuilder
    private func secondaryButtons(target: MediaItem?) -> some View {
        if let trailer = model.trailer {
            Button { library.play(PlayRequest(extra: trailer)) } label: { Label("Trailer", systemImage: "film") }
                .actionButton(.secondary)
        }
        if library.downloads != nil, !library.downloadSummary(for: item).isEmpty || library.downloadSummary(for: item).hasOnlyFailures {
            DownloadButton(item: item)
        }
        if hasMoreActions(target: target) {
            GlassMenu(round: true) {
                moreActions(target: target)
            } label: {
                GlassIcon("More", systemImage: "ellipsis")
            }
            .help("More actions")
        }
    }

    private func canStartOver(_ target: MediaItem?) -> Bool {
        guard let target else { return false }
        return (target.resumePosition ?? 0) > 0 && !target.isWatched
    }

    private var tracksWatched: Bool { [.movie, .episode, .show, .season].contains(item.type) }

    private var canStartDownload: Bool {
        library.downloads != nil && DownloadButton.isDownloadable(item) && library.downloadSummary(for: item).isEmpty
    }

    private func hasMoreActions(target: MediaItem?) -> Bool {
        canStartOver(target) || tracksWatched || model.sources.count > 1 || canStartDownload
    }

    @ViewBuilder
    private func moreActions(target: MediaItem?) -> some View {
        if canStartOver(target) {
            Button { model.play(fromStart: true) } label: { Label("Play from the Start", systemImage: "backward.end.fill") }
        }
        if tracksWatched {
            let watched = ItemText.isWatched(item)
            Button { Task { await model.setWatched(!watched) } } label: {
                Label(watched ? "Mark as Unwatched" : "Mark as Watched", systemImage: watched ? "eye.slash" : "checkmark")
            }
        }
        if model.sources.count > 1 {
            VersionMenu(model: model)
        }
        if canStartDownload {
            Button {
                // Music follows the Space Saver setting; video asks each time.
                if DownloadButton.isVideo(item) { asksDownloadQuality = true } else { Task { await library.download(item) } }
            } label: { Label("Download", systemImage: "arrow.down.circle") }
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

/// The version picker, as a submenu of ⋯; its label names the one selected.
private struct VersionMenu: View {
    let model: ItemDetailModel

    var body: some View {
        Menu {
            Picker("Version", selection: Binding(get: { model.selectedSource?.id ?? "" }, set: { model.selectedSourceID = $0 })) {
                ForEach(model.sources) { source in
                    Text(model.sources.contains { $0.serverName != source.serverName } ? "\(source.title) — \(source.serverName)" : source.title)
                        .tag(source.id)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label("Version: \(shortTitle)", systemImage: "square.stack")
        }
    }

    private var shortTitle: String {
        guard let source = model.selectedSource else { return "Default" }
        return ItemText.badges(source.version).prefix(2).joined(separator: " · ")
    }
}
