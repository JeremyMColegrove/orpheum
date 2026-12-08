import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// What fills the left side of a wide settings page.
enum SettingsSide {
    case symbol(String)
    case subtitlePreview
    /// The profile page: the signed-in user's picture, name and watch stats (nil while loading).
    case profile(name: String, imageURL: URL?, stats: WatchStats?)
}

/// Below this page width the side hides: the list needs about half of it to read well. Outside the
/// generic view so the geometry closure, which must be `Sendable`, captures neither its type
/// parameters nor main-actor state.
private let settingsNarrowWidth: CGFloat = 820

/// A settings page. Wide (Apple TV, Mac): the title centred at the top, the symbol or preview on the
/// left and the list on the right, both centred vertically. A narrow window (Mac, iPad): the side
/// hides and the list takes the whole width, the profile's picture and stats heading it. Compact
/// (iPhone): a large title over a grouped list.
struct SettingsPage<Content: View, Top: View>: View {
    let title: String
    let side: SettingsSide
    /// Above the list: the page's primary action (the profile's Watch / Listen switch), a glass
    /// button outside the grouped rows.
    let top: Top
    let content: Content

    init(title: String, side: SettingsSide, @ViewBuilder top: () -> Top, @ViewBuilder content: () -> Content) {
        self.title = title
        self.side = side
        self.top = top()
        self.content = content()
    }
    @Environment(\.metrics) private var metrics
    @Environment(AppModel.self) private var model
    /// Too narrow for the side and the list together.
    @State private var isNarrow = false

    var body: some View {
        Group {
            if metrics.layout == .compact {
                compact
            } else if isNarrow && !isTV {
                narrow
            } else {
                sideBySide
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < settingsNarrowWidth } action: { isNarrow = $0 }
        .background { PosterWallBackground() }
        .systemBackButton()
        .overlay(alignment: .top) {
            if metrics.layout != .compact { SettingsTitleRow(title: title) }
        }
        // Category pages are pushed by a link inside the list, not through `MainShell`'s routes, so
        // they don't get its full-width setting on Apple TV; without it their list is 160 pt
        // narrower than the main page's (the TV's side safe areas on top of `screenMargin`).
        .edgeToEdgeOnTV()
    }

    private var isTV: Bool { metrics.isTV }

    private var sideBySide: some View {
        SideAndList(sideWidth: isTV ? 640 : nil, spacing: isTV ? 100 : 48) {
            Group {
                switch side {
                case let .symbol(name):
                    symbol(name)
                case .subtitlePreview:
                    SubtitlePreview(style: model.settings.subtitleStyle, fillsWidth: true)
                case let .profile(name, imageURL, stats):
                    ProfileSummary(name: name, imageURL: imageURL, stats: stats)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            topAndList
        }
        .padding(.horizontal, metrics.screenMargin)
        .padding(.top, SettingsTitleRow.clearance(metrics))
        .padding(.bottom, isTV ? metrics.screenMarginVertical : 24)
        .macWindowTop()
    }

    /// The button and list as one block, centred in its space (level with the side, if shown).
    private var topAndList: some View {
        VStack(spacing: isTV ? 32 : 16) {
            top
                // In line with the rows (the Mac's grouped list insets its rows).
                .padding(.horizontal, isTV ? 0 : 20)
            list()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// No side: the list across the page. The profile's picture, stats and switch head the list
    /// (and scroll with it), as on iPhone.
    private var narrow: some View {
        Group {
            if case .profile = side {
                list(header: profileHeader)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                topAndList
            }
        }
        .padding(.horizontal, metrics.screenMargin)
        .padding(.top, SettingsTitleRow.clearance(metrics))
        .padding(.bottom, 24)
        .macWindowTop()
    }

    /// The profile's picture, stats and primary action, at the top of a list with no side.
    @ViewBuilder
    private var profileHeader: some View {
        if case let .profile(name, imageURL, stats) = side {
            VStack(spacing: 20) {
                ProfileSummary(name: name, imageURL: imageURL, stats: stats)
                top
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 8)
            .textCase(nil)
        }
    }

    private func list(header: some View = EmptyView()) -> some View {
        Form {
            if !(header is EmptyView) {
                Section {} header: { header }
            }
            content
        }
            .formStyle(.grouped)
            #if !os(tvOS)
            // The rows' own grouped backgrounds on the app's ground, not a second panel colour.
            .scrollContentBackground(.hidden)
            #endif
            #if os(tvOS)
            // The system's own focused look (dark text on the white row), not the app's
            // white text and amber tint.
            .tint(nil)
            // A focused row grows past the list's sides: clip only top and bottom.
            .scrollClipDisabled()
            .mask { Rectangle().padding(.horizontal, -80) }
            #endif
            .modifier(FitsContentHeight(slack: isTV ? 24 : 0))
            .reportsScrollOffset()
            .frame(maxWidth: .infinity)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: isTV ? 280 : 128, weight: .light))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private var compact: some View {
        Form {
            Section {
            } header: {
                if case .profile = side {
                    // iPhone: the picture and stats head the list, in place of the large title.
                    profileHeader
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(title)
                            .font(.largeTitle.bold())
                            .foregroundStyle(.primary)
                            .textCase(nil)
                            .accessibilityAddTraits(.isHeader)
                        top
                    }
                }
            }
            content
        }
        .formStyle(.grouped)
        #if !os(tvOS)
        .scrollContentBackground(.hidden)
        #endif
        .contentMargins(.top, PlatformActions.backButtonClearance, for: .scrollContent)
        .reportsScrollOffset()
    }
}

extension SettingsPage where Top == EmptyView {
    init(title: String, side: SettingsSide, @ViewBuilder content: () -> Content) {
        self.init(title: title, side: side, top: { EmptyView() }, content: content)
    }
}

/// A wide settings page's two columns: the symbol, preview or profile on the left, the list on the
/// right taking at least half the width (the list was squeezed into the right
/// with empty space on the left). Apple TV: the left side is a fixed width, so every settings page
/// has the list in the same place, starting just left of centre as in the Settings app.
private struct SideAndList: Layout {
    /// A fixed width for the left side; nil: `1 - listShare` of the width.
    var sideWidth: CGFloat?
    var spacing: CGFloat
    var listShare: CGFloat = 0.55

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let available = max(0, bounds.width - spacing)
        let side = min(available, sideWidth ?? available * (1 - listShare))
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: side, height: bounds.height))
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
                          proposal: ProposedViewSize(width: available - side, height: bounds.height))
    }
}

/// The list as tall as its rows, so a short one sits in the middle of its column (level with the
/// side) and a long one fills the column and scrolls. Sizes the list's frame rather than adding
/// scroll margins: a scroll view keeps its old offset when margins change after it appears, which
/// left some pages at the top. The content's height doesn't depend on the
/// frame's, so this settles in one pass.
private struct FitsContentHeight: ViewModifier {
    /// Extra room (Apple TV: a focused row grows past the first and last rows' edges).
    var slack: CGFloat = 0
    @State private var height: CGFloat?
    /// Shown even if no measurement arrives (Apple TV's tab view can leave a list unmeasured, which
    /// left the profile page with only its switch button showing).
    @State private var timedOut = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                // No rows laid out yet: not a measurement (the insets alone would size it to a sliver).
                guard geometry.contentSize.height > 0 else { return 0 }
                return (geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom).rounded(.up)
            } action: { _, new in
                guard new > 0 else { return }
                if abs(new - (height ?? 0)) > 1 { height = new }
            }
            .frame(maxHeight: height.map { $0 + slack })
            // Hidden until measured, so the list appears in place instead of jumping.
            .opacity(height == nil && !timedOut ? 0 : 1)
            .task {
                try? await Task.sleep(for: .milliseconds(200))
                timedOut = true
            }
    }
}

/// A setting with a list of values. Every platform shares the values and their names; how you pick
/// differs: a native picker on the Mac (pop-up) and iPhone (menu); on Apple TV a row that opens
/// `SettingsChoiceScreen`. The system's own tvOS picker page came up blank when pushed from a
/// settings page, so Apple TV uses a page of ours in the same style.
enum SettingsChoice: Hashable {
    case audioLanguage, subtitleMode, subtitleLanguage, hideControls
    case subtitleSize, subtitleColor, subtitleEdge, subtitleBackground

    struct Option: Identifiable {
        let id: String
        let title: String
    }

    var title: String {
        switch self {
        case .audioLanguage: "Language"
        case .hideControls: "Hide controls after"
        case .subtitleMode: "Show subtitles"
        case .subtitleLanguage: "Language"
        case .subtitleSize: "Size"
        case .subtitleColor: "Colour"
        case .subtitleEdge: "Edge"
        case .subtitleBackground: "Background"
        }
    }

    /// The page title on Apple TV, where "Language" alone wouldn't say which.
    var pageTitle: String {
        switch self {
        case .audioLanguage: "Audio Language"
        case .subtitleLanguage: "Subtitle Language"
        case .subtitleMode: "Show Subtitles"
        case .hideControls: "Hide Controls After"
        default: title
        }
    }

    var category: SettingsCategory {
        self == .audioLanguage || self == .hideControls ? .playback : .subtitles
    }

    /// Appearance choices show the live preview beside the list on Apple TV.
    var showsPreview: Bool {
        switch self {
        case .subtitleSize, .subtitleColor, .subtitleEdge, .subtitleBackground: true
        default: false
        }
    }

    @MainActor
    var options: [Option] {
        switch self {
        case .audioLanguage:
            [Option(id: "", title: "File default")] + Self.languages
        case .subtitleLanguage:
            [Option(id: "", title: "None")] + Self.languages
        case .hideControls:
            AppSettings.controlsHideDelays.map {
                Option(id: "\($0)", title: $0 == AppSettings.neverHideControls ? "Never" : "\($0) seconds")
            }
        case .subtitleMode: SubtitleMode.allCases.map { Option(id: $0.rawValue, title: $0.title) }
        case .subtitleSize: SubtitleStyle.Size.allCases.map { Option(id: $0.rawValue, title: $0.title) }
        case .subtitleColor: SubtitleStyle.Color.allCases.map { Option(id: $0.rawValue, title: $0.title) }
        case .subtitleEdge: SubtitleStyle.Edge.allCases.map { Option(id: $0.rawValue, title: $0.title) }
        case .subtitleBackground: SubtitleStyle.Background.allCases.map { Option(id: $0.rawValue, title: $0.title) }
        }
    }

    @MainActor
    private static var languages: [Option] {
        AppSettings.languageOptions.map { Option(id: $0.code, title: $0.name) }
    }

    @MainActor
    func selectedID(in settings: AppSettings) -> String {
        switch self {
        case .audioLanguage: settings.audioLanguage ?? ""
        case .subtitleLanguage: settings.subtitleLanguage ?? ""
        case .subtitleMode: settings.subtitleMode.rawValue
        case .hideControls: "\(settings.controlsHideDelay)"
        case .subtitleSize: settings.subtitleStyle.size.rawValue
        case .subtitleColor: settings.subtitleStyle.color.rawValue
        case .subtitleEdge: settings.subtitleStyle.edge.rawValue
        case .subtitleBackground: settings.subtitleStyle.background.rawValue
        }
    }

    @MainActor
    func select(_ id: String, in settings: AppSettings) {
        switch self {
        case .audioLanguage: settings.audioLanguage = id.isEmpty ? nil : id
        case .subtitleLanguage: settings.subtitleLanguage = id.isEmpty ? nil : id
        case .subtitleMode: if let value = SubtitleMode(rawValue: id) { settings.subtitleMode = value }
        case .hideControls: if let value = Int(id) { settings.controlsHideDelay = value }
        case .subtitleSize: if let value = SubtitleStyle.Size(rawValue: id) { settings.subtitleStyle.size = value }
        case .subtitleColor: if let value = SubtitleStyle.Color(rawValue: id) { settings.subtitleStyle.color = value }
        case .subtitleEdge: if let value = SubtitleStyle.Edge(rawValue: id) { settings.subtitleStyle.edge = value }
        case .subtitleBackground: if let value = SubtitleStyle.Background(rawValue: id) { settings.subtitleStyle.background = value }
        }
    }

    @MainActor
    func selectedTitle(in settings: AppSettings) -> String {
        let id = selectedID(in: settings)
        return options.first { $0.id == id }?.title ?? ""
    }
}

/// A setting's row: a native picker (Mac, iPhone), or on Apple TV a row showing the value that
/// opens the setting's page.
struct ChoiceRow: View {
    let choice: SettingsChoice
    @Environment(AppModel.self) private var model

    var body: some View {
        #if os(tvOS)
        NavigationLink(value: Route.settingsChoice(choice)) {
            LabeledContent(choice.title, value: choice.selectedTitle(in: model.settings))
        }
        #else
        Picker(choice.title, selection: Binding(get: { choice.selectedID(in: model.settings) },
                                                set: { choice.select($0, in: model.settings) })) {
            ForEach(choice.options) { Text($0.title).tag($0.id) }
        }
        #endif
    }
}

/// Apple TV: one setting's values as a checkmark list, laid out like the other settings pages.
/// Focus starts on the current value; choosing one moves the checkmark and stays (Back returns),
/// so appearance choices can be compared in the preview beside the list.
struct SettingsChoiceScreen: View {
    let choice: SettingsChoice
    @Environment(AppModel.self) private var model
    @FocusState private var focused: String?

    var body: some View {
        let selected = choice.selectedID(in: model.settings)
        SettingsPage(title: choice.pageTitle,
                     side: choice.showsPreview ? .subtitlePreview : .symbol(choice.category.systemImage)) {
            Section {
                ForEach(choice.options) { option in
                    Button { choice.select(option.id, in: model.settings) } label: {
                        HStack {
                            Text(option.title)
                            Spacer()
                            if option.id == selected {
                                Image(systemName: "checkmark")
                                    .accessibilityLabel("Selected")
                            }
                        }
                    }
                    .focused($focused, equals: option.id)
                }
            }
        }
        .defaultFocus($focused, selected)
    }
}

/// A section's footnote, in the system's secondary text colour.
struct SettingsFooter: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).foregroundStyle(.secondary)
    }
}
