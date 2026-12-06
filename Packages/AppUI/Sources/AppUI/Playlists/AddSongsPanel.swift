import AppCore
import DesignSystem
import LibraryStore
import MediaCore
import SwiftUI

// "Add Songs" from a playlist's ⋯: the same panel everywhere. Mac and Apple
// TV: it slides in from the right over the dimmed playlist, like Now Playing's Up Next; clicking
// the dimmed playlist, Back (Menu) or Escape closes it. iPhone and iPad: the same panel in a
// drawer that rests at half height, the playlist still showing and usable above it.

extension View {
    /// The Add Songs panel for playlist `id` while `isPresented`.
    func addSongsPanel(isPresented: Binding<Bool>, id: PlaylistID) -> some View {
        modifier(AddSongsPresentation(isPresented: isPresented, id: id))
    }
}

private struct AddSongsPresentation: ViewModifier {
    @Binding var isPresented: Bool
    let id: PlaylistID
    @Environment(LibraryModel.self) private var library
    @Environment(PlaylistCoordinator.self) private var coordinator
    @Environment(\.metrics) private var metrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        #if os(iOS)
        drawer(content)
        #else
        sidePanel(content)
        #endif
    }

    #if os(iOS)
    private func drawer(_ content: Content) -> some View {
        content.sheet(isPresented: $isPresented) {
            AddSongsPanel(id: id) { isPresented = false }
                .playlistSheetStyle(library, coordinator: coordinator)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                .presentationBackground(Palette.background)
        }
    }
    #endif

    private func sidePanel(_ content: Content) -> some View {
        let tv = metrics.layout == .tv
        return content
            // Behind the panel the playlist only shows: focus and clicks stay in the panel.
            .disabled(isPresented)
            .overlay {
                if isPresented {
                    Palette.scrim
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { isPresented = false }
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .trailing) {
                if isPresented {
                    GeometryReader { proxy in
                        AddSongsPanel(id: id) { isPresented = false }
                            .frame(width: min(tv ? 720 : 440, proxy.size.width))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    }
                    .transition(.move(edge: .trailing))
                }
            }
            .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35), value: isPresented)
            #if os(tvOS)
            .onExitCommand(perform: isPresented ? { isPresented = false } : nil)
            #endif
    }
}

/// The panel itself: Add Songs and the playlist's name over a search field, then every song on the
/// playlist's server that isn't in it yet. Choosing a song adds it at once and a green tick
/// replaces ⊕; it stays in the list until the panel closes. No toast: the tick is the confirmation.
struct AddSongsPanel: View {
    let id: PlaylistID
    let onClose: () -> Void
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    @State private var model: BrowseModel?
    @State private var query = ""
    /// Songs added from this panel: they stay listed, ticked, until it closes (a row never leaves
    /// from under the focus or the pointer).
    @State private var added: Set<ItemID> = []

    private var playlists: PlaylistsModel { library.playlists }

    var body: some View {
        let tv = metrics.layout == .tv
        #if os(iOS)
        let drawer = true
        #else
        let drawer = false
        #endif
        VStack(alignment: .leading, spacing: 0) {
            header
            // A system list: the system keeps focus and scrolling.
            List {
                if let model {
                    songs(model)
                } else {
                    LoadingView().frame(maxWidth: .infinity, minHeight: 240).plainListRow(inset: 0)
                }
            }
            .pageList()
        }
        .padding(.top, tv ? 40 : 20)
        .frame(maxHeight: .infinity, alignment: .top)
        .background {
            if !drawer {
                Palette.background
                    .overlay(alignment: .leading) { Palette.stroke.frame(width: 1) }
                    .shadow(color: .black.opacity(0.5), radius: tv ? 40 : 24)
                    .ignoresSafeArea()
            }
        }
        #if !os(iOS)
        .focusSection()
        #endif
        .task {
            if playlists.entries[id] == nil { await playlists.open(id) }
            guard model == nil else { return }
            var scope = LibraryFilter.allLibraries(ofType: .artist, listing: .track)
            scope.servers = [id.serverID]
            let model = BrowseModel(scope: scope, store: library.store)
            self.model = model
            await model.reload()
        }
        // Same pauses as Search: 350 ms from three characters, 1.5 s for one or two.
        .task(id: query) {
            if let pause = SearchPause.delay(for: query) {
                do { try await Task.sleep(for: pause) } catch { return }
            }
            model?.searchText = query
        }
    }

    private var header: some View {
        let inset = metrics.layout == .tv ? 40.0 : 20.0
        return VStack(alignment: .leading, spacing: metrics.bodySize * 0.6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add Songs").textRole(.headline).foregroundStyle(Palette.text).lineLimit(1)
                    if let playlist = playlists.playlist(id) {
                        Text("to “\(playlist.title)”").textRole(.caption).foregroundStyle(Palette.textSecondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                #if !os(tvOS)
                // Back (Menu) closes it on Apple TV; elsewhere this, Escape, or the dimmed playlist.
                Button("Done", action: onClose)
                    .actionButton(.secondary)
                    .keyboardShortcut(.cancelAction)
                #endif
            }
            SearchField(text: $query)
        }
        .padding(.horizontal, inset)
        .padding(.bottom, metrics.bodySize * 0.6)
    }

    @ViewBuilder
    private func songs(_ model: BrowseModel) -> some View {
        // Already in the playlist: not listed. Added here: still listed, ticked.
        let held = Set((playlists.entries[id] ?? []).map(\.item.id))
        let items = model.items
        let shown = items.indices.filter { !held.contains(items[$0].id) || added.contains(items[$0].id) }
        let inset: CGFloat = metrics.layout == .tv ? 20 : 8
        if !model.hasLoaded {
            LoadingView().frame(maxWidth: .infinity, minHeight: 240).plainListRow(inset: 0)
        } else if shown.isEmpty && items.count >= model.total {
            StatusPanel(systemImage: "music.note",
                        title: query.isEmpty ? "Nothing to Add" : "No Matches",
                        message: query.isEmpty ? "Every song on this server is already in the playlist."
                            : "No songs match “\(query)” that aren’t already in the playlist.")
                .frame(minHeight: 240)
                .plainListRow(inset: 0)
        } else {
            ForEach(Array(shown.enumerated()), id: \.element) { position, index in
                let song = items[index]
                AddSongRow(song: song, striped: position.isMultiple(of: 2), isAdded: added.contains(song.id)) { add(song) }
                    .plainListRow(inset: inset)
                    .task { await model.itemAppeared(at: index) }
            }
            // Every loaded song may already be in the playlist: keep reading pages anyway.
            if items.count < model.total {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .plainListRow(inset: 0)
                    .task(id: items.count) { await model.itemAppeared(at: items.count - 1) }
            }
            Color.clear.frame(height: metrics.screenMarginVertical).plainListRow(inset: 0)
        }
    }

    private func add(_ song: MediaItem) {
        guard added.insert(song.id).inserted else { return }
        let playlists = playlists
        let id = id
        Task { await playlists.add([song], to: id, announces: false) }
    }
}

/// The panel's search field: the system's text field on Apple TV (choosing it opens the keyboard),
/// a rounded field with a magnifying glass elsewhere.
private struct SearchField: View {
    @Binding var text: String
    @Environment(\.metrics) private var metrics

    var body: some View {
        #if os(tvOS)
        TextField("Find Songs", text: $text)
        #else
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(Palette.textSecondary)
            TextField("Find Songs", text: $text)
                .textFieldStyle(.plain)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Palette.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }
        }
        .textRole(.body)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        #endif
    }
}

/// A song to add: cover, title, artist · album (an Album column on wide screens), length, and ⊕.
private struct AddSongRow: View {
    let song: MediaItem
    let striped: Bool
    /// Added from this panel: a green tick instead of ⊕, and the row is disabled.
    let isAdded: Bool
    let add: () -> Void
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    @State private var hovering = false

    var body: some View {
        let size: CGFloat = metrics.layout == .tv ? 64 : 40
        let wide = metrics.layout != .compact
        Button(action: add) {
            HStack(spacing: metrics.bodySize * 0.8) {
                HStack(spacing: metrics.bodySize * 0.8) {
                    RemoteImage(url: library.music.artworkURL(for: song, size: metrics.pixels(Int(size * 2))),
                                maxPixelSize: metrics.pixels(Int(size * 2)), systemImage: "music.note")
                        .frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius * 0.45, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title).fontWeight(.medium).foregroundStyle(Palette.text)
                        if let detail = detail(includingAlbum: !wide) {
                            Text(detail).textRole(.caption).foregroundStyle(Palette.textSecondary)
                        }
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if wide {
                        Text(song.parentTitle ?? "")
                            .textRole(.caption)
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                            .frame(maxWidth: metrics.albumColumnWidth, alignment: .leading)
                    }
                    if let duration = song.duration, duration > 0 {
                        Text(ItemText.clock(duration))
                            .textRole(.caption)
                            .monospacedDigit()
                            .foregroundStyle(Palette.textTertiary)
                            .frame(minWidth: metrics.bodySize * 3, alignment: .trailing)
                    }
                }
                // Added: the song dims; the green tick stays bright.
                .opacity(isAdded ? 0.4 : 1)
                Image(systemName: isAdded ? "checkmark.circle.fill" : "plus.circle")
                    .font(.system(size: metrics.bodySize * 1.2))
                    .foregroundStyle(isAdded ? Palette.success : Palette.accent)
                    .contentTransition(.symbolEffect(.replace))
                    .accessibilityHidden(true)
            }
            .textRole(.body)
        }
        .buttonStyle(SongRowButtonStyle(striped: striped, hovering: hovering && !isAdded, isCurrent: false))
        .disabled(isAdded)
        #if !os(tvOS)
        .onHover { hovering = $0 }
        #endif
        .accessibilityLabel(isAdded ? "\(song.title), added" : "Add \(song.title)")
        .accessibilityValue(detail(includingAlbum: true) ?? "")
    }

    private func detail(includingAlbum: Bool) -> String? {
        let parts = [MusicPlayer.artist(of: song), includingAlbum ? song.parentTitle : nil]
            .compactMap(\.self).filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
