import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// A full-screen state: icon, plain-language title, one sentence, and actions (unreachable
/// server, no libraries, nothing found, errors).
public struct StatusPanel<Actions: View>: View {
    let systemImage: String
    let title: String
    let message: String?
    let actions: Actions
    @Environment(\.metrics) private var metrics

    public init(systemImage: String, title: String, message: String?, @ViewBuilder actions: () -> Actions) {
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.actions = actions()
    }

    public var body: some View {
        VStack(spacing: metrics.bodySize) {
            Image(systemName: systemImage)
                .font(.system(size: metrics.titleSize * 0.9, weight: .regular))
                .foregroundStyle(Palette.text)
                .frame(width: metrics.titleSize * 2.3, height: metrics.titleSize * 2.3)
                .background(Palette.raised, in: Circle())
                .accessibilityHidden(true)
            Text(title)
                .textRole(.title)
                .foregroundStyle(Palette.text)
                .multilineTextAlignment(.center)
            if let message {
                Text(message)
                    .textRole(.body)
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: metrics.heroTextWidth)
            }
            VStack(spacing: metrics.cardSpacing * 0.6) { actions }
                .frame(maxWidth: metrics.layout == .compact ? .infinity : metrics.heroTextWidth * 0.6)
                .padding(.top, metrics.bodySize * 0.6)
        }
        .padding(metrics.screenMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

public extension StatusPanel where Actions == EmptyView {
    init(systemImage: String, title: String, message: String?) {
        self.init(systemImage: systemImage, title: title, message: message) { EmptyView() }
    }
}

/// A screen or section that couldn't load: the error's title, message and code, and Try Again.
/// Used instead of an empty state, so a failure never looks like "nothing here".
public struct ErrorPanel: View {
    let error: AlertContent
    let retry: (@MainActor () -> Void)?

    public init(_ error: AlertContent, retry: (@MainActor () -> Void)? = nil) {
        self.error = error
        self.retry = retry
    }

    public var body: some View {
        StatusPanel(systemImage: "exclamationmark.triangle", title: error.title, message: error.displayMessage) {
            if let retry {
                Button(error.retryTitle ?? "Try Again") { retry() }
                    .actionButton(.primary, fillsWidth: true)
            }
        }
    }
}

/// One line saying a section couldn't load, with Try Again: for part of a screen (a season's
/// episodes, a refresh that failed while saved data stays on screen).
public struct InlineErrorRow: View {
    let message: String
    let retry: (@MainActor () -> Void)?
    @Environment(\.metrics) private var metrics

    public init(_ message: String, retry: (@MainActor () -> Void)? = nil) {
        self.message = message
        self.retry = retry
    }

    public var body: some View {
        HStack(spacing: metrics.cardSpacing * 0.6) {
            Label(message, systemImage: "exclamationmark.triangle")
                .textRole(.body)
                .foregroundStyle(Palette.textSecondary)
            if let retry {
                Button("Try Again") { retry() }
                    .actionButton(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A spinner in the app's style, with an optional caption.
public struct LoadingView: View {
    let caption: String?
    @Environment(\.metrics) private var metrics

    public init(_ caption: String? = nil) {
        self.caption = caption
    }

    public var body: some View {
        VStack(spacing: metrics.bodySize) {
            ProgressView().tint(Palette.text)
                #if !os(tvOS)
                .controlSize(.large)
                #endif
            if let caption {
                Text(caption).textRole(.body).foregroundStyle(Palette.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A thin determinate bar (first sync).
public struct ProgressBar: View {
    let fraction: Double?
    @Environment(\.metrics) private var metrics

    /// nil: indeterminate (a moving highlight).
    public init(_ fraction: Double?) {
        self.fraction = fraction
    }

    public var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.raised)
                if let fraction {
                    Capsule().fill(Palette.accent)
                        .frame(width: max(8, geometry.size.width * min(1, max(0, fraction))))
                        .animation(.easeOut(duration: 0.4), value: fraction)
                } else {
                    TimelineView(.animation) { context in
                        let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                        Capsule().fill(Palette.accent)
                            .frame(width: geometry.size.width * 0.3)
                            .offset(x: (geometry.size.width * 1.3) * phase - geometry.size.width * 0.3)
                    }
                    // Fill the track before clipping: on its own the timeline is only as wide
                    // as the highlight, so the clip would hide the sweep past the first 30%.
                    .frame(width: geometry.size.width, alignment: .leading)
                    .clipShape(Capsule())
                }
            }
        }
        .frame(height: metrics.layout == .tv ? 8 : 5)
        .accessibilityElement()
        .accessibilityLabel(fraction.map { "\(Int(($0 * 100).rounded())) percent" } ?? "In progress")
    }
}

/// One line of a checklist: a state mark, a name, and a status on the right (setup screen).
public struct StatusRow: View {
    public enum State: Sendable {
        case done, working, waiting, failed
    }

    let state: State
    let title: String
    let detail: String?
    @Environment(\.metrics) private var metrics

    public init(_ state: State, title: String, detail: String?) {
        self.state = state
        self.title = title
        self.detail = detail
    }

    public var body: some View {
        HStack(spacing: metrics.bodySize * 0.7) {
            mark.frame(width: metrics.bodySize * 1.1, height: metrics.bodySize * 1.1)
            Text(title)
                .font(.system(size: metrics.bodySize, weight: .semibold))
                .foregroundStyle(state == .waiting ? Palette.textSecondary : Palette.text)
                .lineLimit(1)
            Spacer(minLength: 12)
            if let detail {
                Text(detail)
                    .textRole(.body)
                    .foregroundStyle(state == .failed ? Palette.error : Palette.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, metrics.bodySize)
        .padding(.vertical, metrics.bodySize * 0.75)
        .background(Palette.surface)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var mark: some View {
        switch state {
        case .done:
            Image(systemName: "checkmark.circle.fill").resizable().foregroundStyle(Palette.background, Palette.success)
        case .working:
            ProgressView().tint(Palette.accent)
        case .waiting:
            Circle().strokeBorder(Palette.raised, lineWidth: 3)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").resizable().foregroundStyle(Palette.background, Palette.error)
        }
    }
}

/// A QR code for `text`, drawn crisp at any size, dark on a light card.
public struct QRCodeView: View {
    let text: String
    @State private var image: CGImage?

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28).fill(Palette.text)
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.none)
                    .aspectRatio(1, contentMode: .fit)
                    .padding(32)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .task(id: text) { image = Self.makeImage(text) }
    }

    static func makeImage(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        // Dark modules on transparent, so the card's colour shows through.
        let colored = output.applyingFilter("CIFalseColor", parameters: [
            "inputColor0": Palette.qrModules,
            "inputColor1": CIColor.clear,
        ])
        return CIContext().createCGImage(colored, from: colored.extent)
    }
}

/// Four PIN dots, filled as digits are entered.
public struct PinDots: View {
    let count: Int
    let length: Int
    @Environment(\.metrics) private var metrics

    public init(count: Int, length: Int = 4) {
        self.count = count
        self.length = length
    }

    public var body: some View {
        HStack(spacing: metrics.bodySize * 0.75) {
            ForEach(0..<length, id: \.self) { index in
                Circle()
                    .fill(index < count ? Palette.text : .clear)
                    .overlay(Circle().strokeBorder(index < count ? Palette.text : Palette.textTertiary, lineWidth: 2))
                    .frame(width: metrics.bodySize * 0.75, height: metrics.bodySize * 0.75)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("\(count) of \(length) digits entered")
    }
}

/// Digit keys for a PIN: one row on TV (like the tvOS keyboard), a phone keypad elsewhere.
public struct PinPad: View {
    let onDigit: (Int) -> Void
    let onDelete: () -> Void
    @Environment(\.metrics) private var metrics

    public init(onDigit: @escaping (Int) -> Void, onDelete: @escaping () -> Void) {
        self.onDigit = onDigit
        self.onDelete = onDelete
    }

    public var body: some View {
        if metrics.layout == .tv {
            HStack(spacing: 14) {
                ForEach([1, 2, 3, 4, 5, 6, 7, 8, 9, 0], id: \.self) { digit in key("\(digit)") { onDigit(digit) } }
                key("⌫", label: "Delete", action: onDelete)
            }
            .focusGroup()
        } else {
            Grid(horizontalSpacing: 14, verticalSpacing: 14) {
                ForEach([[1, 2, 3], [4, 5, 6], [7, 8, 9]], id: \.self) { row in
                    GridRow { ForEach(row, id: \.self) { digit in key("\(digit)") { onDigit(digit) } } }
                }
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    key("0") { onDigit(0) }
                    key("⌫", label: "Delete", action: onDelete)
                }
            }
            .frame(maxWidth: 320)
        }
    }

    private func key(_ text: String, label: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).frame(maxWidth: .infinity)
        }
        .actionButton(.secondary, fillsWidth: true)
        .accessibilityLabel(label ?? text)
    }
}
