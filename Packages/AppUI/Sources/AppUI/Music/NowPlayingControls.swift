import AppCore
import DesignSystem
import MediaCore
import PlaybackKit
import SwiftUI

/// One compact row: previous, play/pause and next centred; shuffle and repeat at its left end; the
/// output picker (iPhone, iPad) and Up Next at its right. iPhone is too narrow for that: shuffle,
/// previous, play, next and repeat spread evenly (play still centred), with the output picker and
/// Up Next under them. Bare icons, no glass. A toggle that's on is amber with a dot under it; on
/// Apple TV the focused control's name shows under it. Neither takes layout room.
struct NowPlayingControls: View {
    let music: MusicPlayer
    var focus: FocusState<NowPlayingFocus?>.Binding
    @Binding var showsQueue: Bool
    /// The neighbouring covers' switch (TV, Mac, iPad); nil on iPhone.
    let showsNeighbours: Binding<Bool>?
    /// The record style's switch (every layout).
    let showsRecord: Binding<Bool>
    let activity: () -> Void
    /// Previous (false) or next (true), so the cover slides the right way.
    let skip: (Bool) -> Void
    /// Closes Now Playing (back to the mini player).
    let collapse: () -> Void
    @Environment(\.metrics) private var metrics

    private var tv: Bool { metrics.isTV }

    var body: some View {
        Group {
            if metrics.layout == .compact {
                VStack(spacing: 22) {
                    HStack(spacing: 0) {
                        shuffle
                        Spacer(minLength: 0)
                        previous
                        Spacer(minLength: 0)
                        playPause
                        Spacer(minLength: 0)
                        next
                        Spacer(minLength: 0)
                        repeatButton
                    }
                    HStack(spacing: 18) {
                        Spacer(minLength: 0)
                        outputPicker
                        recordButton
                        queue
                        collapseButton
                    }
                }
            } else {
                // The transport is centred on its own; the ends sit over it, so play/pause stays
                // in the middle whatever is at either side.
                ZStack {
                    HStack(spacing: tv ? 40 : 22) {
                        previous
                        playPause
                        next
                    }
                    HStack(spacing: tv ? 22 : 10) {
                        shuffle
                        repeatButton
                        Spacer(minLength: 0)
                        outputPicker
                        neighboursButton
                        recordButton
                        queue
                        collapseButton
                    }
                }
            }
        }
        .focusGroup()
    }

    private var previous: some View {
        control("Previous", systemImage: "backward.end.fill", kind: .plain, focus: .previous) { skip(false) }
            .shortcut(.leftArrow)
    }

    private var playPause: some View {
        control(music.playPauseTitle, systemImage: music.playPauseSymbol,
                kind: .main, focus: .play) { if !music.isLoading { music.togglePlayPause() } }
            .loadingSpinner(music.isLoading)
            .disabledWhileLoading(music.isLoading)
            .shortcut(.space, modifiers: [])
    }

    private var next: some View {
        control("Next", systemImage: "forward.end.fill", kind: .plain, focus: .next) { skip(true) }
            .shortcut(.rightArrow)
            .disabled(!music.canSkipForward)
    }

    private var shuffle: some View {
        control(music.queue.isShuffled ? "Shuffle On" : "Shuffle Off", systemImage: "shuffle",
                kind: .toggle(on: music.queue.isShuffled), focus: .shuffle) { music.setShuffled(!music.queue.isShuffled) }
    }

    private var repeatButton: some View {
        control(repeatTitle, systemImage: music.queue.repeatMode == .one ? "repeat.1" : "repeat",
                kind: .toggle(on: music.queue.repeatMode != .off), focus: .repeatMode) { music.cycleRepeat() }
    }

    private var queue: some View {
        control(showsQueue ? "Hide Up Next" : "Up Next", systemImage: "music.note.list",
                kind: .toggle(on: showsQueue), focus: .queue) { showsQueue.toggle() }
    }

    /// Not on Apple TV: Back on the remote closes the screen there.
    @ViewBuilder
    private var collapseButton: some View {
        #if !os(tvOS)
        control("Exit Full Screen", systemImage: "arrow.down.right.and.arrow.up.left", kind: .plain,
                focus: .collapse) { collapse() }
        #endif
    }

    @ViewBuilder
    private var neighboursButton: some View {
        if let showsNeighbours {
            control(showsNeighbours.wrappedValue ? "Hide Previous and Next" : "Show Previous and Next",
                    systemImage: "rectangle.split.3x1", kind: .toggle(on: showsNeighbours.wrappedValue),
                    focus: .neighbours) { showsNeighbours.wrappedValue.toggle() }
        }
    }

    private var recordButton: some View {
        control(showsRecord.wrappedValue ? "Show Cover" : "Show Record", systemImage: "record.circle",
                kind: .toggle(on: showsRecord.wrappedValue), focus: .record) { showsRecord.wrappedValue.toggle() }
    }

    @ViewBuilder
    private var outputPicker: some View {
        #if os(iOS)
        RoutePicker()
            .frame(width: 40, height: 40)
            .accessibilityLabel("Output")
        #endif
    }

    private var repeatTitle: String {
        switch music.queue.repeatMode {
        case .off: "Repeat Off"
        case .all: "Repeat All"
        case .one: "Repeat One"
        }
    }

    private func control(_ title: String, systemImage: String, kind: TransportButtonStyle.Kind, focus value: NowPlayingFocus,
                         action: @escaping () -> Void) -> some View {
        Button { activity(); action() } label: {
            Label(title, systemImage: systemImage)
        }
        .buttonStyle(TransportButtonStyle(kind: kind, title: title))
        .help(title)
        .focused(focus, equals: value)
    }
}

private struct TransportButtonStyle: ButtonStyle {
    enum Kind: Equatable {
        /// Play/pause: a solid white circle (amber when focused, like Play everywhere).
        case main
        case plain
        case toggle(on: Bool)
    }

    let kind: Kind
    let title: String

    func makeBody(configuration: Configuration) -> some View {
        TransportButtonBody(configuration: configuration, kind: kind, title: title)
    }
}

private struct TransportButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: TransportButtonStyle.Kind
    let title: String
    @Environment(\.metrics) private var metrics
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tv: Bool { metrics.isTV }
    /// The play circle's diameter: compact, the cover is the big thing.
    private var mainSize: CGFloat { tv ? 76 : metrics.layout == .compact ? 72 : 46 }
    /// The other icons' point size.
    private var iconSize: CGFloat { tv ? 28 : metrics.layout == .compact ? 22 : 16 }
    private var dotSize: CGFloat { tv ? 6 : 4 }
    private var gap: CGFloat { tv ? 6 : 3 }

    var body: some View {
        glyph
            // The on-dot and (TV) the focused name hang under the icon without taking layout room,
            // so every icon in the row shares one centre line.
            .overlay(alignment: .bottom) {
                VStack(spacing: gap * 1.5) {
                    if case .toggle = kind {
                        Circle()
                            .fill(isOn ? Palette.accent : .clear)
                            .frame(width: dotSize, height: dotSize)
                    }
                    if tv {
                        Text(title)
                            .font(.system(size: metrics.captionSize, weight: .medium))
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                            .opacity(isFocused ? 1 : 0)
                    }
                }
                .fixedSize()
                .alignmentGuide(VerticalAlignment.bottom) { [gap] in $0[.top] - gap }
            }
            // Play/pause is only disabled while a song loads: its spinner says so, the circle stays.
            .opacity(isEnabled || kind == .main ? 1 : 0.35)
            .scaleEffect(scale)
            .animation(Motion.focus(reduced: reduceMotion), value: isFocused)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private var glyph: some View {
        if kind == .main {
            configuration.label
                .labelStyle(.iconOnly)
                .font(.system(size: mainSize * 0.36, weight: .bold))
                .foregroundStyle(isFocused ? Palette.onAccent : Palette.onPrimary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: mainSize, height: mainSize)
                .background(Circle().fill(isFocused ? Palette.accent : Palette.primaryFill))
                .shadow(color: Palette.background.opacity(isFocused && tv ? 0.5 : 0), radius: 16, y: 8)
        } else {
            configuration.label
                .labelStyle(.iconOnly)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(isOn ? Palette.accent : Palette.text)
                .frame(width: iconSize * 2, height: iconSize * 2)
                // Focus (TV, keyboard): a soft glass disc behind the icon.
                .background(Circle().fill(isFocused ? Palette.glass : .clear))
        }
    }

    private var isOn: Bool { kind == .toggle(on: true) }

    private var scale: CGFloat {
        if configuration.isPressed { return 0.92 }
        return isFocused && tv && !reduceMotion ? 1.12 : 1
    }
}

/// The song's time: a slim white bar on a faint track, the times under it in monospaced figures
/// (`showsTimes`; they keep their room either way, so nothing shifts). Drag along it to seek where
/// there's a pointer or touch; VoiceOver adjusts it by 10 s.
struct NowPlayingTimeline: View {
    let music: MusicPlayer
    let showsTimes: Bool
    @State private var dragging: Double?
    @Environment(\.metrics) private var metrics

    var body: some View {
        let duration = max(music.duration, 0.1)
        let time = dragging ?? music.currentTime
        let barHeight: CGFloat = metrics.layout == .regular ? 4 : 6
        VStack(spacing: metrics.isTV ? 10 : 6) {
            GeometryReader { proxy in
                let fraction = min(1, max(0, time / duration))
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.text.opacity(0.2))
                    Capsule().fill(Palette.text.opacity(0.9)).frame(width: proxy.size.width * fraction)
                }
                .frame(height: dragging == nil ? barHeight : barHeight * 1.8)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                #if !os(tvOS)
                .dragToSeek(music, width: proxy.size.width, dragging: $dragging)
                #endif
                .animation(.easeOut(duration: 0.15), value: dragging == nil)
            }
            // Taller than the bar where it can be dragged: an easy target.
            .frame(height: metrics.isTV ? barHeight : 18)
            HStack {
                Text(ItemText.clock(time))
                Spacer()
                Text("-" + ItemText.clock(max(0, music.duration - time)))
            }
            .font(.system(size: metrics.captionSize, design: .monospaced))
            .foregroundStyle(Palette.textSecondary)
            .opacity(showsTimes || dragging != nil ? 1 : 0)
        }
        .seekAccessibility(music, time: time)
    }
}
