import AppCore
import DesignSystem
import MediaCore
import PlaybackKit
import SwiftUI

/// The song playing, full screen, with the cover as the whole point: the TV
/// at a party. TV, Mac and iPad: the cover large in the middle over a dark blur of itself and the
/// song's name under it, and nothing else while it plays undisturbed. Any input brings back the
/// time (a bar nearly the screen's width) and one compact row of controls. iPhone (in the hand): the cover on top, the song, the time and the
/// controls always showing.
///
/// Apple TV, controls hidden: click shows the controls (as in the movie player), left/right go to the previous/next song (the
/// cover slides), down opens Up Next (a list on the right), up shows the controls. Mac: the pointer
/// shows them; Space, ⌘← and ⌘→; clicking the cover plays/pauses. iPhone and Mac: swipe the cover
/// sideways to skip. Back (Menu) closes Up Next, then hides the controls, then the screen, as in the
/// movie player (`PlayerControls`); Esc on the Mac closes Up Next, then the screen. The collapse
/// button at the right end of the controls (not Apple TV) closes the screen.
/// The screen stays on while it shows and the music plays.
struct NowPlayingScreen: View {
    let music: MusicPlayer
    /// Whether the neighbouring songs' covers show (remembered).
    let settings: AppSettings
    @Environment(\.metrics) private var metrics
    /// VoiceOver on: the controls never hide by themselves.
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsQueue = false
    /// Whether the controls show (the rules shared with the movie player: idle hiding, Back, holds).
    @State private var controls = PlayerControls(hideDelay: idleDelay)
    @FocusState private var focus: NowPlayingFocus?
    /// The cover's colour, brightened: the playing bars beside the song's name.
    @State private var tint: Color?
    /// Which way the next cover slides in: forward (from the right) unless Previous was chosen.
    @State private var forward = true
    /// Counts cover changes, so the newest cover always lies on top of the one it replaces.
    @State private var coverTurn = 0
    /// Measured: the song's line, the time and the controls under the cover (wide layouts), and
    /// the whole screen, to tell when the window is too small for them (`mini`).
    @State private var belowHeight: CGFloat = 0
    @State private var screenSize: CGSize = .zero
    /// A small window (Mac): previous, play/pause and next only, like the movie player's Picture
    /// in Picture-style controls. Same sizes as the movie player's.
    @State private var isMini = false
    #if os(iOS)
    /// How far the screen has been pulled down (iPhone, iPad): it follows the finger, then closes
    /// or springs back.
    @State private var pullDown: CGFloat = 0
    /// Whether the drag going on is a pull down (decided by its first movement; nil until then),
    /// so sideways swipes on the cover and scrubbing the time never move the screen.
    @State private var pulling: Bool?
    #endif

    /// How long the controls stay without input while music plays.
    static let idleDelay: Duration = .seconds(6)

    var body: some View {
        ZStack {
            NowPlayingBackdrop(url: backdropURL)
            if isMini {
                mini
            } else if metrics.layout == .compact {
                compact
            } else {
                wide
            }
            if !controls.isShown { wakeSurface }
        }
        .overlay(alignment: .top) { closeButton }
        #if os(iOS)
        .overlay(alignment: .top) { grabber }
        .offset(y: pullDown)
        // Not while Up Next shows: its list scrolls.
        .simultaneousGesture(pullToClose, including: showsQueue ? .subviews : .all)
        #endif
        .animation(Motion.chromeFade, value: controls.isShown)
        .animation(.smooth(duration: 0.4), value: showsQueue)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { screenSize = $0; updateMini() }
        .onChange(of: belowHeight) { updateMini() }
        #if os(macOS)
        .onContinuousHover { _ in controls.input() }
        #endif
        #if os(tvOS)
        .defaultFocus($focus, .play)
        // Play/pause is set outright as well, once the controls exist (the next update), so
        // focus never starts on whichever control the presentation happens to settle on.
        .onAppear { Task { focus = .play } }
        .onExitCommand(perform: remoteBack)
        .onPlayPauseCommand { music.togglePlayPause(); controls.input() }
        #endif
        // Focus on a control is input; hidden, the wake surface has focus; back, Play/Pause.
        .controlsFocus(controls, focus: $focus, surface: .surface, home: .play) { $0 != .surface }
        // Not on iPhone (in the hand) or with VoiceOver: there the controls never hide.
        .onChange(of: voiceOver || metrics.layout == .compact, initial: true) { controls.pinned = $1 }
        .onChange(of: showsQueue, initial: true) { controls.hold(.upNext, $1) }
        .onChange(of: music.isActive) { _, active in if !active { close() } }
        .onChange(of: music.isPlaying, initial: true) { _, playing in
            music.keepScreenOn(playing)
            controls.setPlaying(playing)
            controls.input()
        }
        // After the slide in, the next change (a song ending by itself) goes forward again.
        .onChange(of: music.current?.id) { forward = true; coverTurn += 1 }
        .onDisappear {
            controls.stop()
            music.keepScreenOn(false)
        }
        .task(id: music.queue.following()?.id) { prefetchNext() }
        .task(id: backdropURL) {
            let found = await BlurredArtwork.load(backdropURL)?.tint
            withAnimation(.easeInOut(duration: 0.8)) { tint = found }
        }
    }

    private func close() {
        controls.leave()
        music.showsNowPlaying = false
    }

    #if os(iOS)
    /// The pill at the top, as on the system's sheets and Apple Music's Now Playing: tap it
    /// to close, or pull the screen down. Fades with the controls (iPad).
    private var grabber: some View {
        Button { close() } label: {
            Capsule()
                .fill(Palette.text.opacity(0.4))
                .frame(width: 40, height: 5)
                .frame(width: 96, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 6)
        .accessibilityLabel("Close")
        .accessibilityHint("Or swipe down")
        .opacity(controls.isShown ? 1 : 0)
        .allowsHitTesting(controls.isShown)
    }

    /// Pulled down far or fast enough, the screen closes (sliding on from where it is); otherwise
    /// it springs back. Measured on the screen, not the view, since the view moves with the finger.
    private var pullToClose: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { value in
                if pulling == nil {
                    pulling = value.translation.height > abs(value.translation.width)
                }
                guard pulling == true else { return }
                pullDown = max(0, value.translation.height)
            }
            .onEnded { value in
                defer { pulling = nil }
                guard pulling == true else { return }
                if value.translation.height > 140 || value.predictedEndTranslation.height > 500 {
                    close()
                } else {
                    withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.35, bounce: 0.15)) {
                        pullDown = 0
                    }
                }
            }
    }
    #endif

    private var backdropURL: URL? {
        music.current.flatMap { music.artworkURL(for: $0, size: NowPlayingBackdrop.sourcePixels) }
    }

    /// The controls (and the close button) are showing.
    private var controlsShown: Bool { controls.isShown }

    // MARK: Input

    /// The previous or next song, the cover sliding the matching way.
    private func skip(forward: Bool) {
        self.forward = forward
        if forward {
            if music.canSkipForward { music.next() }
        } else {
            music.previous()
        }
    }

    /// Over everything while the controls are hidden, so the screen stays all cover: the remote
    /// acts on the music directly (Apple TV), and a click or tap brings the controls back.
    private var wakeSurface: some View {
        Color.clear
            .contentShape(Rectangle())
            .ignoresSafeArea()
            #if os(tvOS)
            .focusable()
            .focusEffectDisabled()
            .focused($focus, equals: .surface)
            // The shared click rule: hidden, a click only shows the controls (as in the player).
            .onTapGesture { if controls.click(), !music.isLoading { music.togglePlayPause() } }
            .onMoveCommand { direction in
                switch direction {
                case .left: skip(forward: false)
                case .right: skip(forward: true)
                case .down: showsQueue = true
                default: controls.input()
                }
            }
            #else
            .onTapGesture { controls.input() }
            #endif
            .accessibilityHidden(true)
    }

    /// Esc: Up Next if it's open, else the screen.
    private func back() {
        if showsQueue { return closeQueue() }
        close()
    }

    /// The remote's Back, as in the movie player: Up Next if it's open, then the controls if
    /// they're showing, then the screen (a snap double Back leaves from anywhere).
    private func remoteBack() {
        let leaves = controls.back {
            guard showsQueue else { return false }
            closeQueue()
            return true
        }
        if leaves { close() }
    }

    private func closeQueue() {
        controls.backHandled()
        showsQueue = false
        focus = .queue
        controls.input()
    }

    /// The next song's cover, ready before it starts (the change is one slide).
    private func prefetchNext() {
        guard let next = music.queue.following()?.item else { return }
        let coverPixels = Self.coverPixels(metrics)
        if let url = music.artworkURL(for: next, size: coverPixels) {
            ImagePipeline.shared.prefetch(url, maxPixelSize: coverPixels)
        }
        if let url = music.artworkURL(for: next, size: NowPlayingBackdrop.sourcePixels) {
            ImagePipeline.shared.prefetch(url, maxPixelSize: NowPlayingBackdrop.sourcePixels)
        }
    }

    // MARK: Layouts

    /// TV, Mac, iPad: the stage (the cover and what's under it), with Up Next beside it on the
    /// right (on Apple TV too, not a row along the bottom).
    private var wide: some View {
        let tv = metrics.isTV
        return HStack(spacing: metrics.screenMargin) {
            stage
            if showsQueue {
                UpNextList(music: music)
                    .frame(width: tv ? 620 : 380)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(.horizontal, metrics.screenMargin)
        .padding(.top, tv ? 60 : 64)
        .padding(.bottom, tv ? 40 : 24)
    }

    /// The cover, centred a little above the middle, always the same size for the screen, with the
    /// song, the time and the controls under it (they keep their room while hidden, so the cover
    /// never moves when they come and go). A window too small for all of that switches to the
    /// small-window controls (`mini`) instead.
    private var stage: some View {
        let tv = metrics.isTV
        return GeometryReader { proxy in
            let layout = Self.stageLayout(proxy.size)
            if settings.nowPlayingShowsNeighbours, !showsQueue {
                // Up to three a side, nearest first, side by side: each a little smaller and
                // darker than the one inside it, the outer ones running off the screen's edge.
                ForEach(neighbourSlots(side: layout.side, tv: tv)) { slot in
                    neighbour(slot)
                        .position(x: proxy.size.width / 2 + slot.offset, y: layout.centerY)
                        .zIndex(Double(-slot.rank))
                }
            }
            // A column from the cover's top down, not hung off the cover with an alignment guide
            // (on Apple TV that put the song's line over the art).
            VStack(spacing: 0) {
                Color.clear.frame(height: max(0, layout.centerY - layout.side / 2))
                cover(side: layout.side)
                belowCover
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, stageGap)
                Spacer(minLength: 0)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
        // Turning the neighbouring covers on or off is instant (no fade).
        .animation(.smooth(duration: 0.4), value: record)
        // The row glides along as the queue moves (each cover keeps its identity).
        .animation(reduceMotion ? .easeInOut(duration: 0.4) : .smooth(duration: 0.6), value: music.current?.id)
    }

    /// The cover's side and the y of its centre on a stage of `size`.
    static func stageLayout(_ size: CGSize) -> (side: CGFloat, centerY: CGFloat) {
        (min(size.height * 0.62, size.width * 0.62).rounded(), size.height * 0.42)
    }

    /// Whether the song, time and controls (`below` tall, `gap` under the cover) fit on a stage of
    /// `size` under the cover.
    static func stageFits(_ size: CGSize, below: CGFloat, gap: CGFloat) -> Bool {
        let layout = stageLayout(size)
        return layout.centerY + layout.side / 2 + gap + below <= size.height
    }

    /// One neighbouring cover: which song, how far out (1 nearest), its size and where its centre
    /// sits from the current cover's.
    private struct NeighbourSlot: Identifiable {
        let entry: MusicQueue.Entry
        let rank: Int
        let forward: Bool
        let side: CGFloat
        let offset: CGFloat
        var id: MusicQueue.Entry.ID { entry.id }
    }

    /// The three songs before (outward to the left of the cover) and after (to the right).
    private func neighbourSlots(side: CGFloat, tv: Bool) -> [NeighbourSlot] {
        let scales: [CGFloat] = [0.5, 0.44, 0.38]
        let firstGap: CGFloat = tv ? 56 : 32
        let gap: CGFloat = tv ? 32 : 18
        func slots(_ entries: [MusicQueue.Entry], forward: Bool) -> [NeighbourSlot] {
            var result: [NeighbourSlot] = []
            var edge = side / 2 + firstGap - gap
            for (index, entry) in entries.prefix(3).enumerated() {
                let size = (side * scales[index]).rounded()
                // Side by side, never overlapping.
                let distance = edge + gap + size / 2
                result.append(NeighbourSlot(entry: entry, rank: index + 1, forward: forward, side: size,
                                            offset: forward ? distance : -distance))
                edge = distance + size / 2
            }
            return result
        }
        // Shuffled, what comes next isn't known yet: only songs already heard show (those before,
        // and those after when Previous went back).
        let ahead = music.queue.isShuffled ? Array(music.queue.replay) : Array(music.queue.upNext)
        return slots(music.queue.history.reversed(), forward: false) + slots(ahead, forward: true)
    }

    private var neighboursBinding: Binding<Bool> {
        Binding(get: { settings.nowPlayingShowsNeighbours }, set: { settings.nowPlayingShowsNeighbours = $0 })
    }

    private var record: Bool { settings.nowPlayingStyle == .record }

    private var recordBinding: Binding<Bool> {
        Binding(get: { record }, set: { settings.nowPlayingStyle = $0 ? .record : .cover })
    }

    /// A neighbouring song's cover, smaller and darker the further out, so the queue shows as
    /// art. Click or tap it to play that song (only it leaves Up Next; one before goes back
    /// there); Apple TV: left/right on the remote.
    private func neighbour(_ slot: NeighbourSlot) -> some View {
        let url = music.artworkURL(for: slot.entry.item, size: metrics.pixels(600))
        let shape = RoundedRectangle(cornerRadius: metrics.cardRadius * 1.2, style: .continuous)
        return RemoteImage(url: url, maxPixelSize: metrics.pixels(600), systemImage: "music.note")
            .frame(width: slot.side, height: slot.side)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Palette.stroke, lineWidth: 1) }
            // Dimmed with a dark veil, not transparency: solid, nothing shows through.
            .overlay { shape.fill(Palette.background.opacity([0.35, 0.5, 0.62][slot.rank - 1])) }
            // The record style: a record pulled part way out of the top of each sleeve, dimmed
            // with it. Behind the sleeve, so it takes no room and the row doesn't move.
            .background {
                if record {
                    SleeveRecord()
                        .overlay { Circle().fill(Palette.background.opacity([0.35, 0.5, 0.62][slot.rank - 1])) }
                        .frame(width: slot.side * 0.92, height: slot.side * 0.92)
                        .offset(y: -slot.side * 0.13)
                        .transition(.offset(y: slot.side * 0.13).combined(with: .opacity))
                }
            }
            .shadow(color: Palette.background.opacity(0.5), radius: 18, y: 10)
            .transition(.opacity)
            #if !os(tvOS)
            .contentShape(shape)
            .onTapGesture {
                controls.input()
                forward = slot.forward
                music.playNow(slot.entry.id)
            }
            .help(slot.entry.item.title)
            #endif
            .accessibilityHidden(true)
    }

    private var belowSpacing: CGFloat { metrics.isTV ? 22 : 12 }
    /// Between the cover and the song's line.
    private var stageGap: CGFloat { metrics.isTV ? 32 : 18 }

    /// A window too small for the full screen: narrower or shorter than the movie player's small
    /// window, or (wide layouts) too short for the song and controls under the cover.
    private func wantsMini(_ size: CGSize) -> Bool {
        guard PlatformActions.hasWindows else { return false }
        if size.width < PlayerScreen.miniWidth || size.height < PlayerScreen.miniHeight { return true }
        guard metrics.layout == .regular, belowHeight > 0 else { return false }
        // The stage `wide` leaves (its padding; Up Next closed).
        let stage = CGSize(width: size.width - metrics.screenMargin * 2, height: size.height - 64 - 24)
        return !Self.stageFits(stage, below: belowHeight, gap: stageGap)
    }

    private func updateMini() {
        let mini = wantsMini(screenSize)
        guard mini != isMini else { return }
        isMini = mini
        if mini { showsQueue = false }
    }

    /// The song right under the cover, always; then the time and the controls, which come and go
    /// together. All three span nearly the screen's width: the time bar end to
    /// end, shuffle and repeat at the far left, Up Next at the far right, the transport centred.
    /// Measured, so a window too short for them switches to `mini`.
    private var belowCover: some View {
        VStack(spacing: belowSpacing) {
            songLine
            VStack(spacing: belowSpacing) {
                NowPlayingTimeline(music: music, showsTimes: true)
                NowPlayingControls(music: music, focus: $focus, showsQueue: $showsQueue, showsNeighbours: neighboursBinding,
                                   showsRecord: recordBinding, activity: controls.input, skip: skip, collapse: close)
                    #if os(tvOS)
                    .disabled(!controlsShown)
                    #endif
            }
            .opacity(controlsShown ? 1 : 0)
            .allowsHitTesting(controlsShown)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { belowHeight = $0 }
    }

    private var compact: some View {
        VStack(spacing: 18) {
            if showsQueue {
                // A fixed gap at the top, not a spacer: the list takes all the
                // height the song and controls leave (a spacer would split it with the list).
                UpNextList(music: music)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 44)
                    .transition(.opacity)
            } else {
                Spacer(minLength: 44)
                cover(side: nil)
                    .padding(.horizontal, 4)
                    .transition(.opacity)
                Spacer(minLength: 0)
            }
            songInfo.frame(maxWidth: .infinity, alignment: .leading)
            NowPlayingTimeline(music: music, showsTimes: true)
            NowPlayingControls(music: music, focus: $focus, showsQueue: $showsQueue, showsNeighbours: nil,
                               showsRecord: recordBinding, activity: controls.input, skip: skip, collapse: close)
                .padding(.bottom, 12)
        }
        .padding(.horizontal, 24)
    }

    /// A small window: the backdrop, a soft dim and previous, play/pause and next in glass in the
    /// middle, nothing else (like the movie player's small window). They fade with the controls.
    private var mini: some View {
        ZStack {
            Palette.videoBackground.opacity(0.3)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            GlassGroup(spacing: 18) {
                HStack(spacing: 18) {
                    Button { controls.input(); skip(forward: false) } label: {
                        GlassIcon("Previous", systemImage: "backward.end.fill")
                    }
                    .glassIconButton()
                    .help("Previous (⌘←)")
                    .shortcut(.leftArrow)
                    Button { controls.input(); if !music.isLoading { music.togglePlayPause() } } label: {
                        GlassIcon(music.playPauseTitle, systemImage: music.playPauseSymbol, large: true)
                            .loadingSpinner(music.isLoading)
                    }
                    .glassIconButton()
                    .disabledWhileLoading(music.isLoading)
                    .help("Play/Pause (Space)")
                    .shortcut(.space, modifiers: [])
                    Button { controls.input(); skip(forward: true) } label: {
                        GlassIcon("Next", systemImage: "forward.end.fill")
                    }
                    .glassIconButton()
                    .help("Next (⌘→)")
                    .shortcut(.rightArrow)
                    .disabled(!music.canSkipForward)
                }
            }
            .opacity(controlsShown ? 1 : 0)
            .allowsHitTesting(controlsShown)
        }
    }

    // MARK: Pieces

    /// Esc: puts away whatever is on top, as Back does: Up Next when it's open, else Now Playing.
    /// Never shown (no chevron at the top; the collapse button in the controls
    /// closes the screen), only there for the shortcut.
    private var closeButton: some View {
        Button { back() } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: metrics.isTV ? 34 : 22, weight: .semibold))
                .foregroundStyle(Palette.text.opacity(0.55))
                .frame(width: 56, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showsQueue ? "Hide Up Next" : "Close")
        .help(showsQueue ? "Hide Up Next" : "Close")
        .shortcut(.escape, modifiers: [])
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        #if os(tvOS)
        .hidden()
        #endif
    }

    /// Server and decode size of the cover: about the cover's size on screen, in pixels.
    static func coverPixels(_ metrics: Metrics) -> Int { metrics.pixels(900) }

    /// `side` nil: as wide as it's given, square. A new album is laid on top of the old one: the
    /// whole card (art, edge, shadow) comes in from the side the music went and settles in place,
    /// while the old card sinks back and fades under it (a cross-fade with Reduce Motion). Songs
    /// from the same album keep the card still. Click or tap: play/pause; swipe sideways: skip.
    /// The record style (its own button) puts a slowly turning record in the card's place, the cover its label.
    private func cover(side: CGFloat?) -> some View {
        let url = music.current.flatMap { music.artworkURL(for: $0, size: Self.coverPixels(metrics)) }
        let card = RoundedRectangle(cornerRadius: metrics.cardRadius * 1.5, style: .continuous)
        let shape = record ? AnyShape(Circle()) : AnyShape(card)
        let travel = (side ?? 320) * 0.45 * (forward ? 1 : -1)
        let replace: AnyTransition = reduceMotion ? .opacity : .asymmetric(
            insertion: .offset(x: travel).combined(with: .scale(scale: 0.96)).combined(with: .opacity),
            removal: .scale(scale: 0.86).combined(with: .opacity))
        return ZStack {
            Group {
                if record {
                    RecordDisc(url: url, maxPixelSize: Self.coverPixels(metrics), turning: music.isPlaying)
                } else {
                    // The art fills a square laid over it and is clipped to that square: art that
                    // isn't square (filled, it reports its larger size) would otherwise spill out
                    // of the cover's place and over the song's name under it.
                    Color.clear
                        .aspectRatio(1, contentMode: .fit)
                        .overlay {
                            RemoteImage(url: url, maxPixelSize: Self.coverPixels(metrics), systemImage: "music.note")
                        }
                        .clipShape(card)
                        .overlay { card.strokeBorder(Palette.stroke, lineWidth: 1) }
                }
            }
            .shadow(color: Palette.background.opacity(0.6), radius: metrics.isTV ? 60 : 34, y: metrics.isTV ? 28 : 16)
            .id(url)
            .zIndex(Double(coverTurn))
            .transition(replace)
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(width: side, height: side)
        .scaleEffect(music.isPlaying ? 1 : 0.94)
        .animation(.spring(duration: 0.5, bounce: 0.2), value: music.isPlaying)
        .animation(reduceMotion ? .easeInOut(duration: 0.5) : .spring(duration: 0.6, bounce: 0.12), value: url)
        .animation(.smooth(duration: 0.4), value: record)
        #if !os(tvOS)
        .contentShape(shape)
        .onTapGesture { controls.input(); if !music.isLoading { music.togglePlayPause() } }
        .gesture(
            DragGesture(minimumDistance: 30)
                .onEnded { drag in
                    let dx = drag.translation.width
                    guard abs(dx) > 60, abs(dx) > abs(drag.translation.height) * 2 else { return }
                    controls.input()
                    skip(forward: dx < 0)
                }
        )
        #endif
        .accessibilityHidden(true)
    }

    /// The song's name and artist on one small line, centred, with the playing bars in the
    /// cover's colour before it.
    @ViewBuilder
    private var songLine: some View {
        if let song = music.current {
            let size = metrics.isTV ? metrics.bodySize : metrics.headlineSize
            HStack(spacing: size * 0.5) {
                EqualizerBars(playing: music.isPlaying && !music.isBuffering, color: tint ?? Palette.textSecondary)
                    .frame(width: size * 0.8, height: size * 0.75)
                (Text(song.title).foregroundStyle(Palette.text).fontWeight(.semibold)
                    + Text(MusicPlayer.artist(of: song).map { "  ·  \($0)" } ?? "").foregroundStyle(Palette.textSecondary))
                    .font(.system(size: size))
                    .lineLimit(1)
            }
            .id(song.id)
            .transition(.opacity)
            .accessibilityElement(children: .combine)
            .animation(.easeInOut(duration: 0.5), value: song.id)
        }
    }

    /// iPhone: the title and artist under the cover.
    @ViewBuilder
    private var songInfo: some View {
        if let song = music.current {
            VStack(alignment: .leading, spacing: 4) {
                Text(song.title)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                if let artist = MusicPlayer.artist(of: song) {
                    Text(artist)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Palette.textBody)
                        .lineLimit(1)
                }
            }
            .id(song.id)
            .transition(.opacity)
            .animation(.easeInOut(duration: 0.5), value: song.id)
            .accessibilityElement(children: .combine)
        }
    }
}

/// Where focus is on Now Playing (Apple TV, and the keyboard elsewhere).
enum NowPlayingFocus: Hashable {
    /// The wake surface, while the controls are hidden.
    case surface
    case previous, play, next, shuffle, repeatMode, neighbours, record, queue, collapse
}
