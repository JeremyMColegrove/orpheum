import AppCore
import DesignSystem
import MediaCore
import SwiftUI

// Settings look like the system's own: plain grouped lists with native rows
// (toggles, pickers that show their value, labelled values), short one-line footers, no custom
// chrome. Always a page in the app, never a separate window. The sections are shared; how you move
// between categories follows each platform:
// - Mac: a sidebar of categories beside the selected category's list, like System Settings.
// - Apple TV: a list of categories, each opening its own page, like the TV's Settings app: the
//   title centred at the top, the list on the right, and on the left the category's large symbol,
//   or for Subtitles a live preview of the chosen style.
// - iPhone and narrow Mac windows: the category list, each opening a page with a large title.

/// The settings categories, in order.
enum SettingsCategory: String, CaseIterable, Identifiable {
    case general, playback, subtitles, downloads, about

    var id: Self { self }

    /// The categories this device shows (no downloads on Apple TV).
    static var shown: [SettingsCategory] {
        allCases.filter { $0 != .downloads || DownloadManager.isSupported }
    }

    var title: String {
        switch self {
        case .general: "General"
        case .playback: "Playback"
        case .subtitles: "Subtitles"
        case .downloads: "Downloads"
        case .about: "About"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .playback: "play.rectangle"
        case .subtitles: "captions.bubble"
        case .downloads: "arrow.down.circle"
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
                ForEach(SettingsCategory.shown) { category in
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
        let previewOnSide = category == .subtitles && metrics.isTV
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
        case .downloads: DownloadSettingsSections()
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
                ForEach(SettingsCategory.shown) { category in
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
