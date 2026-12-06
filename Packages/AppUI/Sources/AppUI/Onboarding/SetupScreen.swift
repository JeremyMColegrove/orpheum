import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// First launch: "Setting up your library…" while servers connect and the first full sync runs,
/// with each server's state. If nothing can be shown it explains why: unreachable, remote
/// streaming not allowed, or no libraries.
struct SetupScreen: View {
    let library: LibraryModel
    let finished: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.metrics) private var metrics

    var body: some View {
        Group {
            switch state {
            case .working:
                progress
            case let .problem(server, problem):
                problemPanel(server: server, problem: problem)
            case .noServers:
                StatusPanel(systemImage: "server.rack", title: "No Servers Yet",
                            message: "This account doesn't have any media servers, and none have been shared with it. Set one up, or ask a server's owner to share theirs.") {
                    retryButtons
                }
            case let .listingFailed(message):
                StatusPanel(systemImage: "wifi.slash", title: "Can't Find Your Servers", message: message) {
                    retryButtons
                }
            case .noLibraries:
                StatusPanel(systemImage: "rectangle.stack", title: "No Libraries Yet",
                            message: "You're connected, but this account can't see any movie or TV libraries. Add one on your server, or ask the server's owner to share theirs.") {
                    Button("Check Again") { library.syncNow() }
                        .actionButton(.primary, fillsWidth: true)
                        .defaultAction()
                    Button("Sign Out") { model.signOut() }
                        .actionButton(.secondary, fillsWidth: true)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: library.libraries.isEmpty, initial: true) { _, empty in
            if !empty, !library.sync.isSyncing { finished() }
        }
        .onChange(of: library.sync.isSyncing) { _, syncing in
            if !syncing, !library.libraries.isEmpty { finished() }
        }
    }

    private enum SetupState {
        case working
        case problem(LibraryModel.Server, LibraryModel.ConnectionProblem)
        case noServers
        case listingFailed(String)
        case noLibraries
    }

    private var state: SetupState {
        guard library.hasSettled else { return .working }
        if library.servers.isEmpty {
            if case let .failed(message) = library.serverListing { return .listingFailed(message) }
            return .noServers
        }
        let online = library.servers.filter { if case .online = $0.status { true } else { false } }
        if online.isEmpty, let failed = library.servers.first {
            return .problem(failed, library.problems[failed.id] ?? .unreachable)
        }
        if library.sync.isSyncing || !library.libraries.isEmpty { return .working }
        return library.sync.lastSyncedAt == nil ? .working : .noLibraries
    }

    private var progress: some View {
        VStack(spacing: metrics.bodySize * 1.8) {
            LogoMark(size: metrics.isTV ? 140 : 80)
            VStack(spacing: metrics.bodySize * 0.8) {
                Text("Setting up your library…").textRole(.title)
                ProgressBar(nil)
                Text("This happens once. After this, Orpheum opens straight away.")
                    .textRole(.body)
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: metrics.isTV ? 760 : 440)
            if !library.servers.isEmpty {
                VStack(spacing: 2) {
                    ForEach(library.servers) { server in
                        StatusRow(rowState(server), title: server.name, detail: rowDetail(server))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: metrics.cardRadius * 1.3))
                .frame(maxWidth: metrics.isTV ? 760 : 440)
            }
        }
        .padding(metrics.screenMargin)
    }

    private func rowState(_ server: LibraryModel.Server) -> StatusRow.State {
        switch server.status {
        case .connecting: return .working
        case .unavailable: return .failed
        case .online:
            return library.sync.states[server.id] == .syncing ? .working : .done
        }
    }

    private func rowDetail(_ server: LibraryModel.Server) -> String {
        switch server.status {
        case .connecting: return "Connecting…"
        case .unavailable: return "Unavailable"
        case let .online(kind):
            if library.sync.states[server.id] == .syncing { return "Reading libraries…" }
            switch kind {
            case .local: return "Connected · local"
            case .remote: return "Connected · remote"
            case .relay: return "Connected · relay"
            case nil: return "Connected"
            }
        }
    }

    @ViewBuilder
    private func problemPanel(server: LibraryModel.Server, problem: LibraryModel.ConnectionProblem) -> some View {
        switch problem {
        case .remoteStreamingNotAllowed:
            StatusPanel(systemImage: "lock", title: "Remote Streaming Isn't Allowed",
                        message: unavailableMessage(server) ?? "You're away from \(server.name)'s network, and it only streams at home to this account.") {
                retryButtons
            }
        case .unreachable, .other:
            StatusPanel(systemImage: "wifi.slash", title: "Can't Reach \u{201C}\(server.name)\u{201D}",
                        message: "It may be turned off or asleep, or on a network this device can't see. We tried every address the server offers.") {
                retryButtons
            }
        }
    }

    private var retryButtons: some View {
        Group {
            Button("Try Again") { Task { await library.refreshServers() } }
                .actionButton(.primary, fillsWidth: true)
                .defaultAction()
            Button("Sign Out") { model.signOut() }
                .actionButton(.secondary, fillsWidth: true)
        }
    }

    private func unavailableMessage(_ server: LibraryModel.Server) -> String? {
        if case let .unavailable(message) = server.status { return message }
        return nil
    }
}
