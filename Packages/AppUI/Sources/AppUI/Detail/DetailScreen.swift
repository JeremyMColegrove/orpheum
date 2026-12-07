import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// Every title's page (movies, shows, seasons, episodes, music): backdrop, logo, metadata,
/// ratings, version badges, actions. Movies and episodes stack Cast, Extras and Reviews below;
/// shows put their seasons, Extras and Cast & crew in the shared pill tabs .
struct DetailScreen: View {
    @State var model: ItemDetailModel
    /// The spinner waits a moment: the cached title usually arrives first, and a flash of it reads as a stutter.
    @State private var showsSpinner = false
    /// An artist: focus starts on Play, not the first album (as on an album's page).
    @FocusState private var playFocused: Bool
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let item, item.type == .album {
                    // An album is rows of songs: one system list, like a playlist's page.
                    AlbumList(model: model, item: item, topSafeInset: geometry.safeAreaInsets.top)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: metrics.rowSpacing) {
                            if let item {
                                DetailHeader(model: model, item: item, height: headerHeight(geometry.size),
                                             playFocus: $playFocused)
                                sections(for: item)
                            } else {
                                Color.clear.frame(height: headerHeight(geometry.size))
                            }
                        }
                        .padding(.bottom, metrics.screenMarginVertical * 2)
                    }
                    .scrollIndicators(.hidden)
                    .defaultFocus($playFocused, true)
                }
            }
            .reportsScrollOffset()
            .ignoresSafeArea(edges: .top)
        }
        .overlay {
            if item == nil {
                if let error = model.loadError, !model.isLoading {
                    StatusPanel(systemImage: "exclamationmark.triangle", title: error.title, message: error.displayMessage) {
                        Button("Try Again") { Task { await model.load() } }
                            .actionButton(.primary, fillsWidth: true)
                    }
                } else if showsSpinner {
                    LoadingView()
                        .transition(.opacity)
                }
            }
        }
        .background(Palette.background)
        .systemBackButton()
        .task { await model.load() }
        // Once the artist (and so its Play button) is there: set outright as well, since the
        // header can arrive after the page.
        .onChange(of: item?.id, initial: true) {
            if item?.type == .artist { Task { playFocused = true } }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(400))
            withAnimation(.easeIn(duration: 0.2)) { showsSpinner = true }
        }
        .task(id: library.revision) { if model.item != nil { await model.refreshFromServer() } }
    }

    private var item: MediaItem? { model.detail?.item ?? model.item }

    private func headerHeight(_ size: CGSize) -> CGFloat {
        switch metrics.layout {
        case .tv: size.height * 0.68
        case .regular: max(420, min(size.height * 0.62, 620))
        case .compact: size.width * 9 / 16
        }
    }

    @ViewBuilder
    private func sections(for item: MediaItem) -> some View {
        switch item.type {
        case .show:
            ShowTabs(model: model, item: item)
        case .season:
            EpisodeList(model: model, episodes: model.episodes)
            CreditsSections(item: item, cast: model.cast)
        case .artist:
            MusicChildren(items: model.children)
        default:
            StackedSections(model: model, item: item)
        }
    }
}
