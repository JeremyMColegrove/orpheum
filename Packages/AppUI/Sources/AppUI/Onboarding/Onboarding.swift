import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// Signed out: the welcome screen, then the link-code sign-in.
struct OnboardingFlow: View {
    @Environment(AppModel.self) private var model
    @State private var signingIn = false

    var body: some View {
        ZStack {
            if signingIn {
                SignInScreen(back: {
                    model.signIn?.cancel()
                    signingIn = false
                })
                .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                WelcomeScreen(serviceName: "Plex") {
                    signingIn = true
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: signingIn)
    }
}

/// One action: "Sign in with Plex". No backend picker until a second backend ships.
struct WelcomeScreen: View {
    let serviceName: String
    let signIn: () -> Void
    @Environment(\.metrics) private var metrics
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            PosterWallBackground()
            VStack(spacing: metrics.bodySize) {
                Spacer()
                Wordmark(size: metrics.layout == .tv ? 88 : metrics.layout == .regular ? 56 : 44)
                Text("Everything on your server, beautifully played.")
                    .textRole(.headline)
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
                Button("Sign in with \(serviceName)", action: signIn)
                    .actionButton(.accent, fillsWidth: metrics.layout == .compact)
                    .focused($focused)
                    .defaultAction()
                    .padding(.top, metrics.bodySize * 1.5)
                    .frame(maxWidth: metrics.layout == .compact ? .infinity : nil)
                Spacer()
                Text("Orpheum isn't affiliated with \(serviceName). You need a \(serviceName) account and a media server.")
                    .textRole(.caption)
                    .foregroundStyle(Palette.textTertiary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, metrics.screenMargin)
            .padding(.vertical, metrics.screenMarginVertical)
        }
        .onAppear { focused = true }
    }
}

/// The welcome screen's backdrop: a dim, tilted wall of tiles under a radial shade that's darkest
/// at the edges. Also behind the launch logo and the settings pages.
struct PosterWallBackground: View {
    @Environment(\.metrics) private var metrics

    var body: some View {
        ZStack {
            Palette.background
            PosterWall()
            RadialGradient(colors: [Palette.background.opacity(0.55), Palette.background.opacity(0.96)],
                           center: .center, startRadius: 0, endRadius: metrics.layout == .tv ? 1100 : 700)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A slow, dim wall of tiles behind the welcome screen (no artwork before sign-in).
private struct PosterWall: View {
    private static let tones = Palette.wallTones

    var body: some View {
        GeometryReader { geometry in
            let columns = max(4, Int(geometry.size.width / 170))
            let width = geometry.size.width * 1.2 / CGFloat(columns)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(width), spacing: 18), count: columns), spacing: 18) {
                ForEach(0..<(columns * 5), id: \.self) { index in
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Self.tones[(index * 5 + index / 4) % Self.tones.count])
                        .aspectRatio(2.0 / 3.0, contentMode: .fit)
                }
            }
            .rotationEffect(.degrees(-6))
            .scaleEffect(1.15)
            .opacity(0.35)
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .accessibilityHidden(true)
    }
}

/// Link-code sign-in. TV: the code and a QR code that opens the link page with it filled in.
/// iPhone and Mac: a button that opens that page in the browser, with the code to type as a fallback.
struct SignInScreen: View {
    let back: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.metrics) private var metrics
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button(action: back) { GlassIcon("Back", systemImage: "chevron.left") }
                    .glassIconButton()
                    .accessibilityLabel("Back")
                    .shortcut(.escape, modifiers: [])
                Spacer()
                Wordmark(size: metrics.layout == .tv ? 52 : 30)
                Spacer()
                Color.clear.frame(width: metrics.iconButtonSize, height: 1)
            }
            Spacer(minLength: metrics.bodySize)
            content
                .frame(maxWidth: .infinity)
            Spacer(minLength: metrics.bodySize)
        }
        .padding(.horizontal, metrics.screenMargin)
        .padding(.vertical, metrics.screenMarginVertical)
        .onAppear { if model.signIn == nil { model.beginSignIn() } }
        #if os(tvOS)
        .onExitCommand(perform: back)
        #endif
    }

    private var serviceName: String { model.signIn?.serviceName ?? "Plex" }

    @ViewBuilder
    private var content: some View {
        switch model.signIn?.state ?? .requestingCode {
        case .requestingCode, .finished:
            LoadingView("Getting a sign-in code…")
        case let .waiting(link):
            if metrics.layout == .tv {
                TVLinkLayout(link: link, serviceName: serviceName)
            } else {
                BrowserLinkLayout(link: link, serviceName: serviceName, open: { openURL(link.prefilledURL ?? link.url) })
            }
        case let .failed(message):
            StatusPanel(systemImage: "exclamationmark.triangle", title: "Couldn't Sign In", message: message) {
                Button("Try Again") { model.signIn?.start() }
                    .actionButton(.primary, fillsWidth: true)
                    .defaultAction()
            }
        }
    }
}

private struct TVLinkLayout: View {
    let link: LinkCode
    let serviceName: String
    @Environment(\.metrics) private var metrics

    var body: some View {
        HStack(alignment: .center, spacing: 120) {
            VStack(alignment: .leading, spacing: 36) {
                Text("Sign in with \(serviceName)").textRole(.title).font(.system(size: 60, weight: .heavy))
                StepLine(number: 1, text: "Scan the code with your phone's camera.")
                StepLine(number: 2, text: "Sign in to \(serviceName) if you're asked. The code is already filled in, so just confirm.")
                CodeBox(link: link)
                WaitingLine(link: link)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let url = link.prefilledURL {
                VStack(spacing: 24) {
                    QRCodeView(url.absoluteString)
                        .frame(width: 520, height: 520)
                        .accessibilityLabel("QR code that opens \(link.displayText) with the code filled in")
                    Text("Opens \(link.displayText) with code \(link.code)").textRole(.caption).foregroundStyle(Palette.textTertiary)
                }
            }
        }
        .padding(.horizontal, 60)
    }
}

private struct BrowserLinkLayout: View {
    let link: LinkCode
    let serviceName: String
    let open: () -> Void
    @Environment(\.metrics) private var metrics
    @State private var copied = false

    var body: some View {
        VStack(spacing: metrics.bodySize * 1.4) {
            Text("Sign in with \(serviceName)").textRole(.title).multilineTextAlignment(.center)
            Text("We'll open \(link.displayText) in your browser with your code filled in. Confirm there, and this \(deviceWord) continues by itself.")
                .textRole(.body)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            Button(action: open) { Label("Open \(link.displayText)", systemImage: "safari") }
                .actionButton(.primary, fillsWidth: metrics.layout == .compact)
                .defaultAction()
            CodeBox(link: link)
                .frame(maxWidth: 460)
            HStack(spacing: 12) {
                if PlatformActions.canCopy {
                    Button(copied ? "Copied" : "Copy Code") {
                        PlatformActions.copy(link.code)
                        copied = true
                    }
                    .actionButton(.secondary)
                    .shortcut("c")
                }
            }
            WaitingLine(link: link)
        }
        .frame(maxWidth: 560)
    }

    private var deviceWord: String {
        #if os(iOS)
        "iPhone"
        #else
        "window"
        #endif
    }
}

private struct StepLine: View {
    let number: Int
    let text: String
    @Environment(\.metrics) private var metrics

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 22) {
            Text("\(number)")
                .font(.system(size: metrics.captionSize, weight: .bold))
                .frame(width: 48, height: 48)
                .background(Palette.raised, in: Circle())
            Text(text).font(.system(size: 31)).foregroundStyle(Palette.textSecondary)
        }
    }
}

private struct CodeBox: View {
    let link: LinkCode
    @Environment(\.metrics) private var metrics

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.captionSize * 0.6) {
            Text("Or go to \(Text(link.displayText).foregroundStyle(Palette.text).bold()) and enter")
                .textRole(.caption)
                .foregroundStyle(Palette.textTertiary)
            Text(link.code)
                .font(.system(size: metrics.layout == .tv ? 96 : 48, weight: .heavy).monospaced())
                .tracking(metrics.layout == .tv ? 16 : 8)
                .foregroundStyle(Palette.text)
                .accessibilityLabel("Code")
                .accessibilityValue(link.code.map(String.init).joined(separator: ", "))
        }
        .padding(.horizontal, metrics.bodySize * 1.2)
        .padding(.vertical, metrics.bodySize)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: metrics.cardRadius * 1.3))
    }
}

private struct WaitingLine: View {
    let link: LinkCode
    @Environment(\.metrics) private var metrics

    var body: some View {
        HStack(spacing: 14) {
            ProgressView().tint(Palette.accent)
            if let expiresAt = link.expiresAt {
                CountdownText("Waiting for you to link… New code in", until: expiresAt)
            } else {
                Text("Waiting for you to link…")
            }
        }
        .textRole(.caption)
        .foregroundStyle(Palette.textTertiary)
    }
}
