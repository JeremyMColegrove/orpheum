import AppCore
import DesignSystem
import SwiftUI

/// The whole app, for every platform: the launch logo, onboarding, then Home. Each app target
/// puts this in its window with the `AppModel` in the environment.
public struct AppRoot: View {
    @Environment(AppModel.self) private var model

    public init() {}

    public var body: some View {
        @Bindable var model = model
        ZStack {
            Palette.background.ignoresSafeArea()
            switch model.phase {
            case .launching:
                LaunchLogoView(mode: model.settings.mode)
            case .signedOut:
                OnboardingFlow()
                    .transition(.opacity)
            case .signedIn:
                if let library = model.library {
                    SignedInRoot(library: library)
                        .transition(.opacity)
                } else {
                    LaunchLogoView(mode: model.settings.mode)
                }
            }
        }
        .animation(.easeInOut(duration: 0.35), value: phaseKey)
        .adaptiveMetrics()
        .preferredColorScheme(.dark)
        .tint(Palette.accent)
        #if !os(tvOS)
        // Not on Apple TV: a fixed text colour stops system rows (settings, menus) from turning
        // their text dark on the white focused background. Dark mode's own text is white anyway.
        .foregroundStyle(Palette.text)
        #endif
        .errorAlert($model.alert, retry: model.alertRetryAction)
        .sheet(isPresented: $model.showsUserSwitcher) {
            UserSwitcherScreen()
                .adaptiveMetrics()
                .preferredColorScheme(.dark)
        }
    }

    private var phaseKey: Int {
        switch model.phase {
        case .launching: 0
        case .signedOut: 1
        case .signedIn: 2
        }
    }
}

/// Signed in: the logo while the cache opens and servers connect, then the first-sync setup
/// screen (first launch only), then the app. The player covers everything while it plays.
struct SignedInRoot: View {
    @Bindable var library: LibraryModel
    @State private var introFinished = false
    /// Set when the first-sync screen showed, so it hands over to Home only once there's something.
    @State private var setupDone = false
    /// The player covers the screen: the shell underneath isn't drawn.
    @State private var shellHidden = false
    #if !os(macOS)
    /// The full-screen cover holding the player, Now Playing and the mode-switch logo is up. It
    /// stays up a moment after they've gone, while they fade out (`wantsCover`).
    @State private var coverPresented = false
    #endif
    /// Playlist sheets, the toast, and opening a playlist from anywhere.
    @State private var playlistCoordinator = PlaylistCoordinator()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.metrics) private var metrics

    var body: some View {
        ZStack {
            if !introFinished {
                LaunchLogoView(mode: library.mode)
                    .transition(.opacity)
            } else if needsSetup {
                SetupScreen(library: library) { setupDone = true }
                    .transition(.opacity)
            } else {
                MainShell(library: library)
                    // A new shell per mode: its sections, pages and scroll positions start fresh.
                    .id(library.mode)
                    // Not drawn at all under the player once it covers the screen: the shell's
                    // pictures, glass and animations would otherwise be composited behind every
                    // video frame. It stays alive, so Back returns to the same place.
                    .opacity(shellHidden ? 0 : 1)
                    .transition(.opacity)
            }
            #if os(macOS)
            // The Mac has no cover: the screens are layered over the shell, and the shell hides
            // the window's toolbar (its tabs) while they're up (`MainShell.isCovered`).
            CoverContent(library: library)
            #endif
        }
        .animation(.easeInOut(duration: 0.4), value: introFinished)
        .animation(.easeInOut(duration: 0.4), value: library.isSwitchingMode)
        // Hidden once the player has faded in over it; shown again as soon as the player starts
        // fading out (synchronously, so the shell is there in the fade's first frame).
        .onChange(of: library.nowPlaying == nil) { _, closed in
            guard closed else { return }
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { shellHidden = false }
        }
        .task(id: library.nowPlaying?.id) {
            guard library.nowPlaying != nil else { return }
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled, library.nowPlaying != nil { shellHidden = true }
        }
        #if os(macOS)
        .playlistPresentation(library, coordinator: playlistCoordinator)
        #else
        .playlistPresentation(library, coordinator: playlistCoordinator, isActive: !coverPresented)
        // iPhone, iPad, Apple TV: the player, Now Playing and the Watch / Listen logo are one
        // system full-screen presentation, so they cover the system tab bar, which draws above
        // anything layered over the tab view (owner, 2026-12-01). Apple TV: it also keeps focus
        // to itself (Back can't fall through to Home's first page and close the app), and the
        // focus engine gives focus back, on the way out, to what was focused under it. One cover
        // for all of them, since a cover can't be presented while another is dismissed (a video
        // started from Now Playing); the video ending shows Now Playing again in place.
        //
        // The cover comes and goes without the system's slide, on a clear background: what's in
        // it fades (or slides) in over the shell once it's up, and out before it goes.
        .fullScreenCover(isPresented: coverBinding) {
            CoverContent(library: library)
                .presentationBackground(.clear)
                // The logo can't be dismissed; it goes when the switch is done.
                .interactiveDismissDisabled(library.isSwitchingMode)
                // The shell can't present an alert while the cover is up: this one shows it instead.
                .errorAlert($library.alert, retry: library.alertRetryAction)
                // Save Queue as Playlist from Up Next, and its toast.
                .playlistPresentation(library, coordinator: playlistCoordinator, isActive: coverPresented)
        }
        .task(id: wantsCover) {
            if wantsCover {
                setCoverPresented(true)
            } else if coverPresented {
                // Long enough for the slowest fade out (the player's, to Home).
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled, !wantsCover { setCoverPresented(false) }
            }
        }
        #endif
        .errorAlert($library.alert, retry: library.alertRetryAction)
        .environment(library)
        .environment(playlistCoordinator)
        .task {
            // About 2 s, as the cache loads and servers connect; a moment under Reduce Motion. Then
            // up to a second more for Home's first read, so Home appears whole rather than
            // filling in under the crossfade.
            try? await Task.sleep(for: reduceMotion ? .milliseconds(400) : Motion.logoDuration)
            for _ in 0..<20 where !(library.mode == .watch ? library.home.hasLoaded : library.musicHome.hasLoaded) {
                try? await Task.sleep(for: .milliseconds(50))
            }
            introFinished = true
        }
        // The first hero's pictures, as soon as its server connects (usually during the logo).
        .task(id: firstHeroKey) {
            guard !introFinished, let item = library.home.featured.first else { return }
            library.prefetchHero(item, metrics: metrics)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: library.appBecameActive()
            case .background: library.appEnteredBackground()
            default: break
            }
        }
    }

    #if !os(macOS)
    /// A video plays, Now Playing shows, or Watch and Listen are switching.
    private var wantsCover: Bool {
        library.nowPlaying != nil || library.music.showsNowPlaying || library.isSwitchingMode
    }

    /// Presented and dismissed without the system's animation: the content does its own.
    private func setCoverPresented(_ presented: Bool) {
        guard coverPresented != presented else { return }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { coverPresented = presented }
    }

    /// The screens close themselves (the player fades to black first), so the setter only
    /// records a system dismissal (Apple TV's Back on Now Playing).
    private var coverBinding: Binding<Bool> {
        Binding(
            get: { coverPresented },
            set: { shown in
                guard !shown else { return }
                coverPresented = false
                if library.nowPlaying == nil { library.music.showsNowPlaying = false }
            })
    }
    #endif

    /// Changes when the first hero title or its server's connection does.
    private var firstHeroKey: String {
        guard let item = library.home.featured.first else { return "" }
        return "\(item.id)|\(library.connectedBackend(for: item.id.serverID) != nil)"
    }

    /// First launch: nothing cached yet. Once Home has shown it never comes back this session.
    private var needsSetup: Bool {
        !setupDone && library.libraries.isEmpty
    }
}

/// What covers the shell, in front of it: Now Playing, the player, and the logo while Watch and
/// Listen switch. In the full-screen cover on iPhone, iPad and Apple TV; over the shell on the Mac.
private struct CoverContent: View {
    let library: LibraryModel
    /// In a cover: false until it's up, so what's in it comes in with its transition rather than
    /// appearing with the cover.
    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if appeared {
                if library.music.showsNowPlaying, library.nowPlaying == nil {
                    NowPlayingScreen(music: library.music, settings: library.settings)
                        .transition(nowPlayingTransition)
                        .zIndex(5)
                }
                if let player = library.nowPlaying {
                    PlayerScreen(model: player)
                        .transition(.opacity)
                        .zIndex(10)
                }
                if library.isSwitchingMode {
                    // Switching between Watch and Listen: the launch logo again, over everything,
                    // while what played fades out and the other mode loads (owner, 2026-11-30).
                    ZStack {
                        Palette.background.ignoresSafeArea()
                        // The mode is still the one being left here; the logo keeps the target it
                        // was shown with, so it doesn't flip back as the mode changes under its fade.
                        LaunchLogoView(mode: library.mode.other, from: library.mode)
                    }
                    .transition(.opacity)
                    .zIndex(20)
                }
            }
        }
        .animation(.easeInOut(duration: 0.4), value: library.isSwitchingMode)
        .animation(nowPlayingAnimation, value: library.music.showsNowPlaying)
        // In quickly; out more slowly, from the player's black (it faded to black first) to Home.
        .animation(.easeInOut(duration: library.nowPlaying == nil ? 0.5 : 0.25), value: library.nowPlaying?.id)
        .onAppear {
            withAnimation(entryAnimation) { appeared = true }
        }
    }

    private var nowPlayingTransition: AnyTransition {
        #if os(tvOS)
        .opacity
        #else
        .move(edge: .bottom).combined(with: .opacity)
        #endif
    }

    private var nowPlayingAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35)
    }

    /// The first thing in: each screen's own animation.
    private var entryAnimation: Animation {
        if library.isSwitchingMode { return .easeInOut(duration: 0.4) }
        if library.nowPlaying != nil { return .easeInOut(duration: 0.25) }
        return nowPlayingAnimation
    }
}
