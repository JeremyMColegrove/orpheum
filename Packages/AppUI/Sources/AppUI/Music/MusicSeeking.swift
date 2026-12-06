import AppCore
import SwiftUI

extension View {
    #if !os(tvOS)
    /// Drag or click along a bar `width` wide to seek: `dragging` holds the target until release.
    func dragToSeek(_ music: MusicPlayer, width: CGFloat, dragging: Binding<Double?>) -> some View {
        gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    dragging.wrappedValue = min(1, max(0, drag.location.x / max(width, 1))) * max(music.duration, 0.1)
                }
                .onEnded { _ in
                    if let target = dragging.wrappedValue { music.seek(to: target) }
                    dragging.wrappedValue = nil
                }
        )
    }
    #endif

    /// VoiceOver for a song's time bar: the position, adjusted by 10 s.
    func seekAccessibility(_ music: MusicPlayer, time: TimeInterval) -> some View {
        accessibilityElement()
            .accessibilityLabel("Position")
            .accessibilityValue(ItemText.spokenDuration(time))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: music.seek(to: min(max(music.duration, 0.1), music.currentTime + 10))
                case .decrement: music.seek(to: max(0, music.currentTime - 10))
                @unknown default: break
                }
            }
    }
}
