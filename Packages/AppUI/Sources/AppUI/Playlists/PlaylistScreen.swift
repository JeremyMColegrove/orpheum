import AppCore
import DesignSystem
import MediaCore
import SwiftUI
#if !os(tvOS)
import PhotosUI
#endif

/// A playlist's page, laid out like an album's: the cover (the user's picture or the server's
/// mosaic) beside its name, description, song count and length, and Play / Shuffle / ⋯ (stacked
/// and centred on iPhone), over a blur of the cover; then the songs. Choosing a song plays the
/// playlist from it. Smart playlists are read-only, with a Smart badge.
///
/// The page is one system list (owner, 2026-11-30), so the system keeps focus, deleting and
/// reordering; removing a song from its menu moves focus to the song above. Each song's menu has Move Up, Move
/// Down and Remove from This Playlist, sent at once; iPhone and iPad also swipe to delete.
///
/// Edit (in ⋯) turns the page itself into the editor, with no sheet: the name and description
/// become fields and the cover takes a new picture. iPhone and iPad: the list's own edit mode
/// (delete buttons, drag handles). Mac: drag a song to move it, ⊖ to remove it. Apple TV edits
/// only the name and description (its songs change from their menus). Nothing reaches the server
/// until Done; Cancel puts the page back as it was.
struct PlaylistScreen: View {
    let id: PlaylistID
    @Environment(LibraryModel.self) private var library
    @Environment(PlaylistCoordinator.self) private var coordinator
    @Environment(\.metrics) private var metrics
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closePage) private var closePage
    /// Seen at least once: if it then goes (deleted here or elsewhere), the page closes.
    @State private var seen = false
    /// Edit mode's changes, until Done or Cancel.
    @State private var session: PlaylistEditSession?
    /// The Add Songs panel is out.
    @State private var addingSongs = false

    private var playlists: PlaylistsModel { library.playlists }

    var body: some View {
        let playlist = playlists.playlist(id)
        GeometryReader { geometry in
            List {
                if let playlist {
                    PlaylistHeader(playlist: playlist, session: session, topSafeInset: geometry.safeAreaInsets.top,
                                   onEdit: { Task { await startEditing() } },
                                   onAddSongs: { addingSongs = true },
                                   onCancel: cancelEditing, onDone: finishEditing)
                        .padding(.bottom, metrics.rowSpacing * 1.5)
                        .plainListRow(inset: 0)
                    #if os(tvOS)
                    PlaylistSongs(playlist: playlist)
                    #else
                    if let session {
                        EditableSongs(session: session)
                    } else {
                        PlaylistSongs(playlist: playlist)
                    }
                    #endif
                }
                Color.clear.frame(height: metrics.screenMarginVertical * 2).plainListRow(inset: 0)
            }
            .pageList()
            #if os(iOS)
            // Edit: the list's own delete buttons and drag handles.
            .environment(\.editMode, .constant(session == nil ? .inactive : .active))
            #endif
            .reportsScrollOffset()
            .ignoresSafeArea(edges: .top)
            #if !os(tvOS)
            .refreshable { if session == nil { await playlists.refresh(id) } }
            #endif
        }
        .overlay {
            if playlist == nil, playlists.hasLoaded, !seen {
                StatusPanel(systemImage: "music.note.list", title: "Playlist Not Found",
                            message: "It may have been deleted on another device.")
            }
        }
        .background(Palette.background)
        .systemBackButton()
        // After the back button: the panel and its dimming go over the top bar's shade too.
        .addSongsPanel(isPresented: $addingSongs, id: id)
        #if os(tvOS)
        // Back while editing cancels the edit.
        .onExitCommand(perform: session == nil ? nil : { cancelEditing() })
        #endif
        .task { await playlists.open(id) }
        .onChange(of: playlist == nil, initial: true) { _, gone in
            if !gone { seen = true } else if seen { closePage(orElse: { dismiss() }) }
        }
        .onChange(of: coordinator.editRequest, initial: true) { _, request in
            guard request == id else { return }
            coordinator.editRequest = nil
            Task { await startEditing() }
        }
        .animation(.smooth(duration: 0.25), value: session == nil)
    }

    private func startEditing() async {
        guard session == nil else { return }
        if playlists.entries[id] == nil { await playlists.open(id) }
        guard let playlist = playlists.playlist(id), playlist.contentsAreEditable else { return }
        session = PlaylistEditSession(playlist: playlist, entries: playlists.entries[id] ?? [])
    }

    private func cancelEditing() { session = nil }

    private func finishEditing() {
        guard let session, session.canSave else { return }
        session.commit(to: playlists)
        self.session = nil
    }
}

// MARK: Edit mode

/// What edit mode has changed so far: the fields, a new picture, and the songs' order (with the
/// ones removed left out).
@MainActor
@Observable
final class PlaylistEditSession {
    let playlist: Playlist
    var title: String
    var summary: String
    /// A new picture, as JPEG.
    var image: Data?
    var order: [PlaylistEntry]
    private let original: [PlaylistEntryID]

    init(playlist: Playlist, entries: [PlaylistEntry]) {
        self.playlist = playlist
        title = playlist.title
        summary = playlist.summary ?? ""
        order = entries
        original = entries.map(\.id)
    }

    var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canSave: Bool { !trimmedTitle.isEmpty }

    func remove(_ entry: PlaylistEntryID) {
        withAnimation(.smooth(duration: 0.25)) { order.removeAll { $0.id == entry } }
    }

    /// The list's delete (iPhone, iPad).
    func remove(atOffsets offsets: IndexSet) {
        order.remove(atOffsets: offsets)
    }

    /// The list's reorder (a drag handle, or dragging a row on the Mac).
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        order.move(fromOffsets: source, toOffset: destination)
    }

    /// Sends what changed: name and description, the picture, then the removals (one toast) and the fewest moves that make the new order.
    func commit(to playlists: PlaylistsModel) {
        let id = playlist.id
        let newTitle = trimmedTitle == playlist.title ? nil : trimmedTitle
        let newSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let summaryChange = newSummary == (playlist.summary ?? "") ? nil : newSummary
        let image = image
        let kept = order.map(\.id)
        let original = original
        Task {
            if newTitle != nil || summaryChange != nil {
                await playlists.update(id, title: newTitle, summary: summaryChange)
            }
            if let image { await playlists.setImage(image, for: id) }
            guard kept != original else { return }
            let keptSet = Set(kept)
            let removed = original.filter { !keptSet.contains($0) }
            if !removed.isEmpty { await playlists.remove(removed, from: id) }
            let remaining = original.filter(keptSet.contains)
            if let moves = PlaylistReorder.moves(from: remaining, to: kept) {
                for move in moves { await playlists.move(move.entry, after: move.after, in: id) }
            }
        }
    }
}

// MARK: Header

private struct PlaylistHeader: View {
    let playlist: Playlist
    let session: PlaylistEditSession?
    let topSafeInset: CGFloat
    let onEdit: () -> Void
    let onAddSongs: () -> Void
    let onCancel: () -> Void
    let onDone: () -> Void
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    @Environment(\.pageTopInset) private var pageTopInset

    var body: some View {
        Group {
            if metrics.layout == .compact {
                VStack(spacing: metrics.bodySize * 0.6) {
                    cover(size: 260)
                        .padding(.bottom, metrics.bodySize * 0.4)
                    titleBlock(alignment: .center)
                    actions
                        .padding(.top, metrics.bodySize * 0.4)
                    // iPhone: the description under the buttons, across the page (as in Music).
                    if session == nil, let summary {
                        SummaryText(text: summary, lines: 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, metrics.bodySize * 0.4)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, metrics.screenMargin)
                .padding(.top, topSafeInset + metrics.pageHeaderTop)
            } else {
                HStack(alignment: .bottom, spacing: metrics.cardSpacing * 1.6) {
                    cover(size: metrics.layout == .tv ? 380 : 232)
                    VStack(alignment: .leading, spacing: metrics.bodySize * 0.55) {
                        titleBlock(alignment: .leading)
                        actions
                            .padding(.top, metrics.bodySize * 0.5)
                    }
                    .frame(maxWidth: metrics.heroTextWidth, alignment: .leading)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, metrics.screenMargin)
                .padding(.top, pageTopInset + metrics.pageHeaderTop)
            }
        }
        .padding(.bottom, metrics.bodySize * 0.5)
        .background(alignment: .top) {
            BlurredCover(url: library.imageURL(playlist.image, serverID: playlist.id.serverID,
                                               width: metrics.pixels(200), height: metrics.pixels(200)))
        }
    }

    private var summary: String? {
        guard let text = playlist.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    @ViewBuilder
    private var actions: some View {
        if let session {
            EditActions(canSave: session.canSave, onCancel: onCancel, onDone: onDone)
        } else {
            PlaylistActions(playlist: playlist, onEdit: onEdit, onAddSongs: onAddSongs)
        }
    }

    @ViewBuilder
    private func cover(size: CGFloat) -> some View {
        #if !os(tvOS)
        if let session {
            CoverPicker(playlist: playlist, session: session, size: size)
        } else {
            plainCover(size: size)
        }
        #else
        plainCover(size: size)
        #endif
    }

    private func plainCover(size: CGFloat) -> some View {
        PlaylistCover(playlist: playlist, pixels: Int(size * 2))
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: metrics.cardRadius, style: .continuous).strokeBorder(Palette.stroke, lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
    }

    @ViewBuilder
    private func titleBlock(alignment: HorizontalAlignment) -> some View {
        let centred = alignment == .center
        VStack(alignment: alignment, spacing: metrics.bodySize * 0.35) {
            if metrics.layout != .compact {
                Text(playlist.isSmart ? "SMART PLAYLIST" : "PLAYLIST")
                    .font(.system(size: metrics.captionSize, weight: .bold))
                    .tracking(1.2)
                    .foregroundStyle(Palette.textTertiary)
                    .accessibilityHidden(true)
            }
            if let session {
                EditFields(session: session, centred: centred)
            } else {
                Text(playlist.title)
                    .textRole(metrics.layout == .compact ? .title : .display)
                    .foregroundStyle(Palette.text)
                    .multilineTextAlignment(centred ? .center : .leading)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityLabel(playlist.isSmart ? "\(playlist.title), smart playlist" : playlist.title)
            }
            // The eyebrow says Smart on wide screens; iPhone has no eyebrow, so a badge here.
            MetadataLine([session.map { PlaylistText.songs($0.order.count, kind: playlist.kind) } ?? PlaylistText.summary(playlist)],
                         badges: playlist.isSmart && metrics.layout == .compact ? ["Smart"] : [])
            if !centred, session == nil, let summary {
                SummaryText(text: summary, lines: 3)
                    .padding(.top, metrics.bodySize * 0.3)
            }
            if session == nil, library.playlists.refreshing.contains(playlist.id), library.playlists.entries[playlist.id] != nil {
                Label("Updating…", systemImage: "arrow.triangle.2.circlepath")
                    .textRole(.caption)
                    .foregroundStyle(Palette.textTertiary)
            }
        }
    }
}

/// Edit mode's name and description, in place of the title and the description: each its own
/// soft field over the blurred cover, ringed while typing in it. Apple TV keeps the system fields.
private struct EditFields: View {
    @Bindable var session: PlaylistEditSession
    let centred: Bool
    @Environment(\.metrics) private var metrics
    @FocusState private var focus: Field?

    private enum Field { case name, description }

    var body: some View {
        VStack(alignment: centred ? .center : .leading, spacing: metrics.bodySize * 0.5) {
            #if os(tvOS)
            TextField("Name", text: $session.title, prompt: Text("Name"))
                .focused($focus, equals: .name)
                .accessibilityLabel("Playlist name")
            TextField("Description", text: $session.summary, prompt: Text("Add Description"))
                .focused($focus, equals: .description)
            #else
            TextField("Name", text: $session.title, prompt: Text("Playlist Name").foregroundStyle(Palette.textTertiary))
                .textRole(metrics.layout == .compact ? .title : .display)
                .foregroundStyle(Palette.text)
                .minimumScaleFactor(0.6)
                .focused($focus, equals: .name)
                .submitLabel(.next)
                .onSubmit { focus = .description }
                .modifier(FieldBackground(focused: focus == .name, centred: centred))
                .accessibilityLabel("Playlist name")
            TextField("Description", text: $session.summary,
                      prompt: Text("Add Description").foregroundStyle(Palette.textTertiary), axis: .vertical)
                .lineLimit(1...5)
                .textRole(.body)
                .foregroundStyle(Palette.textBody)
                .focused($focus, equals: .description)
                .modifier(FieldBackground(focused: focus == .description, centred: centred))
                .accessibilityLabel("Description")
            #endif
        }
        #if !os(tvOS)
        .textFieldStyle(.plain)
        .multilineTextAlignment(centred ? .center : .leading)
        #endif
        #if os(tvOS)
        // Edit is chosen in ⋯, which goes with edit mode: focus would fall to the tab bar. It goes
        // to the name instead, once the fields exist (the next update).
        .onAppear { Task { focus = .name } }
        #endif
        .animation(.easeOut(duration: 0.15), value: focus)
    }
}

#if !os(tvOS)
private struct FieldBackground: ViewModifier {
    let focused: Bool
    let centred: Bool
    @Environment(\.metrics) private var metrics

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: metrics.buttonRadius, style: .continuous)
        content
            .padding(.horizontal, metrics.bodySize * 0.75)
            .padding(.vertical, metrics.bodySize * 0.5)
            .frame(maxWidth: .infinity, alignment: centred ? .center : .leading)
            .background(Palette.text.opacity(focused ? 0.12 : 0.08), in: shape)
            .overlay(shape.strokeBorder(Palette.text.opacity(focused ? 0.35 : 0), lineWidth: 1))
    }
}
#endif

#if !os(tvOS)
/// Edit mode's cover: choosing it picks a photo, shown at once (sent on Done).
private struct CoverPicker: View {
    let playlist: Playlist
    let session: PlaylistEditSession
    let size: CGFloat
    @State private var photo: PhotosPickerItem?
    @State private var photoError: AlertContent?
    @Environment(\.metrics) private var metrics

    var body: some View {
        let chosen = session.image
        PhotosPicker(selection: $photo, matching: .images) {
            CoverPickerLabel(playlist: playlist, image: chosen, size: size)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Playlist picture")
        .accessibilityHint("Chooses a photo for the playlist")
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task {
                defer { photo = nil }   // the same photo can be chosen again
                do {
                    // nil: the photo has no image data Orpheum can take (e.g. not downloaded yet).
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        return photoError = Self.unusable("PH-NODATA")
                    }
                    guard let jpeg = PlaylistImage.jpeg(from: data) else { return photoError = Self.unusable("PH-DECODE") }
                    session.image = jpeg
                } catch is CancellationError {
                } catch {
                    ErrorReporter.shared.record(error, context: "Playlist.photo", shown: true)
                    photoError = Self.unusable(AlertContent.errorCode(for: error))
                }
            }
        }
        .errorAlert($photoError)
    }

    private static func unusable(_ code: String) -> AlertContent {
        AlertContent(title: "Couldn't Use This Photo",
                     message: "This photo couldn't be loaded. If it's in iCloud, wait for it to download, or choose another.",
                     code: code)
    }
}

private struct CoverPickerLabel: View {
    let playlist: Playlist
    let image: Data?
    let size: CGFloat
    @Environment(\.metrics) private var metrics

    var body: some View {
        Group {
            if let image, let cgImage = PlaylistImage.cgImage(from: image) {
                Image(decorative: cgImage, scale: 1).resizable().aspectRatio(contentMode: .fill)
            } else {
                PlaylistCover(playlist: playlist, pixels: Int(size * 2))
            }
        }
        .frame(width: size, height: size)
        // The cover stays in view; a glass pill at its foot says it can be changed.
        .overlay(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .center, endPoint: .bottom)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            Label(image == nil && !playlist.hasCustomImage ? "Choose Picture" : "Change Picture", systemImage: "photo")
                .font(.system(size: metrics.captionSize, weight: .semibold))
                .foregroundStyle(Palette.text)
                .padding(.horizontal, metrics.bodySize * 0.8)
                .padding(.vertical, metrics.bodySize * 0.4)
                .glassSurface(in: Capsule())
                .padding(.bottom, metrics.bodySize * 0.8)
        }
        .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: metrics.cardRadius, style: .continuous).strokeBorder(Palette.stroke, lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
        .contentShape(Rectangle())
    }
}
#endif

/// Play, Shuffle, and ⋯ (Add Songs, Edit, Delete) for a playlist that can be edited.
private struct PlaylistActions: View {
    let playlist: Playlist
    let onEdit: () -> Void
    let onAddSongs: () -> Void
    @Environment(LibraryModel.self) private var library
    @Environment(PlaylistCoordinator.self) private var coordinator
    @Environment(\.metrics) private var metrics

    var body: some View {
        let compact = metrics.layout == .compact
        let playlists: PlaylistsModel = library.playlists
        let id = playlist.id
        let empty = playlist.itemCount == 0 && (playlists.entries[id]?.isEmpty ?? true)
        HStack(spacing: metrics.cardSpacing * 0.5) {
            Button { Task { await playlists.play(id) } } label: { Label("Play", systemImage: "play.fill") }
                .actionButton(.primary, fillsWidth: compact)
                .defaultAction()
                .disabled(empty)
            Button { Task { await playlists.play(id, shuffled: true) } } label: { Label("Shuffle", systemImage: "shuffle") }
                .actionButton(.secondary, fillsWidth: compact)
                .disabled(empty)
            if playlist.contentsAreEditable {
                GlassMenu(round: true) {
                    if playlist.kind == .audio {
                        Button(action: onAddSongs) { Label("Add Songs", systemImage: "plus") }
                    }
                    Button(action: onEdit) { Label("Edit", systemImage: "pencil") }
                    Button(role: .destructive) { coordinator.confirmDelete(playlist) } label: {
                        Label("Delete Playlist…", systemImage: "trash")
                    }
                } label: {
                    GlassIcon("More", systemImage: "ellipsis")
                }
                .help("Add Songs, Edit or Delete")
            }
        }
        .focusGroup()
    }
}

/// Edit mode's Cancel and Done, where Play and Shuffle were.
private struct EditActions: View {
    let canSave: Bool
    let onCancel: () -> Void
    let onDone: () -> Void
    @Environment(\.metrics) private var metrics

    var body: some View {
        let compact = metrics.layout == .compact
        HStack(spacing: metrics.cardSpacing * 0.5) {
            Button("Cancel", action: onCancel)
                .actionButton(.secondary, fillsWidth: compact)
                #if !os(tvOS)
                .keyboardShortcut(.cancelAction)
                #endif
            Button("Done", action: onDone)
                .actionButton(.primary, fillsWidth: compact)
                .disabled(!canSave)
                #if !os(tvOS)
                .keyboardShortcut(.defaultAction)
                #endif
        }
        .focusGroup()
    }
}

// MARK: Songs

/// The songs, across the page like the Songs page's (an Album column on wide screens). Each row's
/// menu has Move Up, Move Down and Remove from This Playlist, except on smart playlists; iPhone
/// and iPad also swipe to delete.
private struct PlaylistSongs: View {
    let playlist: Playlist
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics
    /// The focused song, so removing one can hand focus to the song above.
    @FocusState private var focusedEntry: PlaylistEntryID?

    var body: some View {
        let playlists: PlaylistsModel = library.playlists
        let id = playlist.id
        let inset = metrics.screenMargin - (metrics.layout == .tv ? 20 : 12)
        if let entries = playlists.entries[id] {
            if entries.isEmpty {
                Group {
                    if playlists.refreshing.contains(id) {
                        LoadingView().frame(maxWidth: .infinity, minHeight: 240)
                    } else {
                        StatusPanel(systemImage: "music.note", title: playlist.isSmart ? "No Songs Match" : "No Songs Yet",
                                    message: playlist.isSmart ? "This smart playlist’s rules match nothing in your library right now."
                                        : "Choose Add Songs in ⋯, or Add to Playlist in any song, album or artist’s menu.")
                            .frame(minHeight: 280)
                    }
                }
                .plainListRow(inset: 0)
            } else {
                if metrics.layout != .compact {
                    SongListHeader(coverSize: metrics.layout == .tv ? 64 : 40)
                        .padding(.bottom, 4)
                        .plainListRow(inset: inset)
                }
                let editable = playlist.contentsAreEditable
                ForEach(Indexed(entries), id: \.element.id) { row in
                    let entry = row.element
                    let index = row.index
                    SongListRow(song: entry.item, showsAlbumColumn: true, striped: index.isMultiple(of: 2),
                                onRemove: editable ? {
                                    // Focus goes to the song above (the one below, for the first).
                                    let neighbour = index > 0 ? entries[index - 1].id
                                        : index + 1 < entries.count ? entries[index + 1].id : nil
                                    remove([entry.id], focusing: neighbour)
                                } : nil,
                                onMoveUp: editable && index > 0 ? {
                                    move(entry.id, after: index >= 2 ? entries[index - 2].id : nil)
                                } : nil,
                                onMoveDown: editable && index < entries.count - 1 ? {
                                    move(entry.id, after: entries[index + 1].id)
                                } : nil) { _ in
                        Task { await playlists.play(id, from: entry.id) }
                    }
                    .focused($focusedEntry, equals: entry.id)
                    .plainListRow(inset: inset)
                }
                .onDelete(perform: editable ? { offsets in remove(offsets.map { entries[$0].id }) } : nil)
            }
        } else {
            LoadingView().frame(maxWidth: .infinity, minHeight: 240).plainListRow(inset: 0)
        }
    }

    private func remove(_ entries: [PlaylistEntryID], focusing neighbour: PlaylistEntryID? = nil) {
        let playlists: PlaylistsModel = library.playlists
        let id = playlist.id
        Task {
            await playlists.remove(entries, from: id)
            // Once the row is gone (and the menu has handed focus back): else focus is lost.
            if let neighbour { focusedEntry = neighbour }
        }
    }

    private func move(_ entry: PlaylistEntryID, after: PlaylistEntryID?) {
        let playlists: PlaylistsModel = library.playlists
        let id = playlist.id
        Task { await playlists.move(entry, after: after, in: id) }
    }
}

#if !os(tvOS)
/// Edit mode's songs. iPhone and iPad: the list's own delete buttons and drag handles. Mac: drag a
/// row to move it; ⊖ at its left removes it.
private struct EditableSongs: View {
    let session: PlaylistEditSession
    @Environment(\.metrics) private var metrics

    var body: some View {
        let inset = metrics.screenMargin - 12
        if session.order.isEmpty {
            Text("No Songs")
                .textRole(.body)
                .foregroundStyle(Palette.textTertiary)
                .frame(maxWidth: .infinity, minHeight: 120)
                .plainListRow(inset: inset)
        }
        ForEach(Indexed(session.order), id: \.element.id) { row in
            EditableSongRow(entry: row.element, session: session, striped: row.index.isMultiple(of: 2))
                .plainListRow(inset: inset)
        }
        .onDelete { session.remove(atOffsets: $0) }
        .onMove { session.move(fromOffsets: $0, toOffset: $1) }
    }
}

private struct EditableSongRow: View {
    let entry: PlaylistEntry
    let session: PlaylistEditSession
    let striped: Bool
    @Environment(LibraryModel.self) private var library
    @Environment(\.metrics) private var metrics

    var body: some View {
        HStack(spacing: metrics.bodySize * 0.8) {
            #if os(macOS)
            removeButton
            #endif
            content
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(striped ? Palette.surface.opacity(0.55) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    #if os(macOS)
    /// The system's red remove control.
    private var removeButton: some View {
        Button { session.remove(entry.id) } label: {
            Image(systemName: "minus.circle.fill")
                .font(.system(size: 20))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .red)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove \(entry.item.title)")
        .help("Remove from Playlist")
    }
    #endif

    private var content: some View {
        let size: CGFloat = 40
        return HStack(spacing: metrics.bodySize * 0.8) {
            RemoteImage(url: library.music.artworkURL(for: entry.item, size: metrics.pixels(Int(size * 2))),
                        maxPixelSize: metrics.pixels(Int(size * 2)), systemImage: "music.note")
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius * 0.45, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.item.title)
                    .fontWeight(.medium)
                    .foregroundStyle(Palette.text)
                if let artist = MusicPlayer.artist(of: entry.item) {
                    Text(artist).textRole(.caption).foregroundStyle(Palette.textSecondary)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let duration = entry.item.duration, duration > 0 {
                Text(ItemText.clock(duration))
                    .textRole(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Palette.textTertiary)
                    .frame(minWidth: metrics.bodySize * 3, alignment: .trailing)
            }
        }
        .textRole(.body)
        .accessibilityElement(children: .combine)
    }
}
#endif
