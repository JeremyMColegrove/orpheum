#if !os(tvOS)
import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// Which mini player the shell shows (Mac, iPad, iPhone before iOS 26.1). Internal testing only:
/// flip `MusicBottomPlayer.style` to compare.
enum MiniPlayerStyle {
    /// The floating glass pill (`MusicMiniBar`), which shrinks while scrolling down.
    case pill
    /// A full-width bar along the bottom (`MusicBanner`).
    case banner
}

/// The bottom player in the style chosen for testing.
struct MusicBottomPlayer: View {
    static let style: MiniPlayerStyle = .banner

    let music: MusicPlayer
    var collapsed = false

    var body: some View {
        switch Self.style {
        case .pill: MusicMiniBar(music: music, collapsed: collapsed)
        case .banner: MusicBanner(music: music)
        }
    }
}

/// What's playing, as a full-width bar along the bottom: the seekable progress along its top edge,
/// then the cover and song (choosing them opens Now Playing; the cover shows the
/// full screen symbol while the pointer is over the bar), previous / play-pause / next in the middle, and the times and Stop on the
/// right.
/// It doesn't shrink while scrolling.
struct MusicBanner: View {
    let music: MusicPlayer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The pointer is over the bar: the cover shows it opens full screen.
    @State private var hoveringSong = false

    static let height: CGFloat = 68

    var body: some View {
        if let song = music.current {
            HStack(spacing: 16) {
                songButton(song)
                    .frame(maxWidth: .infinity, alignment: .leading)
                transport
                trailing
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 20)
            .frame(height: Self.height)
            .frame(maxWidth: .infinity)
            .background(.bar)
            .overlay(alignment: .top) { BannerTimeline(music: music) }
            // Anywhere on the bar, the cover shows it opens full screen.
            .onHover { over in withAnimation(.easeOut(duration: 0.15)) { hoveringSong = over } }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: song.id)
            .animation(.smooth(duration: 0.2), value: music.isPlaying)
            .sensoryFeedback(.selection, trigger: song.id)
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func songButton(_ song: MediaItem) -> some View {
        Button { music.showsNowPlaying = true } label: {
            HStack(spacing: 12) {
                RemoteImage(url: music.artworkURL(for: song, size: 120), maxPixelSize: 120, systemImage: "music.note")
                    .frame(width: 46, height: 46)
                    .overlay {
                        if hoveringSong {
                            ZStack {
                                Color.black.opacity(0.45)
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                            .transition(.opacity)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                    .id(song.id)
                    .transition(.opacity)
                VStack(alignment: .leading, spacing: 1) {
                    Text(song.title)
                        .font(.system(size: 15, weight: .semibold))
                    if let artist = MusicPlayer.artist(of: song) {
                        Text(artist)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .id(song.id)
                .transition(.opacity)
            }
            .contentShape(Rectangle())
        }
        .help("Full Screen")
        .accessibilityLabel(nowPlayingLabel(song))
        .accessibilityHint("Opens Now Playing")
    }

    private var transport: some View {
        HStack(spacing: 6) {
            Button { music.previous() } label: { glyph("backward.fill", size: 17) }
                .accessibilityLabel("Previous")
            Button { if !music.isLoading { music.togglePlayPause() } } label: {
                Image(systemName: music.playPauseSymbol)
                    .font(.system(size: 24, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .loadingSpinner(music.isLoading)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .disabledWhileLoading(music.isLoading)
            .accessibilityLabel(music.playPauseTitle)
            Button { music.next() } label: { glyph("forward.fill", size: 17) }
                .accessibilityLabel("Next")
                .disabled(!music.canSkipForward)
        }
    }

    private var trailing: some View {
        HStack(spacing: 14) {
            Text(ItemText.clock(music.currentTime) + " / " + ItemText.clock(music.duration))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
                .accessibilityHidden(true)
            Button(action: stop) { glyph("stop.fill", size: 15) }
                .accessibilityLabel("Stop")
                .help("Stop and close")
        }
    }

    private func glyph(_ name: String, size: CGFloat) -> some View {
        Image(systemName: name)
            .font(.system(size: size, weight: .semibold))
            .frame(width: 36, height: 36)
            .contentShape(Rectangle())
    }

    private func stop() {
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35)) { music.stop() }
    }

    private func nowPlayingLabel(_ song: MediaItem) -> String {
        if let artist = MusicPlayer.artist(of: song) { return "Now Playing: \(song.title), \(artist)" }
        return "Now Playing: \(song.title)"
    }
}

/// The banner's progress: a full-width bar on its top edge that thickens under the pointer or a
/// drag. Drag or click along it to seek; VoiceOver adjusts it by 10 s.
private struct BannerTimeline: View {
    let music: MusicPlayer
    @State private var dragging: Double?
    @State private var hovering = false

    var body: some View {
        let duration = max(music.duration, 0.1)
        let time = dragging ?? music.currentTime
        let thick = hovering || dragging != nil
        GeometryReader { proxy in
            let fraction = min(1, max(0, time / duration))
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Palette.text.opacity(0.15))
                Rectangle().fill(Palette.text.opacity(0.85)).frame(width: proxy.size.width * fraction)
            }
            .frame(height: thick ? 5 : 3)
            .frame(maxHeight: .infinity, alignment: .top)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        dragging = min(1, max(0, drag.location.x / max(proxy.size.width, 1))) * duration
                    }
                    .onEnded { _ in
                        if let target = dragging { music.seek(to: target) }
                        dragging = nil
                    }
            )
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.15), value: thick)
        }
        // Taller than the bar: an easy target, without covering the row below much.
        .frame(height: 10)
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue(ItemText.spokenDuration(time))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: music.seek(to: min(duration, music.currentTime + 10))
            case .decrement: music.seek(to: max(0, music.currentTime - 10))
            @unknown default: break
            }
        }
    }
}
#endif
