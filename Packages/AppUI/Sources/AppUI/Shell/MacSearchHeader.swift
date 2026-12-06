#if os(macOS)
import DesignSystem
import SwiftUI

/// Mac: the Search tab's entry, under the tab bar: a large glass field centred at the top, focused
/// on arrival (and by View → Search, ⌘F), with the scope pills under it. It scrolls with the
/// results. Our own, not `.searchable`: the system's field either filled the toolbar up to the
/// tabs or sat full width under it with a scope bar at the left. Escape
/// clears the text.
struct MacSearchHeader: View {
    @Bindable var query: SearchQuery
    let scopes: [SearchScope]
    @FocusState private var focused: Bool
    @Environment(\.metrics) private var metrics

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(query.scope.prompt, text: $query.text)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .onSubmit { query.submitted += 1 }
                    .onKeyPress(.escape) {
                        guard !query.text.isEmpty else { return .ignored }
                        query.text = ""
                        return .handled
                    }
                    .accessibilityLabel("Search")
                if !query.text.isEmpty {
                    Button { query.text = ""; focused = true } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear")
                    .help("Clear")
                }
            }
            .font(.system(size: metrics.headlineSize * 1.35))
            .padding(.horizontal, 20)
            .frame(height: 54)
            .frame(maxWidth: 720)
            .glassSurface(in: Capsule())
            .contentShape(Capsule())
            .onTapGesture { focused = true }

            if scopes.count > 1 {
                PillTabBar(scopes.map { PillTabBar.Item($0, title: $0.title) }, selection: $query.scope)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, metrics.screenMargin)
        .padding(.bottom, 8)
        .task { focused = true }
        .onChange(of: query.focusRequest) { focused = true }
    }
}
#endif
