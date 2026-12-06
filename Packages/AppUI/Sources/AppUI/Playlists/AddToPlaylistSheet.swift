import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// "Add to Playlist": search, New Playlist at the top, then the item's server's playlists, most
/// recently changed first. A playlist that already holds everything being added is greyed out
/// (Plex can't hold a song twice, so there's no "add anyway"). Choosing one adds and closes; the
/// toast confirms.
struct AddToPlaylistSheet: View {
    let items: [MediaItem]
    @Environment(LibraryModel.self) private var library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.metrics) private var metrics
    @State private var choices: [PlaylistsModel.Choice]?
    @State private var loadError: AlertContent?
    @State private var attempt = 0
    @State private var query = ""
    @State private var creating = false

    var body: some View {
        NavigationStack {
            List {
                #if os(tvOS)
                Section {
                    TextField("Find a Playlist", text: $query)
                }
                #endif
                Section {
                    Button { creating = true } label: {
                        PickerRow(title: "New Playlist", detail: nil, systemImage: "plus") { EmptyView() }
                    }
                }
                Section {
                    if let choices {
                        let shown = filtered(choices)
                        if shown.isEmpty {
                            Text(choices.isEmpty ? "No playlists yet." : "No playlists match “\(query)”.")
                                .foregroundStyle(Palette.textSecondary)
                        }
                        ForEach(shown) { choice in
                            Button { add(to: choice.playlist) } label: {
                                PickerRow(title: choice.playlist.title,
                                          detail: choice.alreadyHoldsAll ? alreadyThere : PlaylistText.songs(choice.playlist.itemCount, kind: choice.playlist.kind),
                                          systemImage: nil) {
                                    PlaylistCover(playlist: choice.playlist, pixels: 120)
                                }
                                .opacity(choice.alreadyHoldsAll ? 0.4 : 1)
                            }
                            .disabled(choice.alreadyHoldsAll)
                            .accessibilityHint(choice.alreadyHoldsAll ? "" : "Adds \(subject) to this playlist")
                        }
                    } else if let loadError {
                        // New Playlist above still works; only the list couldn't be read.
                        InlineErrorRow("\(loadError.title). \(loadError.displayMessage)") { attempt += 1 }
                    } else {
                        HStack { Spacer(); ProgressView(); Spacer() }
                    }
                } header: {
                    Text(subject).textCase(nil)
                }
            }
            #if !os(tvOS)
            .searchable(text: $query, prompt: "Find a Playlist")
            #endif
            #if os(macOS)
            .listStyle(.inset)
            #endif
            .navigationTitle("Add to Playlist")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .newPlaylistAlert(isPresented: $creating, library: library, items: items) { _ in dismiss() }
            .task(id: attempt) {
                loadError = nil
                do {
                    choices = try await library.playlists.choices(for: items)
                } catch is CancellationError {
                } catch {
                    ErrorReporter.shared.record(error, context: "Playlists.choices", shown: true)
                    loadError = .forError(error)
                }
            }
        }
    }

    private var alreadyThere: String {
        items.count == 1 && items[0].type == .track ? "Already added" : "Already has these songs"
    }

    /// What's being added: the song, album or artist's name, else "3 songs".
    private var subject: String {
        if items.count == 1 { return "“\(items[0].title)”" }
        return "\(items.count) songs"
    }

    private func filtered(_ choices: [PlaylistsModel.Choice]) -> [PlaylistsModel.Choice] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return choices }
        return choices.filter { $0.playlist.title.localizedStandardContains(text) }
    }

    private func add(to playlist: Playlist) {
        let playlists: PlaylistsModel = library.playlists
        let items = items
        Task { await playlists.add(items, to: playlist.id) }
        dismiss()
    }
}

/// A row of the picker: a small cover (or a symbol), the name, and a line under it.
private struct PickerRow<Cover: View>: View {
    let title: String
    let detail: String?
    let systemImage: String?
    @ViewBuilder let cover: () -> Cover
    @Environment(\.metrics) private var metrics

    var body: some View {
        let size: CGFloat = metrics.layout == .tv ? 72 : 44
        HStack(spacing: metrics.bodySize * 0.8) {
            Group {
                if let systemImage {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Palette.raised)
                        Image(systemName: systemImage)
                            .font(.system(size: size * 0.42, weight: .semibold))
                            .foregroundStyle(Palette.accent)
                    }
                } else {
                    cover()
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(Palette.text).lineLimit(1)
                if let detail {
                    Text(detail).font(.system(size: metrics.captionSize)).foregroundStyle(Palette.textSecondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// New Playlist as a small system alert: a name field, Create and Cancel. With songs, it goes on
/// their server; made empty with more than one music server, there's a Create button per server
/// (a playlist holds music from one server). The server's answer comes after the alert closes;
/// a failure shows as the playlists' alert.
private struct NewPlaylistAlert: ViewModifier {
    @Binding var isPresented: Bool
    let library: LibraryModel
    let items: [MediaItem]
    let onCreated: (Playlist) -> Void
    @State private var title = ""

    func body(content: Content) -> some View {
        content
            .alert("New Playlist", isPresented: $isPresented) {
                TextField("Name", text: $title, prompt: Text("My Playlist"))
                    .submitLabel(.done)
                let servers = items.isEmpty ? Self.musicServers(library) : []
                if servers.count > 1 {
                    ForEach(servers, id: \.self) { id in
                        Button("Create on \(library.serverName(id) ?? id)") { create(on: id) }
                            .disabled(trimmed.isEmpty)
                    }
                } else {
                    Button("Create") { create(on: servers.first) }
                        .disabled(trimmed.isEmpty)
                        .defaultAction()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                if !items.isEmpty {
                    Text(items.count == 1 ? "With “\(items[0].title)”." : "With \(items.count) songs.")
                }
            }
            .onChange(of: isPresented) { _, shown in if shown { title = "" } }
    }

    private var trimmed: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Servers with a music library.
    private static func musicServers(_ library: LibraryModel) -> [String] {
        var seen = Set<String>()
        return library.libraries.filter { $0.type == .artist }.map(\.serverID).filter { seen.insert($0).inserted }
    }

    private func create(on serverID: String?) {
        let name = trimmed
        guard !name.isEmpty, !items.isEmpty || serverID != nil else { return }
        let playlists: PlaylistsModel = library.playlists
        let items = items
        let onCreated = onCreated
        Task {
            if let made = await playlists.create(title: name, kind: .audio, items: items, serverID: items.isEmpty ? serverID : nil) {
                onCreated(made)
            }
        }
    }
}

extension View {
    /// The New Playlist alert for `items` (empty: an empty playlist).
    func newPlaylistAlert(isPresented: Binding<Bool>, library: LibraryModel, items: [MediaItem],
                          onCreated: @escaping (Playlist) -> Void = { _ in }) -> some View {
        modifier(NewPlaylistAlert(isPresented: isPresented, library: library, items: items, onCreated: onCreated))
    }
}
