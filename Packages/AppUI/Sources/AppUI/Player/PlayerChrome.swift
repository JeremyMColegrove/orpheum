import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// Apple-style chrome: each control its own Liquid Glass button (no card behind them), the
/// timeline on a soft shade. Audio, subtitles and quality are native menus (glass by themselves).
/// iPhone adds glass transport buttons in the middle. Apple TV: the TV app's minimal bar (the
/// remote and the swipe-down panel do the rest).
struct PlayerChrome: View {
    @Bindable var model: PlayerModel
    /// Read only by the timeline (its scrub head and badge), never by this body: the chrome with
    /// its menus and glass isn't rebuilt on every scrub movement.
    let scrub: ScrubPosition
    let isMini: Bool
    var focus: FocusState<PlayerScreen.PlayerFocus?>.Binding
    let activity: () -> Void
    let openPanel: (PlayerPanel.Tab) -> Void
    let leaveOptions: () -> Void
    @Environment(\.metrics) private var metrics

    var body: some View {

        ZStack {
            if isMini {
                // Picture in Picture: a soft dim and the three transport buttons, nothing else.
                Palette.videoBackground.opacity(0.3)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                centerTransport
            } else {
                VStack(spacing: 0) {
                    top
                    Spacer(minLength: 0)
                    bottom
                }
                if metrics.layout == .compact {
                    centerTransport
                }
            }
        }
        .foregroundStyle(Palette.text)
    }

    // MARK: Top

    private var top: some View {
        HStack(alignment: .center, spacing: 12) {
            if !metrics.isTV {
                // A plain back arrow (like Netflix), not a glass button: it reads as "back to
                // where you were" and sits with the title as one heading.
                Button { model.close() } label: {
                    Label("Back", systemImage: "arrow.left")
                        .labelStyle(.iconOnly)
                        .font(.system(size: metrics.titleSize * 0.75, weight: .semibold))
                        .frame(width: metrics.titleSize * 1.1, height: metrics.titleSize * 1.1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close player")
                .help("Back (Esc)")
            }
            VStack(alignment: .leading, spacing: 1) {
                if model.item?.type == .episode {
                    Text(model.title).font(.system(size: metrics.captionSize, weight: .semibold)).foregroundStyle(Palette.textSecondary)
                    Text(model.subtitle ?? "").font(.system(size: metrics.titleSize * 0.7, weight: .bold))
                } else {
                    Text(model.title).font(.system(size: metrics.titleSize * 0.7, weight: .bold))
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        // The same row as the tab bar on every other page: same height, same distance from the
        // window's top edge, at the screen margin.
        .frame(minHeight: PlatformActions.topRowHeight)
        .padding(.horizontal, metrics.screenMargin)
        .padding(.top, PlatformActions.hasWindows ? PlatformActions.topRowInset : metrics.screenMarginVertical)
        .padding(.bottom, metrics.rowSpacing)
        .background(LinearGradient(colors: [Palette.videoBackground.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom).ignoresSafeArea().allowsHitTesting(false))
        .macWindowTop()
    }

    // MARK: Bottom

    @ViewBuilder
    private var bottom: some View {
        switch metrics.layout {
        case .tv:
            VStack(spacing: metrics.captionSize * 0.7) {
                #if os(tvOS)
                TVTrackButtons(model: model, focus: focus, leave: leaveOptions)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                #endif
                // The timeline and clock tick in hosts of their own (`IsolatedLayer`): the menus just
                // above must not be re-synced by every tick.
                IsolatedLayer { Scrubber(model: model, scrub: scrub, activity: activity).foregroundStyle(Palette.text) }
                IsolatedLayer { TVTimesRow(model: model).foregroundStyle(Palette.text) }
                Label(model.item?.type == .episode
                      ? "Swipe up for subtitles, audio, quality and sleep timer, down for info, episodes and timing"
                      : "Swipe up for subtitles, audio, quality and sleep timer, down for info and timing",
                      systemImage: "chevron.up.chevron.down")
                    .font(.system(size: metrics.captionSize - 3))
                    .foregroundStyle(Palette.textTertiary)
            }
            .padding(.horizontal, metrics.screenMargin)
            .padding(.bottom, metrics.screenMarginVertical)
            .padding(.top, metrics.rowSpacing * 2)
            .background(LinearGradient(colors: [.clear, Palette.videoBackground.opacity(0.75)], startPoint: .top, endPoint: .bottom).ignoresSafeArea().allowsHitTesting(false))
        case .regular:
            VStack(spacing: 14) {
                IsolatedLayer {
                    HStack(spacing: 14) {
                        PositionText(model: model, kind: .elapsed).fontWeight(.semibold)
                        Scrubber(model: model, scrub: scrub, activity: activity)
                        PositionText(model: model, kind: .remaining).fontWeight(.semibold)
                    }
                    .font(.system(size: metrics.captionSize).monospacedDigit())
                    .foregroundStyle(Palette.text)
                }
                HStack(spacing: 12) {
                    GlassGroup(spacing: 12) {
                        HStack(spacing: 12) { transportButtons }
                    }
                    detailsText
                        .padding(.leading, 6)
                    Spacer(minLength: 0)
                    GlassGroup(spacing: 12) {
                        HStack(spacing: 12) { optionButtons }
                    }
                }
            }
            .padding(.horizontal, metrics.screenMargin)
            .padding(.bottom, metrics.screenMarginVertical)
            .padding(.top, metrics.rowSpacing * 2)
            .background(LinearGradient(colors: [.clear, Palette.videoBackground.opacity(0.65)], startPoint: .top, endPoint: .bottom).ignoresSafeArea().allowsHitTesting(false))
        case .compact:
            VStack(spacing: 10) {
                HStack {
                    detailsText
                    Spacer(minLength: 0)
                    GlassGroup(spacing: 10) {
                        HStack(spacing: 10) { optionButtons }
                    }
                }
                IsolatedLayer { Scrubber(model: model, scrub: scrub, activity: activity).foregroundStyle(Palette.text) }
                IsolatedLayer {
                    HStack {
                        PositionText(model: model, kind: .elapsed)
                        Spacer()
                        PositionText(model: model, kind: .remaining)
                    }
                    .font(.system(size: metrics.captionSize, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Palette.text)
                }
            }
            .padding(.horizontal, metrics.screenMargin)
            .padding(.bottom, metrics.screenMarginVertical)
            .padding(.top, metrics.rowSpacing * 2)
            .background(LinearGradient(colors: [.clear, Palette.videoBackground.opacity(0.6)], startPoint: .top, endPoint: .bottom).ignoresSafeArea().allowsHitTesting(false))
        }
    }

    /// Chapter and "Ends at", one quiet line.
    private var detailsText: some View {
        IsolatedLayer {
            PositionText(model: model, kind: .details)
                .font(.system(size: metrics.captionSize, weight: .medium).monospacedDigit())
                .foregroundStyle(Palette.text)
                .lineLimit(1)
                // All the width there is, decided once: the line changes length as it plays.
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var transportButtons: some View {
        Button { model.seek(by: -10) } label: { GlassIcon("Back 10 seconds", systemImage: "gobackward.10") }
            .glassIconButton()
            .help("Back 10 seconds (←)")
        Button { model.togglePlayPause() } label: {
            GlassIcon(model.isPlaying ? "Pause" : "Play", systemImage: model.isPlaying ? "pause.fill" : "play.fill", large: true)
        }
        .glassIconButton()
        .help("Play/Pause (Space)")
        Button { model.seek(by: 10) } label: { GlassIcon("Forward 10 seconds", systemImage: "goforward.10") }
            .glassIconButton()
            .help("Forward 10 seconds (→)")
    }

    @ViewBuilder
    private var optionButtons: some View {
        // The Info panel (and Episodes, for a show), with subtitle timing and audio delay.
        Button { openPanel(model.item?.type == .episode ? .episodes : .info) } label: {
            GlassIcon(model.item?.type == .episode ? "Info and Episodes" : "Info", systemImage: "rectangle.stack")
        }
        .glassIconButton()
        .help(model.item?.type == .episode ? "Info and Episodes (↓)" : "Info (↓)")
        TracksMenu(model: model)
        if !model.qualityOptions.isEmpty {
            QualityMenu(model: model)
        }
        SleepTimerMenu(model: model)
        #if DEBUG
        // Playback stats are for development only.
        Button { model.showsStats.toggle() } label: {
            GlassIcon(model.showsStats ? "Hide stats" : "Show stats", systemImage: model.showsStats ? "info.circle.fill" : "info.circle")
        }
        .glassIconButton()
        .help("Stats (I)")
        #endif
        if PlatformActions.hasWindows {
            Button { PlatformActions.toggleFullScreen() } label: {
                GlassIcon("Toggle full screen", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            .glassIconButton()
            .help("Full Screen (F)")
        }
    }

    /// iPhone and small windows: back 10, play/pause, forward 10 in glass, in the middle of the picture.
    private var centerTransport: some View {
        let spacing: CGFloat = isMini ? 18 : 28
        return GlassGroup(spacing: spacing) {
            HStack(spacing: spacing) { transportButtons }
        }
    }
}
