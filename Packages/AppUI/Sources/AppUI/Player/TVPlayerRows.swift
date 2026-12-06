import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// Apple TV: current time, chapter, "Ends at", time left. Its own view, so the chrome around it
/// (and the menus in it) isn't rebuilt on every clock tick. Always the playing position: while
/// scrubbing only the scrub head and its badge move, these change once the click lands.
struct TVTimesRow: View {
    let model: PlayerModel
    @Environment(\.metrics) private var metrics

    var body: some View {

        let position = model.currentTime
        HStack(spacing: metrics.cardSpacing) {
            Text(ItemText.clock(position)).fontWeight(.semibold)
            if let chapter = model.chapters.last(where: { $0.start <= position })?.title, !chapter.isEmpty {
                Text(chapter).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let endsAt = ItemText.endsAt(position: position, duration: model.duration) {
                Text(endsAt)
            }
            Text("−" + ItemText.clock(max(0, model.duration - position))).fontWeight(.semibold)
        }
        .font(.system(size: metrics.captionSize).monospacedDigit())
    }
}

/// Mac and iPhone: one piece of the position as text (elapsed, time left, or chapter and "Ends
/// at"), each its own view for the same reasons as `TVTimesRow` (the playing position, not a drag's).
struct PositionText: View {
    enum Kind { case elapsed, remaining, details }

    let model: PlayerModel
    let kind: Kind

    var body: some View {

        let position = model.currentTime
        switch kind {
        case .elapsed:
            Text(ItemText.clock(position))
        case .remaining:
            Text("−" + ItemText.clock(max(0, model.duration - position)))
        case .details:
            let chapter = model.chapters.last { $0.start <= position }?.title
            Text([chapter?.isEmpty == false ? chapter : nil, ItemText.endsAt(position: position, duration: model.duration)]
                .compactMap(\.self).joined(separator: "  ·  "))
        }
    }
}

#if os(tvOS)
/// Apple TV: one row of round glass buttons above the timeline. At the right, Subtitles, Audio,
/// Quality and Sleep Timer, each opening the system's compact glass menu beside it (as in the TV
/// app), over the picture rather than covering it. (Subtitle timing and audio delay are in the
/// Info panel, as on every device.) Down or Back returns to the video; play/pause still works here.
struct TVTrackButtons: View {
    let model: PlayerModel
    var focus: FocusState<PlayerScreen.PlayerFocus?>.Binding
    let leave: () -> Void

    var body: some View {

        HStack(spacing: 20) {
            Spacer(minLength: 0)
            // Right: the track menus, lists only.
            GlassGroup(spacing: 20) {
                HStack(spacing: 20) {
                    SubtitlesMenu(model: model)
                        .focused(focus, equals: .subtitles)
                    if !model.audioOptions.isEmpty {
                        AudioMenu(model: model)
                            .focused(focus, equals: .audio)
                    }
                    if !model.qualityOptions.isEmpty {
                        QualityMenu(model: model)
                            .focused(focus, equals: .quality)
                    }
                    SleepTimerMenu(model: model)
                        .focused(focus, equals: .sleep)
                }
            }
        }
        .focusSection()
        .onMoveCommand { if $0 == .down { leave() } }
        .onExitCommand(perform: leave)
        .onPlayPauseCommand { model.togglePlayPause() }
    }
}
#endif
