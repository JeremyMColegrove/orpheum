import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// Listen's Library tab: Artists, Albums and Songs as a menu, each opening its page, as in
/// Apple Music's Library. One tab for the three on every device, so Listen
/// fits the iPhone's five tabs (more go under the system's More tab, whose own navigation doubled
/// the back button).
struct MusicLibraryScreen: View {
    @Environment(\.metrics) private var metrics
    @Environment(\.pageTopInset) private var pageTopInset

    var body: some View {
        List {
            Text("Library")
                .textRole(.title)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, metrics.screenMargin)
                .padding(.top, metrics.screenMarginVertical * 0.5 + pageTopInset)
                .padding(.bottom, metrics.rowSpacing * 0.4)
                .plainListRow(inset: 0)
            ForEach(MusicSection.allCases) { section in
                // Not `isRow`: the Mac's row style would win over this one.
                RouteLink(.musicSection(section)) {
                    Label {
                        Text(section.title)
                            .font(.system(size: metrics.layout == .tv ? 34 : 20))
                            .foregroundStyle(Palette.text)
                    } icon: {
                        Image(systemName: section.systemImage)
                            .font(.system(size: metrics.layout == .tv ? 30 : 18, weight: .medium))
                            .foregroundStyle(Palette.accent)
                            .frame(width: metrics.layout == .tv ? 48 : 28)
                    }
                    .padding(.vertical, metrics.layout == .tv ? 0 : 2)
                }
                // The app's own row on every device, not the system's list cell (on Apple TV a white
                // platter the light text vanishes on, scaled past the screen's edges): a dark raised
                // fill when focused or pressed and a slight lift on TV, full width, the label lined
                // up with the title.
                .buttonStyle(ListRowButtonStyle())
                .listRowInsets(EdgeInsets(top: metrics.layout == .tv ? 4 : 1, leading: metrics.screenMargin - rowPadding,
                                          bottom: metrics.layout == .tv ? 4 : 1, trailing: metrics.screenMargin - rowPadding))
                .listRowBackground(Color.clear)
            }
        }
        .pageList()
        .reportsScrollOffset()
    }

    /// `ListRowButtonStyle`'s padding at the label's sides, taken back off the row's insets.
    private var rowPadding: CGFloat { metrics.layout == .tv ? 20 : 10 }
}

/// One of Library's sections: the library grid (Artists, Albums) or list (Songs), with the
/// library menu when there are several music libraries.
struct MusicSectionScreen: View {
    let section: MusicSection
    let library: LibraryModel
    @Binding var selectedLibrary: Library?

    private var libraries: [Library] { library.libraries.filter { $0.type == .artist } }

    /// The chosen library, while it still exists.
    private var currentLibrary: Library? {
        selectedLibrary.flatMap { libraries.contains($0) ? $0 : nil }
    }

    var body: some View {
        let model = library.browseModel(of: .artist, listing: section.itemType, in: currentLibrary)
        BrowseScreen(model: model, title: currentLibrary?.title ?? section.title, optionsInHeader: true,
                     libraries: libraries, selectedLibrary: $selectedLibrary,
                     layout: section == .songs ? .songs : .grid)
            .id(ObjectIdentifier(model))
    }
}
