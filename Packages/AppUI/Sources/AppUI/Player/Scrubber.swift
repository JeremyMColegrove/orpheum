import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// Where the scrub head is while the user scrubs (a swipe, a drag, a paused click), kept apart
/// from the player screen's own state: it moves up to 60 times a second, and only the views that
/// show the position (the timeline, the times) may be redrawn that often, never the whole player
/// with its menus and glass. The screen itself reads `isActive`, which changes only when a scrub
/// starts or ends.
@MainActor
@Observable
final class ScrubPosition {
    /// The scrub head's time; nil when not scrubbing.
    private(set) var time: TimeInterval?
    /// A scrub is in progress.
    private(set) var isActive = false
    /// When the head last moved (a swipe, a glide, a click while paused). Not observed.
    @ObservationIgnored private(set) var lastMoved = ContinuousClock.now

    func move(to time: TimeInterval?) {
        if time != nil { lastMoved = .now }
        if self.time != time { self.time = time }
        let active = time != nil
        if isActive != active { isActive = active }
    }
}

/// The timeline: progress, buffered range, chapter marks, a preview picture while scrubbing.
struct Scrubber: View {
    let model: PlayerModel
    let scrub: ScrubPosition
    let activity: () -> Void
    @State private var hoverTime: TimeInterval?
    @Environment(\.metrics) private var metrics

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let duration = max(model.duration, 1)
            let scrubTime = scrub.time
            let time = scrubTime ?? model.currentTime
            let fraction = min(1, max(0, time / duration))
            let bar = metrics.isTV ? 10.0 : 5.0
            ZStack(alignment: .leading) {
                // Chapters split the bar into segments with small gaps; hovering or scrubbing names
                // them. One path filled twice (the played part clipped to the position): no
                // offscreen compositing pass, since this redraws on every clock tick.
                let segments = ChapterSegments(starts: model.chapters.dropFirst().map { $0.start / duration },
                                               gap: metrics.isTV ? 4 : 3)
                segments.fill(Palette.text.opacity(0.3)).frame(height: bar)
                segments.fill(Palette.text).frame(height: bar)
                    .clipShape(LeadingFraction(fraction: fraction, minimum: bar))
                Circle()
                    .fill(Palette.text)
                    .frame(width: bar * (scrubTime == nil ? 2.4 : 3), height: bar * (scrubTime == nil ? 2.4 : 3))
                    .offset(x: width * fraction - bar * (scrubTime == nil ? 1.2 : 1.5))
                if let shown = scrubTime ?? hoverTime {
                    preview(at: shown, width: width, duration: duration)
                }
            }
            .frame(height: 28)
            .contentShape(Rectangle())
            #if os(macOS)
            .onContinuousHover { phase in
                switch phase {
                case let .active(location): hoverTime = min(1, max(0, location.x / width)) * duration
                case .ended: hoverTime = nil
                }
            }
            #endif
            #if !os(tvOS)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        activity()
                        scrub.move(to: min(1, max(0, value.location.x / width)) * duration)
                    }
                    .onEnded { value in
                        model.seek(to: min(1, max(0, value.location.x / width)) * duration)
                        // After the seek has started (main-actor tasks run in order), which shows its
                        // target at once: dropping the drag position now would flash the old time.
                        Task { scrub.move(to: nil) }
                    }
            )
            #endif
        }
        .frame(height: 28)
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(ItemText.spokenDuration(model.currentTime)) of \(ItemText.spokenDuration(model.duration))")
        .accessibilityAdjustableAction { direction in
            model.seek(by: direction == .increment ? 10 : -10)
        }
    }

    @ViewBuilder
    private func preview(at time: TimeInterval, width: CGFloat, duration: TimeInterval) -> some View {
        let x = width * min(1, max(0, time / duration))
        let size = previewSize
        if let image = model.previewImage(at: time) {
            VStack(spacing: 6) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size.width, height: size.height)
                    .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius * 0.8))
                    .overlay(RoundedRectangle(cornerRadius: metrics.cardRadius * 0.8).strokeBorder(Palette.text, lineWidth: metrics.isTV ? 3 : 1.5))
                timeLabel(time)
            }
            .fixedSize()
            .frame(width: size.width)
            .offset(x: min(max(0, x - size.width / 2), max(0, width - size.width)), y: -(size.height + 40) / 2 - 18)
        } else {
            // Centred over the pointer in a fixed slot, since the chapter name makes its width vary.
            timeLabel(time)
                .fixedSize()
                .frame(width: 280)
                .offset(x: min(max(0, x - 140), max(0, width - 280)), y: -30)
        }
    }

    private var previewSize: CGSize {
        let width: CGFloat = metrics.isTV ? 320 : metrics.layout == .regular ? 240 : 180
        return CGSize(width: width, height: (width * 9 / 16).rounded())
    }

    /// The time, with the chapter it falls in: its name, or "Chapter 3" when the file has none.
    private func timeLabel(_ time: TimeInterval) -> some View {
        Text(label(at: time))
            .font(.system(size: metrics.captionSize - 1, weight: .semibold).monospacedDigit())
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Palette.scrim, in: RoundedRectangle(cornerRadius: 6))
    }

    private func label(at time: TimeInterval) -> String {
        guard model.chapters.count > 1, let chapter = model.chapters.last(where: { $0.start <= time }) else {
            return ItemText.clock(time)
        }
        let name = chapter.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Chapter \(chapter.index)"
        return "\(name) · \(ItemText.clock(time))"
    }
}

/// The timeline bar cut into chapter segments: capsule ends, split by small gaps at each chapter
/// start (fractions of the bar's width).
private struct ChapterSegments: Shape {
    let starts: [Double]
    let gap: CGFloat

    func path(in rect: CGRect) -> Path {
        var edges: [Double] = []
        for edge in [0] + starts.map({ min(1, max(0, $0)) }).sorted() + [1] where edges.last != edge {
            edges.append(edge)
        }
        let radius = rect.height / 2
        var path = Path()
        for (start, end) in zip(edges, edges.dropFirst()) {
            let left = rect.minX + rect.width * start + (start > 0 ? gap / 2 : 0)
            let right = rect.minX + rect.width * end - (end < 1 ? gap / 2 : 0)
            guard right > left else { continue }
            // Rounded only at the bar's two ends, as the capsule it replaces.
            let segment = CGRect(x: left, y: rect.minY, width: right - left, height: rect.height)
            let corner = min(radius, segment.width / 2)
            path.addRoundedRect(in: segment, cornerRadii: RectangleCornerRadii(
                topLeading: start == 0 ? corner : 0, bottomLeading: start == 0 ? corner : 0,
                bottomTrailing: end == 1 ? corner : 0, topTrailing: end == 1 ? corner : 0))
        }
        return path
    }
}

/// The leading `fraction` of a rect's width (at least `minimum`): the played part of the bar.
private struct LeadingFraction: Shape {
    var fraction: Double
    let minimum: CGFloat

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY, width: max(minimum, rect.width * fraction), height: rect.height))
    }
}
