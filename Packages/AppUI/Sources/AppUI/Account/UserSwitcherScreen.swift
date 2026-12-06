import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// Plex Home: pick a household member; protected members ask for their PIN (keypad, or typing on
/// Mac and iPhone). Never shown at launch: the app opens as the last user (owner).
struct UserSwitcherScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.metrics) private var metrics
    @State private var users: [HomeUser]?
    @State private var loadError: String?
    @State private var pinFor: HomeUser?
    @State private var pin = ""
    @State private var pinError: String?
    @State private var switching = false

    var body: some View {
        VStack(spacing: metrics.rowSpacing) {
            Text("Switch User").textRole(.title)
            if let users {
                if users.isEmpty {
                    Text("This account has no other Home users.").textRole(.body).foregroundStyle(Palette.textSecondary)
                } else {
                    userRow(users)
                }
            } else if let loadError {
                StatusPanel(systemImage: "person.2.slash", title: "Couldn't Load Users", message: loadError) {
                    Button("Try Again") { Task { await load() } }
                        .actionButton(.primary, fillsWidth: true)
                }
            } else {
                LoadingView()
                    .frame(height: 200)
            }
            if let user = pinFor {
                pinEntry(for: user)
            }
            if metrics.layout != .tv {
                Button("Cancel") { dismiss() }
                    .actionButton(.secondary)
                    .shortcut(.escape, modifiers: [])
            }
        }
        .padding(metrics.screenMargin)
        .frame(minWidth: metrics.layout == .regular ? 620 : nil, maxWidth: .infinity, maxHeight: metrics.layout == .tv ? .infinity : nil)
        .background(Palette.background)
        .task { await load() }
        #if os(macOS)
        .onKeyPress(characters: .decimalDigits) { press in
            guard let user = pinFor, let digit = Int(press.characters) else { return .ignored }
            add(digit, for: user)
            return .handled
        }
        .onKeyPress(.delete) {
            guard pinFor != nil, !pin.isEmpty else { return .ignored }
            pin.removeLast()
            return .handled
        }
        #endif
    }

    private func userRow(_ users: [HomeUser]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: metrics.cardSpacing * 1.4) {
                ForEach(users) { user in
                    Button { choose(user) } label: {
                        VStack(spacing: metrics.captionSize * 0.6) {
                            Avatar(name: user.name, imageURL: user.avatar, size: avatarSize, rounded: true)
                                .overlay(alignment: .bottomTrailing) {
                                    if user.isProtected {
                                        Image(systemName: "lock.fill")
                                            .font(.system(size: avatarSize * 0.14))
                                            .padding(avatarSize * 0.07)
                                            .background(Palette.raised, in: Circle())
                                            .offset(x: 6, y: 6)
                                    }
                                }
                                .cardFocusTarget()
                            Text(user.name).textRole(.headline).foregroundStyle(Palette.text).lineLimit(1)
                            Text(model.isCurrentUser(user) ? "Current" : user.isRestricted ? "Managed" : " ")
                                .textRole(.caption)
                                .foregroundStyle(Palette.textTertiary)
                        }
                        .frame(width: avatarSize * 1.15)
                    }
                    .buttonStyle(TileButtonStyle())
                    .disabled(switching || model.isCurrentUser(user))
                    .accessibilityLabel(user.name + (user.isProtected ? ", needs PIN" : "") + (model.isCurrentUser(user) ? ", current" : ""))
                }
            }
            .padding(.horizontal, metrics.screenMargin)
            .padding(.vertical, 24)
        }
        .scrollClipDisabled()
        .focusGroup()
    }

    private var avatarSize: CGFloat {
        switch metrics.layout {
        case .tv: 170
        case .regular: 96
        case .compact: 84
        }
    }

    private func pinEntry(for user: HomeUser) -> some View {
        VStack(spacing: metrics.bodySize) {
            Text("Enter \(user.name)\u{2019}s PIN").textRole(.headline).foregroundStyle(Palette.textSecondary)
            PinDots(count: pin.count)
            if let pinError {
                Text(pinError).textRole(.caption).foregroundStyle(Palette.error)
            }
            PinPad(onDigit: { add($0, for: user) }, onDelete: { if !pin.isEmpty { pin.removeLast() } })
                .disabled(switching)
        }
        .transition(.opacity)
    }

    private func load() async {
        loadError = nil
        do {
            users = try await model.homeUsers()
        } catch {
            loadError = AlertContent.forError(error).displayMessage
        }
    }

    private func choose(_ user: HomeUser) {
        if user.isProtected {
            pinFor = user
            pin = ""
            pinError = nil
        } else {
            perform(user, pin: nil)
        }
    }

    private func add(_ digit: Int, for user: HomeUser) {
        guard pin.count < 4 else { return }
        pin.append(String(digit))
        pinError = nil
        if pin.count == 4 { perform(user, pin: pin) }
    }

    private func perform(_ user: HomeUser, pin: String?) {
        switching = true
        Task {
            defer { switching = false }
            do {
                try await model.switchUser(to: user, pin: pin)
                dismiss()
            } catch MediaError.wrongPIN {
                pinError = "Wrong PIN. Try again."
                self.pin = ""
            } catch {
                model.alert = .forError(error)
                dismiss()
            }
        }
    }
}
