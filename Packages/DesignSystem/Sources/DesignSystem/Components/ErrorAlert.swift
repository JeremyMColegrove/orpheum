import SwiftUI

/// What an error alert says. Built by AppCore from typed errors; shown with `.errorAlert(_:)`.
public struct AlertContent: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let title: String
    public let message: String
    /// Shown as an extra button when the caller passes a retry action.
    public let retryTitle: String?
    /// A short, stable code for the failure ("M-OFFLINE"), shown under the message so a user's
    /// report can be matched to it (and to the diagnostics log). Nil for refusals that explain
    /// themselves, such as a playlist rule.
    public let code: String?

    public init(title: String, message: String, retryTitle: String? = nil, code: String? = nil) {
        self.title = title
        self.message = message
        self.retryTitle = retryTitle
        self.code = code
    }

    /// The message with its error code, for an alert or error panel.
    public var displayMessage: String {
        guard let code else { return message }
        return "\(message)\n\nError code: \(code)"
    }

    /// The same content with `code`; keeps an existing code.
    public func coded(_ code: String?) -> AlertContent {
        AlertContent(title: title, message: message, retryTitle: retryTitle, code: self.code ?? code)
    }
}

public extension View {
    /// A native alert (a sheet on macOS, a full-screen alert on tvOS) for `content`, with an OK
    /// button and an optional retry. Setting `content` to nil dismisses it.
    func errorAlert(_ content: Binding<AlertContent?>, retry: (@MainActor () -> Void)? = nil) -> some View {
        alert(
            content.wrappedValue?.title ?? "",
            isPresented: Binding(get: { content.wrappedValue != nil }, set: { if !$0 { content.wrappedValue = nil } }),
            presenting: content.wrappedValue
        ) { alert in
            if let retry, let retryTitle = alert.retryTitle {
                Button(retryTitle) { retry() }
                #if !os(tvOS)
                    .keyboardShortcut(.defaultAction)  // no keyboard shortcuts on tvOS
                #endif
            }
            Button("OK", role: .cancel) {}
        } message: { alert in
            Text(alert.displayMessage)
        }
    }
}
