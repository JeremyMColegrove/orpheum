import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// Skip Intro/Credits, the next-episode card, the lower-quality offer, the "skipped" note.
struct PlayerPrompts: View {
    let model: PlayerModel
    let chromeVisible: Bool
    var focus: FocusState<PlayerScreen.PlayerFocus?>.Binding
    @Environment(\.metrics) private var metrics

    var body: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                Group {
                    if model.showsSleepWarning {
                        SleepWarningCard(model: model)
                            .focused(focus, equals: .prompt)
                    } else if let lower = model.qualitySuggestion {
                        PromptCard {
                            Text("Playback keeps pausing to load").textRole(.headline)
                            Text("Switch to \(PlayerModel.qualityTitle(lower))? The server converts the file to fit your connection.")
                                .textRole(.caption).foregroundStyle(Palette.textSecondary)
                            HStack {
                                Button("Switch") { model.selectQuality(lower) }
                                    .glassButton()
                                    .focused(focus, equals: .prompt)
                                    .defaultAction()
                                Button("Keep Original", action: model.dismissQualitySuggestion)
                                    .glassButton()
                            }
                            Text("Keep Original stops this offer. Change it in Settings → Playback.")
                                .textRole(.caption).foregroundStyle(Palette.textSecondary)
                        }
                    } else if let next = model.nextUp {
                        NextUpCard(model: model, item: next)
                            .focused(focus, equals: .prompt)
                    } else if let skipped = model.autoSkippedTitle {
                        HStack(spacing: 12) {
                            Text(skipped).textRole(.caption).fontWeight(.medium)
                            Button("Watch", action: model.watchSkipped)
                                .glassButton()
                                .focused(focus, equals: .prompt)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .glassSurface(in: Capsule())
                    } else if let skip = model.skipTitle {
                        Button { model.skip() } label: {
                            Label(skip, systemImage: "forward.end.fill")
                                .font(.system(size: metrics.headlineSize, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                        }
                        .glassButton()
                        .controlSize(.large)
                        .focused(focus, equals: .prompt)
                        .defaultAction()
                    }
                }
                .transition(.opacity)
            }
            .padding(.trailing, metrics.screenMargin)
            .padding(.bottom, chromeVisible ? promptLift : metrics.screenMarginVertical * 1.5)
        }
        .animation(.easeInOut(duration: 0.25), value: model.skipTitle)
        .animation(Motion.chromeFade, value: chromeVisible)
        // VoiceOver: a prompt appearing is said aloud (it appears without focus moving to it).
        .onChange(of: announcement) { _, text in
            if let text { AccessibilityNotification.Announcement(text).post() }
        }
        #if os(tvOS)
        // A prompt takes focus as it appears, so one click skips (Netflix).
        // Only from the video itself: never out of the Subtitles or Audio buttons or their menus.
        .onChange(of: model.skipTitle ?? model.nextUp?.title) { _, title in
            if title != nil, focus.wrappedValue == .surface { focus.wrappedValue = .prompt }
        }
        // The sleep prompt too, so one click keeps watching.
        .onChange(of: model.showsSleepWarning) { _, shows in
            if shows, focus.wrappedValue == .surface { focus.wrappedValue = .prompt }
        }
        #endif
    }

    /// What VoiceOver says when the prompt showing changes (nil: none showing). Same order as `body`.
    private var announcement: String? {
        if model.showsSleepWarning { return "Sleep timer: playback stops soon. Keep Watching is available." }
        if model.qualitySuggestion != nil { return "Playback keeps pausing to load. A lower quality is offered." }
        if let next = model.nextUp { return "Next episode: \(ItemText.episodeLabel(next, includeTitle: true))" }
        if let skipped = model.autoSkippedTitle { return skipped }
        if let skip = model.skipTitle { return "\(skip) available" }
        return nil
    }

    /// Above the controls while they show (on Apple TV, above the Subtitles and Audio buttons too).
    private var promptLift: CGFloat {
        metrics.isTV
            ? metrics.rowSpacing * 4.4 + metrics.iconButtonSize * 1.4 + metrics.captionSize
            : metrics.rowSpacing * 4.2
    }
}

/// The sleep timer's last minute: a countdown (or "when this episode ends") and Keep Watching,
/// which turns the timer off.
struct SleepWarningCard: View {
    let model: PlayerModel

    var body: some View {
        PromptCard {
            Label("Sleep Timer", systemImage: "moon.zzz.fill").textRole(.headline)
            Group {
                if let deadline = model.sleepDeadline {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("Stopping in \(ItemText.clock(max(0, deadline.timeIntervalSince(context.date)).rounded(.up)))")
                    }
                } else {
                    Text(model.item?.type == .episode ? "Stopping when this episode ends" : "Stopping when the movie ends")
                }
            }
            .textRole(.caption)
            .monospacedDigit()
            .foregroundStyle(Palette.textSecondary)
            Button { model.setSleepTimer(nil) } label: { Label("Keep Watching", systemImage: "play.fill") }
                .glassButton()
                .defaultAction()
        }
    }
}

struct PromptCard<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.metrics) private var metrics

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(metrics.captionSize)
            .frame(maxWidth: metrics.isTV ? 520 : 320, alignment: .leading)
            .glassSurface(in: RoundedRectangle(cornerRadius: metrics.cardRadius * 2))
    }
}

/// The next episode with its still, a countdown bar and Play Now.
struct NextUpCard: View {
    let model: PlayerModel
    let item: MediaItem
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        HStack(spacing: 0) {
            // Takes the text's height (fixedSize below), never its own: the still is cropped to it.
            Color.clear
                .frame(width: metrics.isTV ? 260 : 120)
                .frame(maxHeight: .infinity)
                .overlay {
                    RemoteImage(url: library.imageURL(item.primaryImage, serverID: item.id.serverID, width: metrics.pixels(520), height: metrics.pixels(292)),
                                maxPixelSize: metrics.pixels(520), systemImage: "tv")
                }
                .clipped()
            VStack(alignment: .leading, spacing: metrics.captionSize * 0.5) {
                Text(model.nextUpCountdown.map { "Next episode in \($0)" } ?? "Next episode")
                    .font(.system(size: metrics.captionSize - 2, weight: .bold))
                    .textCase(.uppercase)
                    .foregroundStyle(Palette.textSecondary)
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: true))
                    .animation(.default, value: model.nextUpCountdown)
                Text(ItemText.episodeLabel(item, includeTitle: true)).textRole(.headline).lineLimit(2)
                if let countdown = model.nextUpCountdown {
                    ProgressView(value: 1 - Double(countdown) / Double(max(1, AppSettings.nextUpCountdown)))
                        .tint(Palette.text)
                }
                HStack(spacing: 8) {
                    Button { model.playNext() } label: { Label("Play Now", systemImage: "play.fill") }
                        .glassButton()
                        .defaultAction()
                    Button("Dismiss", action: model.dismissNextUp)
                        .glassButton()
                }
            }
            .padding(metrics.captionSize * 0.8)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: metrics.isTV ? 720 : metrics.layout == .regular ? 400 : 320)
        .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius * 2))
        .glassSurface(in: RoundedRectangle(cornerRadius: metrics.cardRadius * 2))
        .focusGroup()
    }
}
