import DesignSystem
import SwiftUI

extension View {
    /// A context menu that lifts a still copy of the item (`preview`, drawn `width` wide), not the
    /// item itself. iOS shows such a preview mid-screen with the menu below it. With the system's
    /// own preview the menu opens over the item, and near the top of the screen its first item lands
    /// where iOS holds touches for the status bar and Notification Center: a tap on it was dropped
    /// ("System gesture gate timed out").
    func stillPreviewMenu<Items: View, Preview: View>(width: CGFloat, @ViewBuilder items: () -> Items,
                                                      @ViewBuilder preview: () -> Preview) -> some View {
        contextMenu(menuItems: items) {
            StillPreview(width: width, content: preview())
        }
    }
}

/// Padded on the page's colour: the system rounds the preview's corners, which would otherwise cut
/// into a caption at the bottom edge.
private struct StillPreview<Content: View>: View {
    let width: CGFloat
    let content: Content
    @Environment(\.metrics) private var metrics

    var body: some View {
        content
            .frame(width: width)
            .padding(metrics.cardSpacing * 0.6)
            .background(Palette.background)
    }
}
