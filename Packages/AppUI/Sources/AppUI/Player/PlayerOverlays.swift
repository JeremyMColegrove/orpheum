import AppCore
import DesignSystem
import MediaCore
import SwiftUI

struct StatsOverlay: View {
    let lines: [PlayerModel.StatsLine]
    @Environment(\.metrics) private var metrics

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
            ForEach(lines) { line in
                GridRow {
                    Text(line.label).foregroundStyle(Palette.textSecondary)
                    Text(line.value)
                        #if !os(tvOS)
                        .textSelection(.enabled)
                        #endif
                }
            }
        }
        .font(.system(size: metrics.captionSize - 1).monospaced())
        .foregroundStyle(Palette.text)
        .padding(14)
        .frame(maxWidth: metrics.layout == .tv ? 1000 : 560, alignment: .leading)
        .glassSurface(in: RoundedRectangle(cornerRadius: 14))
    }
}

struct PlayerFailureView: View {
    let alert: AlertContent
    let retry: () -> Void
    let close: () -> Void

    var body: some View {
        StatusPanel(systemImage: "exclamationmark.triangle", title: alert.title, message: alert.displayMessage) {
            if let retryTitle = alert.retryTitle {
                Button(retryTitle, action: retry)
                    .glassButton()
                    .defaultAction()
            }
            Button("Close", action: close)
                .glassButton()
        }
        .background(Palette.videoBackground.opacity(0.6))
    }
}
