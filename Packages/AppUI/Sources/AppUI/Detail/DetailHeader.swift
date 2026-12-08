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

/// Play and the title's other actions: one row everywhere (on iPhone, Play takes the room left and
/// its watch progress sits under it).
///
/// The row watches downloads only as `DownloadState`, copied in by `DownloadStateReader`: the
/// download list changes with every megabyte of any download, and rebuilding the row that often
/// closed the open ⋯ menu's submenus and moved focus.
private struct DetailActions: View {
    let model: ItemDetailModel
    let item: MediaItem
    @State private var download = DownloadState.unavailable
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        let compact = metrics.layout == .compact
        HStack(alignment: .top, spacing: metrics.cardSpacing * 0.5) {
            if let target = model.playTarget {
                VStack(spacing: 6) {
                    Button { model.play() } label: { Label(model.playButtonTitle, systemImage: "play.fill") }
                        .actionButton(.primary, fillsWidth: compact)
                        .defaultAction()
                        // Offline, only a downloaded copy plays; the tiles below are dimmed to match.
                        .disabled(!library.canPlay(target))
                    if compact, let progress = ItemText.progress(target) {
                        WatchProgressBar(progress)
                    }
                }
                .frame(maxWidth: compact ? .infinity : nil)
            }
            secondaryButtons(target: model.playTarget, compact: compact)
        }
        .focusGroup()
        .background { DownloadStateReader(item: item, state: $download) }
    }

    /// Trailer beside Play; everything else under ⋯, so the row stays short. A download that has
    /// started keeps its own button: its progress is worth seeing at a glance.
    @ViewBuilder
    private func secondaryButtons(target: MediaItem?, compact: Bool) -> some View {
        if let trailer = model.trailer {
            Button { library.play(PlayRequest(extra: trailer)) } label: {
                if compact { GlassIcon("Trailer", systemImage: "film") } else { Label("Trailer", systemImage: "film") }
            }
            .modifier(TrailerButtonStyle(round: compact))
            .disabled(library.isUnreachable(item.id.serverID))
        }
        if download.showsButton {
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

    private func hasMoreActions(target: MediaItem?) -> Bool {
        canStartOver(target) || tracksWatched || model.sources.count > 1 || download.canStart
    }

    @ViewBuilder
    private func moreActions(target: MediaItem?) -> some View {
        if canStartOver(target) {
            Button { model.play(fromStart: true) } label: { Label("Play from the Start", systemImage: "backward.end.fill") }
                .disabled(target.map { !library.canPlay($0) } ?? true)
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
        if download.canStart {
            // Video asks for the quality in a popup; music follows the Space Saver setting.
            // Not `DownloadMenuItems`: it reads the download list, which would rebuild the open menu.
            DownloadStartItems(item: item, title: "Download")
        }
    }
}

/// Where a title stands with downloads, as far as its action row cares.
private enum DownloadState: Equatable {
    /// Downloads aren't offered here (Apple TV), or not for this kind of title.
    case unavailable
    case notStarted
    /// Under way, paused or kept: its own button shows the progress.
    case started
    /// Only failed attempts: the button says so, and ⋯ can start it again.
    case failed

    var showsButton: Bool { self == .started || self == .failed }
    var canStart: Bool { self == .notStarted || self == .failed }
}

/// Reads the download list for `DetailActions` and passes on only changes of `DownloadState`.
private struct DownloadStateReader: View {
    let item: MediaItem
    @Binding var state: DownloadState
    @Environment(LibraryModel.self) private var library

    var body: some View {
        Color.clear
            .accessibilityHidden(true)
            .onChange(of: current, initial: true) { state = current }
    }

    private var current: DownloadState {
        guard library.downloads != nil, DownloadButton.isDownloadable(item) else { return .unavailable }
        let summary = library.downloadSummary(for: item)
        if summary.hasOnlyFailures { return .failed }
        return summary.isEmpty ? .notStarted : .started
    }
}

/// Trailer: a round icon on iPhone, where the row is narrow; a labelled button elsewhere.
private struct TrailerButtonStyle: ViewModifier {
    let round: Bool

    func body(content: Content) -> some View {
        if round { content.glassIconButton() } else { content.actionButton(.secondary) }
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
