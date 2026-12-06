import AppCore
import DesignSystem
import MediaCore
import SwiftUI

// Settings look like the system's own (owner, 2026-11-29): plain grouped lists with native rows
// (toggles, pickers that show their value, labelled values), short one-line footers, no custom
// chrome. Always a page in the app, never a separate window. The sections are shared; how you move
// between categories follows each platform (owner):
// - Mac: a sidebar of categories beside the selected category's list, like System Settings.
// - Apple TV: a list of categories, each opening its own page, like the TV's Settings app: the
//   title centred at the top, the list on the right, and on the left the category's large symbol,
//   or for Subtitles a live preview of the chosen style.
// - iPhone and narrow Mac windows: the category list, each opening a page with a large title.

/// The settings categories, in order.
enum SettingsCategory: String, CaseIterable, Identifiable {
    case general, playback, subtitles, about

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "General"
        case .playback: "Playback"
        case .subtitles: "Subtitles"
        case .about: "About"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .playback: "play.rectangle"
        case .subtitles: "captions.bubble"
        case .about: "info.circle"
        }
    }
}

/// Settings (from the profile menu, or ⌘, on the Mac).
struct SettingsScreen: View {
    @Environment(\.metrics) private var metrics

    var body: some View {
        #if os(macOS)
        if metrics.layout == .compact {
            categoryList
        } else {
            SettingsSidebarPage()
        }
        #else
        categoryList
        #endif
    }

    private var categoryList: some View {
        SettingsPage(title: "Settings", side: .symbol("gearshape")) {
            Section {
                ForEach(SettingsCategory.allCases) { category in
                    // Through the shell's routes, like every other page (see `SettingsChoiceScreen`).
                    RouteLink(.settingsCategory(category), isRow: true) {
                        Label(category.title, systemImage: category.systemImage)
                    }
                }
            }
        }
    }
}

/// One category's settings, pushed from the category list (Apple TV, iPhone, narrow Mac windows).
struct SettingsCategoryScreen: View {
    let category: SettingsCategory
    @Environment(\.metrics) private var metrics

    var body: some View {
        // On Apple TV the subtitle preview takes the left side, so the list leaves it out.
        let previewOnSide = category == .subtitles && metrics.layout == .tv
        SettingsPage(title: category.title, side: previewOnSide ? .subtitlePreview : .symbol(category.systemImage)) {
            SettingsSections(category: category, inlinePreview: !previewOnSide)
        }
    }
}

/// A category's sections, without the list around them.
struct SettingsSections: View {
    let category: SettingsCategory
    var inlinePreview = true

    var body: some View {
        switch category {
        case .general: GeneralSettingsSections()
        case .playback: PlaybackSettingsSections()
        case .subtitles: SubtitleSettingsSections(showsPreview: inlinePreview)
        case .about: AboutSettingsSections()
        }
    }
}

/// The page title, centred: on the Mac just under the window toolbar (measured from the window's
/// top edge), on Apple TV at the top margin. Drawn above the page's shade so it stays bright.
struct SettingsTitleRow: View {
    let title: String
    @Environment(\.metrics) private var metrics

    var body: some View {
        Text(title)
            .font(.title3.weight(.semibold))
            .foregroundStyle(.primary)
            .accessibilityAddTraits(.isHeader)
            #if os(tvOS)
            .padding(.top, metrics.screenMarginVertical)
            #else
            .frame(height: PlatformActions.topRowHeight)
            .padding(.top, Self.topInset)
            .macWindowTop()
            #endif
            .allowsHitTesting(false)
    }

    /// Space the title row takes at the top of the page.
    static func clearance(_ metrics: Metrics) -> CGFloat {
        #if os(tvOS)
        metrics.screenMarginVertical + 90
        #elseif os(macOS)
        topInset + PlatformActions.topRowHeight + 14
        #else
        PlatformActions.backButtonClearance
        #endif
    }

    /// Mac: just under the window toolbar (its tabs and search). iPhone: the top row's inset.
    private static var topInset: CGFloat {
        #if os(macOS)
        PlatformActions.topBarHeight
        #else
        PlatformActions.topRowInset
        #endif
    }
}

#if os(macOS)
/// Mac: categories in a sidebar, the selected one's settings beside it. The title row names the
/// selected category, as System Settings' window title does.
private struct SettingsSidebarPage: View {
    @State private var selection: SettingsCategory? = .general
    @Environment(\.metrics) private var metrics

    private var category: SettingsCategory { selection ?? .general }

    var body: some View {
        HStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(SettingsCategory.allCases) { category in
                    Label(category.title, systemImage: category.systemImage)
                        .tag(category)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .frame(width: 210)
            Divider()
            Form { SettingsSections(category: category) }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .reportsScrollOffset()
                .id(category)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
        }
        .padding(.leading, metrics.screenMargin - 12)
        .padding(.top, SettingsTitleRow.clearance(metrics))
        .macWindowTop()
        .background { PosterWallBackground() }
        .systemBackButton()
        .overlay(alignment: .top) { SettingsTitleRow(title: category.title) }
    }
}

#endif

/// What fills the left side of a wide settings page.
enum SettingsSide {
    case symbol(String)
    case subtitlePreview
    /// The profile page: the signed-in user's picture, name and watch stats (nil while loading).
    case profile(name: String, imageURL: URL?, stats: WatchStats?)
}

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
    /// Too narrow for the side and the list together (owner, 2026-12-01).
    @State private var isNarrow = false

    /// Below this page width the side hides: the list needs about half of it to read well.
    private static var narrowWidth: CGFloat { 820 }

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
        .onGeometryChange(for: Bool.self) { $0.size.width < Self.narrowWidth } action: { isNarrow = $0 }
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

    private var isTV: Bool { metrics.layout == .tv }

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
/// right taking at least half the width (owner, 2026-12-01: the list was squeezed into the right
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
/// left some pages at the top (owner, 2026-12-01). The content's height doesn't depend on the
/// frame's, so this settles in one pass.
private struct FitsContentHeight: ViewModifier {
    /// Extra room (Apple TV: a focused row grows past the first and last rows' edges).
    var slack: CGFloat = 0
    @State private var height: CGFloat?
    /// Shown even if no measurement arrives (Apple TV's tab view can leave a list unmeasured, which
    /// left the profile page with only its switch button showing; owner, 2026-12-01).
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
/// settings page (owner, 2026-11-29), so Apple TV uses a page of ours in the same style.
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
private struct ChoiceRow: View {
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

/// How a server is doing, in a few words.
enum ServerStatusText {
    static func text(_ server: LibraryModel.Server, sync: SyncCoordinator.ServerState?) -> String {
        switch server.status {
        case .connecting: return "Connecting…"
        case let .unavailable(message): return message
        case let .online(kind):
            if sync == .syncing { return "Syncing…" }
            if case let .failed(message) = sync { return "Last sync failed: \(message)" }
            switch kind {
            case .local: return "Local"
            case .remote: return "Remote"
            case .relay: return "Relay (slow)"
            case nil: return "Connected"
            }
        }
    }

    static func isProblem(_ server: LibraryModel.Server) -> Bool {
        if case .unavailable = server.status { return true }
        return false
    }
}

/// Account, servers, the library cache and connections.
struct GeneralSettingsSections: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        #if os(tvOS)
        tvSections
        #else
        sections
        #endif
    }

    /// When the library last finished syncing.
    @ViewBuilder
    private func lastUpdated(_ library: LibraryModel) -> some View {
        if library.sync.isSyncing {
            Text("Syncing…")
        } else if let last = library.sync.lastSyncedAt {
            Text("Updated \(last, format: .relative(presentation: .named))")
        } else {
            Text("Never synced")
        }
    }

    private func serverStatus(_ server: LibraryModel.Server, _ library: LibraryModel) -> some View {
        Text(ServerStatusText.text(server, sync: library.sync.states[server.id]))
            .foregroundStyle(ServerStatusText.isProblem(server) ? AnyShapeStyle(Palette.error) : AnyShapeStyle(.secondary))
    }

    #if os(tvOS)
    /// Apple TV scrolls only by moving focus, so the list holds only rows that do something (text
    /// above the first one would be stranded); the account and servers are a footnote under them.
    /// "Signed in as Jeremy · Server: Remote. Orpheum also syncs in the background."
    private func accountSummary(_ library: LibraryModel) -> String {
        var parts: [String] = []
        if case let .signedIn(account) = model.phase { parts.append("Signed in as \(account.displayName)") }
        parts += library.servers.map { "\($0.name): \(ServerStatusText.text($0, sync: library.sync.states[$0.id]))" }
        let first = parts.joined(separator: " · ")
        return (first.isEmpty ? "" : first + ". ") + "Orpheum also syncs in the background."
    }

    @ViewBuilder
    private var tvSections: some View {
        @Bindable var settings = model.settings
        if let library = model.library {
            Section {
                Button { library.syncNow() } label: {
                    LabeledContent("Sync Now") { lastUpdated(library) }
                }
                .disabled(library.sync.isSyncing)
                Button("Rebuild Library Cache") { Task { await library.rebuildCache() } }
            } header: {
                Text("Library")
            } footer: {
                SettingsFooter(accountSummary(library))
            }
        }
        Section {
            Toggle("Allow HTTP connections", isOn: $settings.allowInsecureConnections)
        } header: {
            Text("Connections")
        } footer: {
            SettingsFooter("Only for servers without HTTPS. Takes effect next time Orpheum opens.")
        }
    }
    #else
    @ViewBuilder
    private var sections: some View {
        @Bindable var settings = model.settings
        if case let .signedIn(account) = model.phase {
            Section("Account") {
                LabeledContent("Plex account", value: account.displayName)
            }
        }
        if let library = model.library, !library.servers.isEmpty {
            Section {
                ForEach(library.servers) { server in
                    LabeledContent(server.name) { serverStatus(server, library) }
                }
            } header: {
                Text("Servers")
            } footer: {
                SettingsFooter("Servers shared with your account are added automatically.")
            }
        }
        if let library = model.library {
            Section {
                LabeledContent("Last updated") {
                    if library.sync.isSyncing {
                        Text("Syncing…")
                    } else if let last = library.sync.lastSyncedAt {
                        Text(last, format: .relative(presentation: .named))
                    } else {
                        Text("Never")
                    }
                }
                #if os(macOS)
                // Mac settings put actions at the end of a row, as standard push buttons.
                LabeledContent("Sync every library now") {
                    Button("Sync Now") { library.syncNow() }
                        .disabled(library.sync.isSyncing)
                }
                LabeledContent("Download the library again") {
                    Button("Rebuild Cache") { Task { await library.rebuildCache() } }
                }
                #else
                Button("Sync Now") { library.syncNow() }
                    .disabled(library.sync.isSyncing)
                Button("Rebuild Library Cache") { Task { await library.rebuildCache() } }
                #endif
            } header: {
                Text("Library")
            } footer: {
                SettingsFooter("Orpheum also syncs in the background.")
            }
        }
        Section {
            Toggle("Allow HTTP connections", isOn: $settings.allowInsecureConnections)
        } header: {
            Text("Connections")
        } footer: {
            SettingsFooter("Only for servers without HTTPS. Takes effect next time Orpheum opens.")
        }
    }
    #endif
}

/// Quality, audio, skipping and autoplay.
struct PlaybackSettingsSections: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Section {
            Toggle("Auto quality", isOn: $settings.autoQuality)
            Toggle("Offer lower quality", isOn: $settings.offerLowerQuality)
                .disabled(settings.autoQuality)
        } header: {
            Text("Quality")
        } footer: {
            SettingsFooter("Auto adjusts to your connection so playback doesn't pause. Without it, the original file plays, and when it keeps pausing to load a lower quality can be offered. Both need a server that converts files; on one that doesn't, the original always plays and nothing is offered.")
        }

        Section {
            ChoiceRow(choice: .audioLanguage)
            Toggle("Match sample rate", isOn: $settings.matchSampleRate)
        } header: {
            Text("Audio")
        } footer: {
            SettingsFooter("Switches your audio output to each track's sample rate, so nothing is resampled.")
        }

        Section {
            Toggle("Skip intros", isOn: $settings.autoSkipIntro)
            Toggle("Skip credits", isOn: $settings.autoSkipCredits)
            Toggle("Autoplay next episode", isOn: $settings.autoplayNext)
        } header: {
            Text("Skipping and autoplay")
        } footer: {
            SettingsFooter("Skipping needs intro and credit detection on the server. Final credits are never skipped.")
        }

        Section {
            ChoiceRow(choice: .hideControls)
        } header: {
            Text("Player")
        } footer: {
            SettingsFooter("How long the controls stay on screen without input while a video plays. The sleep timer is in the player's controls.")
        }
    }
}

/// When subtitles appear, in which language, and how they look.
struct SubtitleSettingsSections: View {
    /// False when the page shows the preview beside the list (Apple TV).
    var showsPreview = true
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Section {
            ChoiceRow(choice: .subtitleMode)
            ChoiceRow(choice: .subtitleLanguage)
                .disabled(settings.subtitleMode == .off)
        } footer: {
            SettingsFooter(settings.subtitleMode.explanation)
        }

        Section {
            ChoiceRow(choice: .subtitleSize)
            ChoiceRow(choice: .subtitleColor)
            ChoiceRow(choice: .subtitleEdge)
            ChoiceRow(choice: .subtitleBackground)
            if showsPreview {
                SubtitlePreview(style: settings.subtitleStyle)
            }
        } header: {
            Text("Appearance")
        } footer: {
            SettingsFooter("Styled and picture subtitles keep their own look.")
        }
    }
}

/// A sample line in the chosen style, over a dark picture-like background. In the list it's a
/// short strip; beside the list (Apple TV) a 16:9 "screen" with the line sized as it would be on
/// a picture that size.
private struct SubtitlePreview: View {
    let style: SubtitleStyle
    var fillsWidth = false
    @Environment(\.metrics) private var metrics
    @State private var measuredHeight: CGFloat = 0

    var body: some View {
        if fillsWidth {
            screen(videoHeight: max(measuredHeight, 1))
                .aspectRatio(16 / 9, contentMode: .fit)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredHeight = $0 }
                .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius))
                .accessibilityHidden(true)
        } else {
            let height: CGFloat = metrics.layout == .tv ? 200 : 120
            screen(videoHeight: height)
                .frame(height: height)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
        }
    }

    private func screen(videoHeight: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            LinearGradient(colors: [Palette.raised, Palette.background], startPoint: .top, endPoint: .bottom)
            StyledSubtitleText(text: AttributedString("The quick brown fox jumps over the lazy dog."), style: style,
                               videoHeight: videoHeight)
                .padding(.bottom, videoHeight * 0.06)
        }
    }
}

private extension SubtitleMode {
    var title: String {
        switch self {
        case .off: "Never"
        case .forcedOnly: "Forced only"
        case .automatic: "Automatically"
        case .always: "Always"
        }
    }

    var explanation: String {
        switch self {
        case .off: "Subtitles stay off until you pick one in the player."
        case .forcedOnly: "Only forced subtitles, for signs and foreign lines."
        case .automatic: "Full subtitles when the audio is in another language; otherwise forced only."
        case .always: "Full subtitles in your language whenever a title has them."
        }
    }
}

private extension SubtitleStyle.Size {
    var title: String {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        case .extraLarge: "Extra large"
        }
    }
}

private extension SubtitleStyle.Color {
    var title: String {
        switch self {
        case .white: "White"
        case .yellow: "Yellow"
        }
    }
}

private extension SubtitleStyle.Edge {
    var title: String {
        switch self {
        case .outline: "Outline"
        case .dropShadow: "Drop shadow"
        case .none: "None"
        }
    }
}

private extension SubtitleStyle.Background {
    var title: String {
        switch self {
        case .none: "None"
        case .translucent: "Translucent box"
        case .solid: "Solid box"
        }
    }
}
