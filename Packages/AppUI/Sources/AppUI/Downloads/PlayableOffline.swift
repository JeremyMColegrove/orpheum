import DesignSystem
import SwiftUI

extension View {
    /// Dims and turns off a control that plays a title when it can't play now (not downloaded, and
    /// its server can't be reached), saying why to VoiceOver.
    func playableOffline(_ playable: Bool) -> some View {
        opacity(playable ? 1 : Theme.unavailableOpacity)
            .disabled(!playable)
            .accessibilityHint(playable ? Text("") : Text("Not downloaded, and its server can't be reached."))
    }
}
