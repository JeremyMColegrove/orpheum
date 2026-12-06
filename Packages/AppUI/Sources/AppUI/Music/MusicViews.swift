import AppCore
import DesignSystem
import MediaCore
import PlaybackKit
import SwiftUI

// Music on title pages, the mini player, and the Apple TV top bar's Now Playing button.

// MARK: Album and artist pages

/// Play and Shuffle for an album or artist, with Play Next and Add to Queue in a menu.
struct MusicActions: View {
    let item: MediaItem
    /// Focus to start on Play (album and artist pages).
    var playFocus: FocusState<Bool>.Binding? = nil
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        let compact = metrics.layout == .compact
        HStack(spacing: metrics.cardSpacing * 0.5) {
            Button { Task { await library.music.play(item) } } label: { Label("Play", systemImage: "play.fill") }
                .actionButton(.primary, fillsWidth: compact)
                .defaultAction()
                .modifier(OptionalFocus(binding: playFocus))
            Button { Task { await library.music.play(item, shuffled: true) } } label: { Label("Shuffle", systemImage: "shuffle") }
                .actionButton(.secondary, fillsWidth: compact)
            GlassMenu(round: true) {
                QueueMenuItems(item: item)
            } label: {
                GlassIcon("More", systemImage: "ellipsis")
            }
            .help("Play Next, Add to Queue or Add to Playlist")
        }
        .focusGroup()
    }
}

/// `.focused` when there's a binding to focus with.
private struct OptionalFocus: ViewModifier {
    let binding: FocusState<Bool>.Binding?

    func body(content: Content) -> some View {
        if let binding { content.focused(binding) } else { content }
    }
}

/// Play Next / Add to Queue / Add to Playlist, for menus and context menus.
struct QueueMenuItems: View {
    let item: MediaItem
    @Environment(LibraryModel.self) private var library

    var body: some View {
        Button { Task { await library.music.playNext(item) } } label: { Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") }
        Button { Task { await library.music.addToQueue(item) } } label: { Label("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") }
        AddToPlaylistMenuItem(items: [item])
    }
}

/// A full-width row: a soft highlight when focused (TV, keyboard) or pressed.
struct ListRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ListRowBody(configuration: configuration)
    }

    private struct ListRowBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var isFocused
        @Environment(\.metrics) private var metrics
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .padding(.vertical, metrics.layout == .tv ? 14 : 8)
                .padding(.horizontal, metrics.layout == .tv ? 20 : 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(fill, in: RoundedRectangle(cornerRadius: metrics.buttonRadius))
                .scaleEffect(isFocused && metrics.layout == .tv && !reduceMotion ? 1.02 : 1)
                .animation(Motion.focus(reduced: reduceMotion), value: isFocused)
                .contentShape(Rectangle())
        }

        private var fill: Color {
            if isFocused { return metrics.layout == .tv ? Palette.raised : Palette.surface }
            return configuration.isPressed ? Palette.surface : .clear
        }
    }
}

// MARK: Mini player

/// What's playing, at the bottom of the screen, as a floating glass pill only as wide as what's in
/// it (Mac, iPad, and iPhone before iOS 26.1; iPhone on 26.1+ uses the tab bar's own accessory,
/// `MusicAccessory`). Like Apple Music's: scrolling a page down shrinks it to the cover and
/// the song and play/pause, a little smaller; scrolling up, or back at the top, opens it again (on the Mac, so does pointing at
/// it). Choosing the cover or song opens Now Playing; swiping it sideways changes the song; ■ stops
/// the music and the pill goes away.
struct MusicMiniBar: View {
    let music: MusicPlayer
    /// The page is scrolling down.
    var collapsed = false
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if music.current != nil {
            // Pointing at a shrunk pill keeps it the same size and adds ⏭ and ■ on the right, without
            // moving what's already there: the pill is centered, so it grows both ways, and shifting
            // it right by half the added width keeps its left edge (and play/pause) still.
            let peeking = collapsed && hovering
            let small = collapsed && !hovering
            MiniPlayerContent(music: music, compact: collapsed, showsAllControls: !small, fills: false)
                .padding(.leading, collapsed ? 11 : 12)
                .padding(.trailing, collapsed ? 9 : 10)
                .padding(.vertical, collapsed ? 5 : 6)
                .overlay(alignment: .bottom) {
                    if !small {
                        MusicProgressLine(music: music)
                            .padding(.horizontal, 24)
                            .transition(.opacity)
                    }
                }
                .glassSurface(in: Capsule(), interactive: true)
                .fixedSize()
                .offset(x: peeking ? MiniPlayerContent.extraControlsWidth(compact: true) / 2 : 0)
                #if !os(tvOS)
                .onHover { hovering = $0 }
                #endif
                .padding(.horizontal, 12)
                .padding(.bottom, collapsed ? 10 : 12)
                .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.42, dampingFraction: 0.82), value: small)
                .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.42, dampingFraction: 0.82), value: collapsed)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }
}

#if os(iOS)
/// The tab bar's accessory (iPhone, iOS 26.1+), as in Apple Music. The system draws the glass and
/// moves it: full width over the tab bar (`expanded`), or beside the shrunk tab bar after a scroll
/// down (`inline`), where it keeps the cover, the song's name and play/pause.
@available(iOS 26.1, *)
struct MusicAccessory: View {
    let music: MusicPlayer
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        MiniPlayerContent(music: music, compact: placement == .inline, showsAllControls: placement != .inline, fills: true)
            .padding(.leading, placement == .inline ? 6 : 8)
            .padding(.trailing, placement == .inline ? 4 : 6)
    }
}

/// iPhone on iOS 26.1+ (`active`): the mini player is the tab bar's accessory, and the tab bar
/// shrinks while scrolling down. Watch keeps its tab bar as it was.
struct MusicAccessoryModifier: ViewModifier {
    let music: MusicPlayer
    let active: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content
                .tabViewBottomAccessory(isEnabled: active && music.current != nil) {
                    MusicAccessory(music: music)
                }
                .tabBarMinimizeBehavior(active ? .onScrollDown : .automatic)
        } else {
            content
        }
    }
}
#endif

/// The mini player's row: the cover, the song and artist, play/pause, next and stop. `compact`
/// (shrunk, or beside a shrunk tab bar) keeps the cover, the song and play/pause: smaller, and
/// without the artist beside a shrunk tab bar. `fills`: the tab bar's accessory, which spans its
/// space; the floating pill hugs its content. The song
/// cross-fades when it changes; the play/pause glyph morphs.
private struct MiniPlayerContent: View {
    let music: MusicPlayer
    let compact: Bool
    /// ⏭ and ■ after play/pause (off when shrunk; on when pointing at the shrunk floating pill).
    let showsAllControls: Bool
    let fills: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let song = music.current {
            HStack(spacing: Self.spacing(compact: compact)) {
                Button { music.showsNowPlaying = true } label: {
                    HStack(spacing: compact ? 8 : 10) {
                        RemoteImage(url: music.artworkURL(for: song, size: 120), maxPixelSize: 120, systemImage: "music.note")
                            .frame(width: artworkSize, height: artworkSize)
                            .clipShape(RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous))
                            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                            .id(song.id)
                            .transition(.opacity)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(song.title)
                                .font(.system(size: compact ? 14 : 15, weight: .semibold))
                                .foregroundStyle(.primary)
                            // Beside a shrunk tab bar there's room for one line only.
                            if !(compact && fills), let artist = MusicPlayer.artist(of: song) {
                                Text(artist)
                                    .font(.system(size: compact ? 12 : 13))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .lineLimit(1)
                        // The floating pill grows with the name up to this, then truncates.
                        .frame(maxWidth: fills ? .infinity : compact ? 170 : 220, alignment: .leading)
                        .id(song.id)
                        .transition(.opacity)
                        if fills { Spacer(minLength: 0) }
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(nowPlayingLabel(song))
                .accessibilityHint("Opens Now Playing")
                .accessibilityAction(named: "Next Song") { music.next() }
                .accessibilityAction(named: "Previous Song") { music.previous() }
                .accessibilityAction(named: "Stop") { stop() }

                Button { if !music.isLoading { music.togglePlayPause() } } label: {
                    Image(systemName: music.playPauseSymbol)
                        .contentTransition(.symbolEffect(.replace))
                        .loadingSpinner(music.isLoading)
                        .frame(width: controlSize, height: controlSize)
                        .contentShape(Rectangle())
                }
                .disabledWhileLoading(music.isLoading)
                .accessibilityLabel(music.playPauseTitle)
                if showsAllControls {
                    Group {
                        Button { music.next() } label: {
                            Image(systemName: "forward.fill")
                                .frame(width: controlSize, height: controlSize)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Next")
                        .disabled(!music.canSkipForward)
                        Button(action: stop) {
                            Image(systemName: "stop.fill")
                                .frame(width: controlSize, height: controlSize)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Stop")
                        .help("Stop and close")
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: compact ? 17 : 19, weight: .semibold))
            .foregroundStyle(.primary)
            #if !os(tvOS)
            .simultaneousGesture(swipeToSkip)
            #endif
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: song.id)
            .animation(.smooth(duration: 0.2), value: music.isPlaying)
            .sensoryFeedback(.selection, trigger: song.id)
        }
    }

    private var artworkSize: CGFloat { compact ? (fills ? 30 : 34) : 38 }
    private var controlSize: CGFloat { Self.controlSize(compact: compact) }
    private static func controlSize(compact: Bool) -> CGFloat { compact ? 34 : 36 }
    private static func spacing(compact: Bool) -> CGFloat { compact ? 6 : 10 }

    /// How much wider ⏭ and ■ make the row.
    static func extraControlsWidth(compact: Bool) -> CGFloat {
        2 * (spacing(compact: compact) + controlSize(compact: compact))
    }

    /// Stops the music and clears what's playing; the pill goes away with it.
    private func stop() {
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35)) { music.stop() }
    }

    #if !os(tvOS)
    /// A quick horizontal swipe changes the song: left for the next, right for the previous.
    /// (Not on Apple TV, which has no mini player and no drag gestures.)
    private var swipeToSkip: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { drag in
                let dx = drag.translation.width
                guard abs(dx) > 50, abs(dx) > abs(drag.translation.height) * 2 else { return }
                if dx < 0 {
                    if music.canSkipForward { music.next() }
                } else {
                    music.previous()
                }
            }
    }
    #endif

    private func nowPlayingLabel(_ song: MediaItem) -> String {
        if let artist = MusicPlayer.artist(of: song) { return "Now Playing: \(song.title), \(artist)" }
        return "Now Playing: \(song.title)"
    }
}

/// A hairline of how far through the song it is.
private struct MusicProgressLine: View {
    let music: MusicPlayer

    var body: some View {
        GeometryReader { proxy in
            let fraction = music.duration > 0 ? min(1, music.currentTime / music.duration) : 0
            Capsule().fill(Palette.text.opacity(0.7))
                .frame(width: proxy.size.width * fraction, height: 2)
        }
        .frame(height: 2)
        .accessibilityHidden(true)
    }
}

#if os(tvOS)
/// Apple TV's way back into Now Playing once Back has closed it (the system tab bar has no room
/// for a mini player): a card the page's full width under Listen's hero while music is loaded,
/// washed in a blur of the cover's own colours like Now Playing itself. Choosing it opens Now
/// Playing; Play/Pause on the remote while it's focused plays or pauses.
struct NowPlayingCard: View {
    let music: MusicPlayer
    @Environment(\.metrics) private var metrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The cover blurred (Now Playing's own, usually cached already) and its brightened colour.
    @State private var blurred: BlurredArtwork.Result?

    private static let coverSize: CGFloat = 176

    var body: some View {
        if let song = music.current {
            let card = RoundedRectangle(cornerRadius: metrics.cardRadius * 1.2, style: .continuous)
            Button { music.showsNowPlaying = true } label: {
                HStack(spacing: 40) {
                    RemoteImage(url: music.artworkURL(for: song, size: metrics.pixels(Int(Self.coverSize * 2))),
                                maxPixelSize: metrics.pixels(Int(Self.coverSize * 2)), systemImage: "music.note")
                        .frame(width: Self.coverSize, height: Self.coverSize)
                        .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius * 0.8, style: .continuous))
                        .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
                        .id(song.id)
                        .transition(.opacity)
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: metrics.captionSize * 0.5) {
                            // Now Playing's own bars: dancing while playing, low and still when paused.
                            EqualizerBars(playing: music.isPlaying && !music.isBuffering,
                                          color: blurred?.tint ?? Palette.textBody)
                                .frame(width: metrics.captionSize * 0.8, height: metrics.captionSize * 0.75)
                            Text("Now Playing")
                                .textRole(.caption)
                                .fontWeight(.bold)
                                .textCase(.uppercase)
                                .tracking(1.2)
                                .foregroundStyle(blurred?.tint ?? Palette.textBody)
                        }
                        Text(song.title)
                            .textRole(.title)
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                        if let line = detailLine(song) {
                            Text(line)
                                .textRole(.body)
                                .foregroundStyle(Palette.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        HStack(spacing: 20) {
                            MusicProgressLine(music: music)
                            Text(times)
                                .textRole(.caption)
                                .monospacedDigit()
                                .foregroundStyle(Palette.textSecondary)
                                .fixedSize()
                        }
                    }
                    .id(song.id)
                    .transition(.opacity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
                .frame(height: Self.coverSize)
                .padding(28)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background { backdrop(card) }
                .clipShape(card)
                // A gentle lift: the usual focus scale would grow a page-wide card by ~170 pt.
                .cardFocusTarget(scale: 1.02)
            }
            .buttonStyle(TileButtonStyle())
            .onPlayPauseCommand { music.togglePlayPause() }
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: song.id)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(nowPlayingLabel(song))
            .accessibilityHint("Opens Now Playing")
            .padding(.horizontal, metrics.screenMargin)
            .task(id: blurURL) {
                let found = await BlurredArtwork.load(blurURL)
                withAnimation(.easeInOut(duration: 0.8)) { blurred = found }
            }
        }
    }

    private var blurURL: URL? {
        music.current.flatMap { music.artworkURL(for: $0, size: NowPlayingBackdrop.sourcePixels) }
    }

    /// The cover's colours under a dark veil (darker to the right, where the time is), over the
    /// material until they've loaded.
    private func backdrop(_ card: RoundedRectangle) -> some View {
        ZStack {
            Rectangle().fill(.regularMaterial)
            if let image = blurred?.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .scaleEffect(1.3)
                    .transition(.opacity)
                LinearGradient(colors: [Palette.background.opacity(0.35), Palette.background.opacity(0.6)],
                               startPoint: .leading, endPoint: .trailing)
            }
        }
        .overlay { card.strokeBorder(Palette.text.opacity(0.08), lineWidth: 1) }
        .accessibilityHidden(true)
    }

    /// Artist and album, as far as they're known.
    private func detailLine(_ song: MediaItem) -> String? {
        let parts = [MusicPlayer.artist(of: song), song.parentTitle].compactMap { $0?.isEmpty == false ? $0 : nil }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var times: String {
        guard music.duration > 0 else { return ItemText.clock(music.currentTime) }
        return "\(ItemText.clock(music.currentTime)) / \(ItemText.clock(music.duration))"
    }

    private func nowPlayingLabel(_ song: MediaItem) -> String {
        if let artist = MusicPlayer.artist(of: song) { return "Now Playing: \(song.title), \(artist)" }
        return "Now Playing: \(song.title)"
    }
}
#endif

// MARK: Play/pause while loading

extension MusicPlayer {
    /// Play/pause's symbol: a spinner while a song loads (`isLoading`), not a paused-looking play.
    var playPauseSymbol: String { isLoading ? "progress.indicator" : isPlaying ? "pause.fill" : "play.fill" }
    var playPauseTitle: String { isLoading ? "Loading" : isPlaying ? "Pause" : "Play" }
}

extension View {
    /// Turns the `progress.indicator` symbol inside into a spinner while `loading`.
    func loadingSpinner(_ loading: Bool) -> some View {
        symbolEffect(.variableColor.iterative, options: .repeating, isActive: loading)
    }

    /// Play/pause can't be pressed while a song loads. Disabled, except on TV, where a disabled
    /// button would lose focus (Now Playing opens focused on it); there the press is ignored.
    @ViewBuilder
    func disabledWhileLoading(_ loading: Bool) -> some View {
        #if os(tvOS)
        self
        #else
        disabled(loading)
        #endif
    }
}
