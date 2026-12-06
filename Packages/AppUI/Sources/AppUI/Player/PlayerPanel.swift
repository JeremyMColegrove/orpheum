import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// The glass panel that drops from the top over the playing video, the same on every device
/// (Apple TV: swipe down; Mac: ↓; Mac and iPhone: the Info button). Its pages, under one
/// segmented control:
/// - Info: what's playing.
/// - Episodes (a show): this season's episodes, scrolled to the one playing.
/// - Timing (while there's something to time): Subtitle Timing and Audio Delay, each opening
///   `SyncPopup`. Rarely needed, so off the player's own buttons.
///
/// Up from the top (Apple TV), Back, Esc, the close button or a tap outside put it away.
struct PlayerPanel: View {
    enum Tab: Hashable {
        case info, episodes, timing
    }

    let model: PlayerModel
    @Binding var tab: Tab
    let close: () -> Void
    /// Opens the subtitle timing or audio delay popup (the panel goes away for it).
    let adjust: (SyncKind) -> Void
    /// Back from that popup: focus goes to its button on the Timing page, not the tabs.
    var returningFrom: SyncKind? = nil
    @Environment(\.metrics) private var metrics
    /// The top of the panel (the tabs; with one page, the page) takes focus as the panel opens,
    /// so the remote's left and right never seek the video behind it.
    @FocusState private var topFocused: Bool
    /// The pages, kept here: they're worked out from the session, which changes many times while
    /// a title loads (`TabsWatcher`), and the tabs mustn't come and go with it.
    @State private var tabs: [Tab]

    init(model: PlayerModel, tab: Binding<Tab>, close: @escaping () -> Void, adjust: @escaping (SyncKind) -> Void,
         returningFrom: SyncKind? = nil) {
        self.model = model
        _tab = tab
        self.close = close
        self.adjust = adjust
        self.returningFrom = returningFrom
        _tabs = State(initialValue: Self.tabs(for: model, keeping: tab.wrappedValue))
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: metrics.rowSpacing * 0.6) {
                header
                page
            }
            .padding(Self.inset(metrics))
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .glassSurface(in: RoundedRectangle(cornerRadius: metrics.isTV ? 44 : 28, style: .continuous))
            .padding(.horizontal, metrics.screenMargin)
            .padding(.top, PlatformActions.hasWindows ? 44 : metrics.screenMarginVertical * 0.7)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Palette.text)
        .background { TabsWatcher(model: model, current: tab, update: settle) }
        #if os(tvOS)
        .defaultFocus($topFocused, returningFrom == nil)
        .onAppear { if returningFrom == nil { topFocused = true } }
        .onExitCommand(perform: close)
        #else
        .background(Color.clear.contentShape(Rectangle()).ignoresSafeArea().onTapGesture(perform: close))
        #endif
    }

    /// The space between the panel's edge and its pages.
    static func inset(_ metrics: Metrics) -> CGFloat { metrics.isTV ? 40 : 22 }

    // MARK: Header

    /// The pages as the system's segmented control (glass, and select-on-focus on Apple TV), and
    /// a close button where there's a pointer or a finger.
    private var header: some View {
        HStack(spacing: 16) {
            if tabs.count > 1 {
                Picker("Page", selection: $tab) {
                    ForEach(tabs, id: \.self) { Text(title($0)).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .focused($topFocused)
                #if os(tvOS)
                // Up from the tabs (nothing above them) closes the panel. Only here: on the whole
                // panel it caught every up press inside a page.
                .onMoveCommand { if $0 == .up { close() } }
                #endif
            }
            Spacer(minLength: 0)
            #if !os(tvOS)
            Button(action: close) { GlassIcon("Close", systemImage: "xmark") }
                .glassIconButton()
                .help("Close (Esc)")
            #endif
        }
    }

    @ViewBuilder
    private var page: some View {
        switch tab {
        case .info:
            // With no other page there are no tabs: the page is the top.
            InfoPage(model: model, close: close, topFocus: tabs.count == 1 ? $topFocused : nil)
        case .episodes:
            EpisodesPage(model: model, close: close)
        case .timing:
            TimingPage(model: model, adjust: adjust, returningFrom: returningFrom)
        }
    }

    /// The pages for what's playing now. The page showing always stays (Timing, back from its
    /// popup, while the subtitles are still being chosen).
    @MainActor fileprivate static func tabs(for model: PlayerModel, keeping current: Tab) -> [Tab] {
        var tabs: [Tab] = [.info]
        if model.item?.type == .episode || current == .episodes { tabs.append(.episodes) }
        if !SyncKind.available(in: model).isEmpty || current == .timing { tabs.append(.timing) }
        return tabs
    }

    /// New pages once the title has loaded, and only if they differ.
    private func settle(_ next: [Tab]) {
        guard next != tabs else { return }
        tabs = next
        if !tabs.contains(tab) { tab = .info }
    }

    private func title(_ tab: Tab) -> String {
        switch tab {
        case .info: "Info"
        case .episodes: "Episodes"
        case .timing: "Timing"
        }
    }
}

/// Works out the panel's pages in a view of its own, so the session's changes while a title
/// loads update only this, never the panel; hands them over once the title has loaded, and again
/// whenever they change after that.
private struct TabsWatcher: View {
    let model: PlayerModel
    let current: PlayerPanel.Tab
    let update: ([PlayerPanel.Tab]) -> Void

    var body: some View {
        let tabs = model.isOpening ? nil : PlayerPanel.tabs(for: model, keeping: current)
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: tabs, initial: true) { _, tabs in
                if let tabs { update(tabs) }
            }
    }
}

extension SyncKind {
    /// Subtitle timing while subtitles show; audio delay where the engine can.
    @MainActor static func available(in model: PlayerModel) -> [SyncKind] {
        var kinds: [SyncKind] = []
        if !model.subtitlesOff { kinds.append(.subtitleTiming) }
        if model.supportsAudioDelay { kinds.append(.audioDelay) }
        return kinds
    }
}

// MARK: - Info

/// A wide still, the title and a quiet line of facts, and the summary.
private struct InfoPage: View {
    let model: PlayerModel
    let close: () -> Void
    /// Given when this page is the whole panel (no tabs).
    let topFocus: FocusState<Bool>.Binding?
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        if let item = model.item {
            HStack(alignment: .top, spacing: metrics.cardSpacing * 1.4) {
                CardArtwork(imageURL: library.imageURL(still(item), serverID: item.id.serverID,
                                                       width: metrics.pixels(640), height: metrics.pixels(360)),
                            aspectRatio: Theme.landscapeAspectRatio, maxPixelSize: 640, systemImage: "film")
                    .frame(width: metrics.landscapeCardWidth)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: metrics.captionSize * 0.7) {
                    if item.type == .episode, let show = item.grandparentTitle {
                        Text(show)
                            .font(.system(size: metrics.captionSize, weight: .semibold))
                            .foregroundStyle(Palette.textSecondary)
                    }
                    Text(item.title)
                        .font(.system(size: metrics.titleSize * 0.8, weight: .bold))
                        .lineLimit(2)
                    let facts = ItemText.metadataLine(item) + ItemText.titleBadges(item)
                    if !facts.isEmpty {
                        Text(facts.joined(separator: "  ·  "))
                            .font(.system(size: metrics.captionSize))
                            .foregroundStyle(Palette.textTertiary)
                            .lineLimit(1)
                    }
                    if let summary = item.summary, !summary.isEmpty {
                        Text(summary)
                            .font(.system(size: metrics.bodySize))
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(metrics.layout == .compact ? 3 : 4)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            #if os(tvOS)
            // Nothing to press here: the page itself holds focus (else it falls through to the
            // video); as the whole panel, up from it closes.
            .focusable()
            .modifier(TopFocus(topFocus: topFocus, close: close))
            #endif
        }
    }

    /// The episode's own still; a film's backdrop (wide, like the still), else its poster.
    private func still(_ item: MediaItem) -> ImageRef? {
        item.type == .episode ? item.primaryImage : (item.backdrop ?? item.primaryImage)
    }
}

#if os(tvOS)
private struct TopFocus: ViewModifier {
    let topFocus: FocusState<Bool>.Binding?
    let close: () -> Void

    func body(content: Content) -> some View {
        if let topFocus {
            content.focused(topFocus).onMoveCommand { if $0 == .up { close() } }
        } else {
            content
        }
    }
}
#endif

// MARK: - Timing

/// Subtitle Timing and Audio Delay as two glass buttons that say their value, each opening the
/// popup (`SyncPopup`), with a line on when they're needed.
private struct TimingPage: View {
    let model: PlayerModel
    let adjust: (SyncKind) -> Void
    let returningFrom: SyncKind?
    @Environment(\.metrics) private var metrics
    @FocusState private var focused: SyncKind?

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.captionSize) {
            GlassGroup(spacing: 14) {
                HStack(spacing: 14) {
                    ForEach(SyncKind.available(in: model), id: \.self) { button($0) }
                }
            }
            Text("For subtitles or sound out of step with the picture. Changes apply when you press Done.")
                .font(.system(size: metrics.captionSize - 2))
                .foregroundStyle(Palette.textTertiary)
        }
        .padding(.vertical, metrics.isTV ? 12 : 4)
        #if os(tvOS)
        .focusSection()
        // Back from the popup: on the button it came from, once the panel is there.
        .onAppear {
            guard let returningFrom else { return }
            Task { focused = returningFrom }
        }
        #endif
    }

    private func button(_ kind: SyncKind) -> some View {
        let value = kind.value(model)
        let text = value == 0 ? "Off" : SyncValue.text(value)
        return Button { adjust(kind) } label: {
            HStack(spacing: 10) {
                Image(systemName: kind.systemImage)
                Text(kind.title)
                Text(text)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .glassControl()
        .glassButton()
        .accessibilityLabel(kind.title)
        .accessibilityValue(text)
        .focused($focused, equals: kind)
    }
}

// MARK: - Episodes

/// This season's episodes in a row of stills, scrolled to the episode playing, which takes focus
/// first on Apple TV. Choosing another episode plays it; choosing the one playing just closes the
/// panel.
private struct EpisodesPage: View {
    let model: PlayerModel
    let close: () -> Void
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    @State private var episodes: [MediaItem] = []
    @FocusState private var focusedEpisode: ItemID?

    var body: some View {
        // One tile, never shown, sets the row's height (and so the panel's), the same before the
        // episodes load as after: every tile is that size (one line of title, one of caption).
        // The row scrolls over it, out to the panel's edges and clipped there, so cards never
        // scroll past the panel.
        EpisodeTileLayout(title: "Title", caption: "Caption", isPlaying: false) { Color.clear }
            .frame(width: tileWidth)
            .padding(.vertical, lift)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hidden()
            .accessibilityHidden(true)
            .overlay {
                if episodes.isEmpty {
                    ProgressView()
                } else {
                    row
                }
            }
            .task(id: model.item?.parentID) { await load() }
    }

    private var row: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: metrics.cardSpacing) {
                    ForEach(episodes) { episode in
                        EpisodeTile(episode: episode, isPlaying: episode.id == model.item?.id) {
                            close()
                            if episode.id != model.item?.id {
                                library.play(PlayRequest(item: episode.id))
                            }
                        }
                        .frame(width: tileWidth)
                        .focused($focusedEpisode, equals: episode.id)
                        .id(episode.id)
                    }
                }
                .padding(.vertical, lift)
                .padding(.horizontal, edge)
            }
            // Out to the panel's edges, where it's clipped (the scroll view clips to its bounds).
            .padding(.horizontal, -edge)
            #if os(tvOS)
            .focusSection()
            .defaultFocus($focusedEpisode, model.item?.id ?? episodes.first?.id)
            #endif
            .onAppear { scrollToPlaying(proxy) }
            .onChange(of: episodes.map(\.id)) { scrollToPlaying(proxy) }
        }
    }

    /// Room above and below the tiles for the focused one to grow (Apple TV) without clipping.
    private var lift: CGFloat { metrics.isTV ? 24 : 4 }
    /// The panel's inset: the row reaches the panel's edges and scrolls under them.
    private var edge: CGFloat { PlayerPanel.inset(metrics) }

    /// A little smaller than the shelves' cards, as before.
    private var tileWidth: CGFloat { metrics.landscapeCardWidth * 0.85 }

    private func scrollToPlaying(_ proxy: ScrollViewProxy) {
        guard let playing = model.item?.id, episodes.contains(where: { $0.id == playing }) else { return }
        proxy.scrollTo(playing, anchor: .leading)
    }

    private func load() async {
        guard let season = model.item?.parentID else { return }
        // Only a real change: the same list again would rebuild the row under the focus.
        if let cached = try? await library.store.children(of: season), !cached.isEmpty, cached != episodes { episodes = cached }
        if let backend = try? await library.backend(for: season.serverID), let fresh = try? await backend.children(of: season),
           !fresh.isEmpty, fresh != episodes {
            episodes = fresh
        }
    }
}

/// One episode: its still (with progress, or a check once watched, or "Now Playing"), "3 · Title",
/// and how long it is or how much is left.
private struct EpisodeTile: View {
    let episode: MediaItem
    let isPlaying: Bool
    let action: () -> Void
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        Button(action: action) {
            EpisodeTileLayout(title: [episode.index.map(String.init), episode.title].compactMap(\.self).joined(separator: " · "),
                              caption: ItemText.remaining(episode) ?? ItemText.runtime(episode.duration),
                              isPlaying: isPlaying) {
                CardArtwork(imageURL: library.imageURL(episode.primaryImage, serverID: episode.id.serverID,
                                                       width: metrics.pixels(640), height: metrics.pixels(360)),
                            aspectRatio: Theme.landscapeAspectRatio, maxPixelSize: 640,
                            progress: episode.isWatched || isPlaying ? nil : ItemText.progress(episode),
                            watched: episode.isWatched, systemImage: "tv")
            }
        }
        .buttonStyle(TileButtonStyle())
        .accessibilityLabel(isPlaying ? "\(ItemText.episodeLabel(episode, includeTitle: true)), now playing"
                                      : "Play \(ItemText.episodeLabel(episode, includeTitle: true))")
    }
}

/// A tile's layout, always the same height: a 16:9 still, one line of title, one of caption
/// (kept even when empty). The row's height is measured from it.
private struct EpisodeTileLayout<Still: View>: View {
    let title: String
    let caption: String?
    let isPlaying: Bool
    @ViewBuilder let still: () -> Still
    @Environment(\.metrics) private var metrics

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.captionSize * 0.5) {
            Color.clear
                .aspectRatio(Theme.landscapeAspectRatio, contentMode: .fit)
                .overlay { still() }
                .overlay(alignment: .bottomLeading) {
                    if isPlaying {
                        Label("Now Playing", systemImage: "play.fill")
                            .font(.system(size: metrics.captionSize - 3, weight: .bold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .glassSurface(in: Capsule())
                            .padding(10)
                    }
                }
                .cardFocusTarget()
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: metrics.captionSize + 1, weight: .semibold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                Text(caption ?? " ")
                    .font(.system(size: metrics.captionSize - 2))
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(1)
            }
        }
    }
}
