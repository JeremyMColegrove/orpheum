import AppCore
import DesignSystem
import SwiftUI

// Audio, subtitles and quality are native menus on glass buttons (the system draws them in
// Liquid Glass and follows the user's settings), as in Apple's own player. Mac and iPhone: one
// tracks button; Apple TV: separate Subtitles and Audio buttons above the timeline (swipe up to
// reach them). Everywhere: Quality and Sleep Timer menus. Subtitle timing and audio delay are in
// the Info panel (`PlayerPanel`), opening the same popup (`SyncPopup`).

/// Audio and subtitle tracks, with a checkmark on the current ones.
struct TracksMenu: View {
    let model: PlayerModel

    var body: some View {

        GlassMenu(round: true) {
            Section("Audio") { AudioPicker(model: model) }
            Section("Subtitles") { SubtitlePicker(model: model) }
        } label: {
            GlassIcon("Audio and subtitles", systemImage: "captions.bubble")
        }
        .help("Audio and Subtitles (A, S)")
    }
}

/// Apple TV: subtitles on their own round glass button, opening the system's compact glass menu
/// beside it (as in the TV app), so the picture stays in view while choosing.
///
/// The menus on Apple TV hold lists only, never a button: tvOS refreshes an open system menu
/// that holds a button while a video plays, and it flickered with focus jumping
/// (Quality, a list only, never did). Subtitle timing and audio delay are plain buttons in the
/// Info panel.
struct SubtitlesMenu: View {
    let model: PlayerModel

    var body: some View {
        GlassMenu(round: true) {
            Section("Subtitles") { SubtitlePicker(model: model) }
        } label: {
            GlassIcon("Subtitles", systemImage: model.subtitlesOff ? "captions.bubble" : "captions.bubble.fill")
        }
    }
}

/// Apple TV: the audio tracks, the same way.
struct AudioMenu: View {
    let model: PlayerModel

    var body: some View {
        GlassMenu(round: true) {
            Section("Audio") { AudioPicker(model: model) }
        } label: {
            GlassIcon("Audio", systemImage: "speaker.wave.2")
        }
    }
}

/// Quality (Auto, Original, the server's conversions), the same way, on every device.
struct QualityMenu: View {
    let model: PlayerModel

    var body: some View {

        GlassMenu(round: true) {
            Section("Quality") {
                Picker("Quality", selection: Binding(get: { model.selectedQualityOption }, set: { model.selectQualityOption($0) })) {
                    ForEach(model.qualityOptions) { Text(model.title(for: $0)).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        } label: {
            GlassIcon("Quality", systemImage: "gauge.with.dots.needle.67percent")
        }
    }
}

/// A sync offset as the player shows it: "+0.20 s".
enum SyncValue {
    static func text(_ value: Double) -> String { String(format: "%+.2f s", value) }

    /// One step earlier or later, kept to hundredths so repeated steps don't drift.
    static func step(_ value: Double, by step: Double) -> Double { ((value + step) * 100).rounded() / 100 }
}

/// The subtitle choices as an inline picker (a checkmark on the current one), for a menu.
private struct SubtitlePicker: View {
    let model: PlayerModel

    var body: some View {

        Picker("Subtitles", selection: Binding(
            get: { model.subtitlesOff ? nil : model.subtitleOptions.first(where: \.isSelected)?.id },
            set: { model.selectSubtitle($0) }
        )) {
            Text("Off").tag(String?.none)
            ForEach(model.subtitleOptions) { Text($0.title).tag(Optional($0.id)) }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }
}

private struct AudioPicker: View {
    let model: PlayerModel

    var body: some View {

        Picker("Audio", selection: Binding(
            get: { model.audioOptions.first(where: \.isSelected)?.id ?? "" },
            set: { model.selectAudio($0) }
        )) {
            ForEach(model.audioOptions) { Text($0.title).tag($0.id) }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }
}

/// Subtitle timing or audio delay: what's adjusted, by how much a step moves it.
enum SyncKind: Hashable {
    case subtitleTiming, audioDelay

    var title: String { self == .subtitleTiming ? "Subtitle Timing" : "Audio Delay" }
    var systemImage: String { self == .subtitleTiming ? "timer" : "waveform" }
    var step: Double { self == .subtitleTiming ? 0.1 : 0.05 }

    @MainActor func value(_ model: PlayerModel) -> Double {
        self == .subtitleTiming ? model.subtitleOffset : model.audioDelay
    }

    @MainActor func set(_ value: Double, on model: PlayerModel) {
        self == .subtitleTiming ? model.setSubtitleOffset(value) : model.setAudioDelay(value)
    }

    /// `value` one step earlier (−1) or later (+1).
    func stepped(_ value: Double, _ direction: Double) -> Double {
        SyncValue.step(value, by: direction * step)
    }
}

/// Subtitle timing or audio delay in a popup of its own at the top of the picture, the same on
/// every device, the controls put away under it. − and + step a draft (on the Mac the arrow keys
/// do too) and Reset puts it to zero; nothing changes in the player until Done applies it. Back,
/// Esc or a click on the picture closes it without a change.
struct SyncPopup: View {
    let model: PlayerModel
    let kind: SyncKind
    /// The value being chosen; the player's own is untouched until Done.
    @Binding var draft: Double
    var focus: FocusState<PlayerScreen.PlayerFocus?>.Binding
    let done: () -> Void
    let cancel: () -> Void
    @Environment(\.metrics) private var metrics

    var body: some View {

        let value = draft
        VStack(spacing: metrics.captionSize) {
            Text(kind.title)
                .font(.system(size: metrics.headlineSize, weight: .semibold))
            HStack(spacing: metrics.captionSize * 1.2) {
                Button { draft = kind.stepped(draft, -1) } label: { GlassIcon("Earlier", systemImage: "minus") }
                    .glassIconButton()
                    .focused(focus, equals: .syncEarlier)
                    .help("Earlier")
                valueText(value)
                    .accessibilityLabel(kind.title)
                    .accessibilityValue(SyncValue.text(value))
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: draft = kind.stepped(draft, 1)
                        case .decrement: draft = kind.stepped(draft, -1)
                        @unknown default: break
                        }
                    }
                Button { draft = kind.stepped(draft, 1) } label: { GlassIcon("Later", systemImage: "plus") }
                    .glassIconButton()
                    .focused(focus, equals: .syncLater)
                    .help("Later")
            }
            Text(note)
                .font(.system(size: metrics.captionSize - 3))
                .foregroundStyle(Palette.textTertiary)
            HStack(spacing: metrics.captionSize) {
                // Always there (never appearing or vanishing under focus), even at zero.
                Button("Reset") { draft = 0 }
                    .glassControl()
                    .glassButton()
                    .focused(focus, equals: .syncReset)
                Button("Done", action: done)
                    .glassControl()
                    .glassButton()
                    .focused(focus, equals: .syncDone)
            }
        }
        .foregroundStyle(Palette.text)
        .padding(metrics.captionSize * 1.6)
        .glassSurface(in: RoundedRectangle(cornerRadius: metrics.captionSize * 1.6, style: .continuous))
        // Back on the remote and Esc cancel it; iPhone has a tap on the picture.
        #if os(tvOS)
        .focusSection()
        .onExitCommand(perform: cancel)
        .onPlayPauseCommand { model.togglePlayPause() }
        #elseif os(macOS)
        .onExitCommand(perform: cancel)
        #endif
    }

    private func valueText(_ value: Double) -> some View {
        Text(SyncValue.text(value))
            .font(.system(size: metrics.titleSize, weight: .bold).monospacedDigit())
            .contentTransition(.numericText())
            .animation(.default, value: value)
            .frame(minWidth: metrics.titleSize * 4.2)
    }

    /// Where it stands now, while the draft differs; then what Done does.
    private var note: String {
        let current = kind.value(model)
        var parts = [draft == current ? "Earlier or later" : "Now \(SyncValue.text(current))"]
        parts.append(kind == .subtitleTiming ? "Done applies it, for this title" : "Done applies it")
        return parts.joined(separator: " · ")
    }
}

/// The sleep timer: Off, a length, or the end of this episode or film. The moon fills while one is
/// set, and the menu says when it ends.
struct SleepTimerMenu: View {
    let model: PlayerModel

    var body: some View {

        GlassMenu(round: true) {
            Section {
                Picker("Sleep Timer", selection: Binding(get: { model.sleepTimer }, set: { model.setSleepTimer($0) })) {
                    Text("Off").tag(PlayerModel.SleepTimer?.none)
                    ForEach(PlayerModel.SleepTimer.choices) { Text(title(for: $0)).tag(Optional($0)) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text(header)
            }
        } label: {
            GlassIcon("Sleep timer", systemImage: model.sleepTimer == nil ? "moon.zzz" : "moon.zzz.fill")
        }
        .help("Sleep Timer")
    }

    private var header: String {
        if let deadline = model.sleepDeadline {
            return "Sleep Timer · Stops at \(deadline.formatted(date: .omitted, time: .shortened))"
        }
        return "Sleep Timer"
    }

    private func title(for timer: PlayerModel.SleepTimer) -> String {
        switch timer {
        case let .minutes(minutes) where minutes >= 60 && minutes % 60 == 0: minutes == 60 ? "1 Hour" : "\(minutes / 60) Hours"
        case let .minutes(minutes) where minutes > 60: "\(minutes / 60) h \(minutes % 60) min"
        case let .minutes(minutes): "\(minutes) Minutes"
        case .endOfItem: model.endOfItemTitle
        }
    }
}
