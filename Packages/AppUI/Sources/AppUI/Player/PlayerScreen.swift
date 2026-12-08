import AppCore
import DesignSystem
import MediaCore
import SwiftUI

/// The player, over everything. Apple TV-style chrome that fades away (title, scrub bar with
/// thumbnails and chapter marks, "Ends at", a compact stats line) and the best of Netflix (large
/// Skip Intro/Credits, the next-episode card, an episode list in the panel).
///
/// Input — Mac: space play/pause, ←/→ 10 s (⇧ 60 s), `s`/`a` cycle subtitles/audio, `f` full
/// screen, `i` stats, `d` diagnostics (Debug), Esc leaves full screen, then the player.
/// Apple TV: a click shows the controls, then toggles; play/pause always toggles; left/right clicks skip 10 s (paused: move the scrub head
/// 10 s); a swipe (playing or paused) scrubs freely with thumbnails, faster the faster the swipe,
/// and glides on after the finger lifts until a touch catches it (click to jump there, Back to
/// cancel); swipe up (controls showing) for the Subtitles, Audio and Quality
/// buttons, whose system menus open beside them; swipe down for the Info / Episodes panel
/// (subtitle timing and audio delay are there, on every device); Back leaves the buttons, closes the panel or hides the controls, then the player (hidden controls: one Back leaves; a snap double Back leaves from anywhere). iPhone: tap shows the controls; drag to scrub.
struct PlayerScreen: View {
    @Bindable var model: PlayerModel
    /// Whether the controls show (the rules shared with Now Playing: idle hiding, Back, holds).
    @State private var controls = PlayerControls(hideDelay: nil)
    /// The current title has played at least once (its first start hides the controls sooner).
    @State private var hasStarted = false
    @State private var scrub = ScrubPosition()
    @State private var showsSpinner = false
    @State private var panel: PlayerPanel.Tab?
    /// A small window (Mac): only back 10, play/pause, forward 10, like Picture in Picture.
    @State private var isMini = false
    @FocusState private var focus: PlayerFocus?
    /// Apple TV: focus is in the option buttons (or a menu or the sync control opened from them).
    /// The surface then can't take focus, so up from the buttons stays there; it's what the focus
    /// engine picked before, since the surface covers the screen.
    @State private var inOptions = false
    /// The subtitle timing or audio delay popup is open (the controls put away under it).
    @State private var sync: SyncKind?
    /// The value chosen in it, applied only by Done.
    @State private var syncDraft: Double = 0
    /// The panel is back from the sync popup: it opens on Timing, focus on the button used.
    @State private var panelReturn: SyncKind?
    /// Apple TV: a scrub still gliding after the finger left the remote.
    @State private var glide: Task<Void, Never>?
    /// When a scrub was last committed: one click can arrive twice (SwiftUI's tap and the
    /// remote's own select), and the second must not pause again.
    @State private var lastCommit = Date.distantPast
    @Environment(\.metrics) private var metrics
    @Environment(LibraryModel.self) private var library
    /// VoiceOver on: the controls never hide by themselves (they would vanish mid-reading).
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    enum PlayerFocus: Hashable {
        case surface, prompt, subtitles, audio, quality, sleep,
             syncEarlier, syncLater, syncReset, syncDone

        /// One of the controls (the option buttons and the sync popup opened from them): focus landing
        /// here is input.
        var isControl: Bool { self != .surface && self != .prompt }
        /// A click here opens a system menu.
        var opensMenu: Bool { [.subtitles, .audio, .quality, .sleep].contains(self) }
    }

    /// Below either size the window shows the Picture in Picture-style controls only.
    nonisolated static let miniWidth: CGFloat = 520
    nonisolated static let miniHeight: CGFloat = 340
    /// The sync popup's buttons take focus (the remote moves between them); elsewhere they're
    /// clicked or tapped and the video keeps focus.
    #if os(tvOS)
    static let popupTakesFocus = true
    #else
    static let popupTakesFocus = false
    #endif
        /// How long the controls stay up once a title first starts playing (capped by the setting).
    static let startHideDelay: Duration = .seconds(1)

    var body: some View {

        ZStack {
            Palette.videoBackground.ignoresSafeArea()
            VideoSurface(layer: model.videoLayer, standbyLayer: model.standbyVideoLayer,
                         attached: { model.videoLayerAttached() }, standbyAttached: { model.standbyLayerAttached() },
                         cutter: { model.displayCutter = $0 })
                .ignoresSafeArea()
                .accessibilityHidden(true)
            WindowAspectLock(aspectRatio: model.videoAspectRatio)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            #if os(tvOS)
            DisplayCriteriaHost(criteria: model.displayCriteria, gate: model.displaySwitch, releases: model.releasesDisplay)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            RemoteSwipeInput(shouldPan: canScrubBySwipe, pan: remotePan,
                             touchDown: { glide?.cancel() }, arrow: remoteArrow, select: remoteSelect,
                             back: { controls.hold(.menu, false) })
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
                .task(id: scrub.isActive) { await dropAbandonedScrub() }
            #endif

            // Subtitles change with every cue: in a host of their own, like the clock (`IsolatedLayer`).
            IsolatedLayer { PlayerSubtitles(model: model, controlsVisible: chromeShown) }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            if model.hidesPicture {
                Palette.videoBackground.ignoresSafeArea().allowsHitTesting(false)
            }

            // Taps, clicks, keys and the remote. A sibling of the controls, not their parent: the
            // controls' styles must never see this layer's focus as their own.
            inputLayer

            if showsSpinner, model.isBuffering, !model.isFailed {
                ProgressView().tint(Palette.text)
                    #if !os(tvOS)
                    .controlSize(.large)
                    #endif
                    .allowsHitTesting(false)
            }

            if case let .failed(alert) = model.phase {
                PlayerFailureView(alert: alert, retry: model.retry, close: model.close)
            }

            if model.showsStats && !isMini {
                TimelineView(.periodic(from: .now, by: 1)) { _ in StatsOverlay(lines: model.stats) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.horizontal, metrics.screenMargin)
                    .padding(.top, PlatformActions.windowTopInset + metrics.screenMarginVertical + metrics.titleSize * 2)
                    .allowsHitTesting(false)
            }

            if chromeShown {
                // Not `.equatable()`: the system's focused look on tvOS (the white glass button)
                // needs the chrome to update with the focus (tried and reverted).
                PlayerChrome(model: model, scrub: scrub, isMini: isMini, focus: $focus, activity: controls.input, openPanel: { panel = $0 },
                             leaveOptions: leaveOptions)
                    .transition(.opacity)
            }

            // Above the chrome, so Skip Intro is clickable where it overlaps the controls' shade.
            // Not under the sync popup: left, right or down there must not reach a Skip prompt.
            if panel == nil && sync == nil && !isMini {
                PlayerPrompts(model: model, chromeVisible: chromeShown, focus: $focus)
            }

            // Its own layer at the top of the picture, the controls put away under it (`chromeShown`)
            // so the subtitles show where they play. The same on every device.
            if let sync, !model.isFailed {
                SyncPopup(model: model, kind: sync, draft: $syncDraft, focus: $focus,
                          done: { closeSync(apply: true) }, cancel: { closeSync(apply: false) })
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, PlatformActions.windowTopInset + metrics.screenMarginVertical)
                    .padding(.horizontal, metrics.screenMargin)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            // In a host of its own, fenced off from this screen (`IsolatedLayer` with a key): while a
            // title loads this screen updates many times (buffering, phase, the spinner), and the
            // panel's tabs and pages flickered with it. It's handed over again only when its page
            // or focus return changes; the rest it reads from the model itself.
            if let tab = panel {
                IsolatedLayer(key: PanelKey(tab: tab, returningFrom: panelReturn, model: ObjectIdentifier(model))) {
                    PlayerPanel(model: model, tab: Binding(get: { panel ?? tab }, set: { panel = $0 }), close: closePanel,
                                adjust: { kind in panel = nil; openSync(kind) }, returningFrom: panelReturn)
                        .environment(library)
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            // Leaving: the picture and controls fade to black (the TV changes mode under it on
            // Apple TV), then the black player fades out over Home (`PlayerModel.close`).
            if model.isClosing {
                Palette.videoBackground
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .zIndex(100)
            }
        }
        .preferredColorScheme(.dark)
        .onGeometryChange(for: Bool.self) { proxy in
            PlatformActions.hasWindows && (proxy.size.width < Self.miniWidth || proxy.size.height < Self.miniHeight)
        } action: { mini in
            isMini = mini
            if mini { panel = nil }
        }
        .animation(Motion.chromeFade, value: controls.isShown)
        .animation(.easeInOut(duration: 0.25), value: panel)
        .animation(.easeInOut(duration: 0.25), value: sync)
        .animation(.easeIn(duration: 0.35), value: model.isClosing)   // PlayerModel.closeFade
        .onAppear {
            AppLog.signposter.emitEvent("Player screen appeared")
            focus = .surface
        }
        #if os(macOS)
        .onContinuousHover { _ in controls.input() }
        // The window's toolbar (with its buttons) stays hidden while the player is up: the shell
        // hides it, since it would bring the tabs back.
        #endif
        #if os(iOS)
        .landscapeOnPhone()
        .statusBarHidden(!controls.isShown)
        .persistentSystemOverlays(controls.isShown ? .automatic : .hidden)
        #endif
        .onChange(of: model.subtitleStyle) { model.subtitleStyleChanged() }
        #if os(tvOS)
        // Back anywhere in the player (a Skip or Next Up prompt, an error) leaves the player; it must
        // never fall through to Home's first page, where the system would close the app. The
        // surface, buttons and panel handle it first.
        .onExitCommand(perform: exit)
        // Out of the buttons (the controls hid, or up to a Skip prompt): the surface is back.
        .onChange(of: focus) { _, new in if new == .surface || new == .prompt { inOptions = false } }
        #endif
        // Focus on a button is input; the controls hide even then, never under an open menu.
        .controlsFocus(controls, focus: $focus, surface: .surface) { $0.isControl }
        .task(id: model.isBuffering) {
            // Opening shows the spinner at once; a stall only once it lasts (not a resume's blip).
            guard model.isBuffering else { return showsSpinner = false }
            if !model.isOpening { try? await Task.sleep(for: PlayerModel.spinnerDelay) }
            if !Task.isCancelled, model.isBuffering { showsSpinner = true }
        }
        // VoiceOver on: the controls never hide by themselves (they would vanish mid-reading).
        .onChange(of: voiceOver, initial: true) {
            controls.hideDelay = model.hidesIdleControls && !voiceOver ? model.controlsHideDelay : nil
        }
        .onChange(of: panel != nil, initial: true) {
            controls.hold(.panel, $1)
            // However it closed, it opens fresh next time (on its tabs).
            if !$1 { panelReturn = nil }
        }
        .onChange(of: scrub.isActive, initial: true) { controls.hold(.scrubbing, $1) }
        .onChange(of: model.isClosing) { if model.isClosing { controls.leave() } }
        .onDisappear { controls.stop() }
        // Quickly the first time a title starts, so the picture comes up clear; the usual delay
        // after a resume.
        .onChange(of: model.isOpening) { if model.isOpening { hasStarted = false } }
        .onChange(of: model.isPlaying, initial: true) {
            controls.setPlaying(model.isPlaying, hideSooner: hasStarted ? nil : Self.startHideDelay)
            if model.isPlaying { hasStarted = true }
        }
    }

    /// What the panel's host is handed over again for (`IsolatedLayer`).
    private struct PanelKey: Hashable {
        let tab: PlayerPanel.Tab
        let returningFrom: SyncKind?
        let model: ObjectIdentifier
    }

    private var chromeShown: Bool {
        controls.isShown && panel == nil && sync == nil && !model.isFailed
    }

    private var inputLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .ignoresSafeArea()
            #if !os(tvOS)
            // Apple TV: the click comes through `remoteSelect` only (one path, whatever SwiftUI
            // thinks has focus).
            .onTapGesture { surfaceTapped() }
            #endif
            // Not while focus is in the option buttons (up from them must stay there), except once
            // the controls hide: then the buttons are gone and the video takes focus back.
            // Nor under the sync popup where focus moves into it (Apple TV); on the Mac the video
            // keeps focus there, for the keys.
            .focusable(panel == nil && (sync == nil || !Self.popupTakesFocus) && (!inOptions || !controls.isShown))
            .focusEffectDisabled()
            .focused($focus, equals: .surface)
            // VoiceOver and Voice Control: the picture is one element named after the title, its
            // default action plays/pauses (as a click does), the rest are named actions.
            .accessibilityElement()
            .accessibilityLabel(model.subtitle.map { "\(model.title), \($0)" } ?? model.title)
            .accessibilityValue(model.isPlaying ? "Playing" : "Paused")
            .accessibilityHint("Video")
            .accessibilityAction { controls.input(); model.togglePlayPause() }
            .accessibilityAction(named: model.isPlaying ? "Pause" : "Play") { controls.input(); model.togglePlayPause() }
            .accessibilityAction(named: "Back 10 seconds") { controls.input(); model.seek(by: -10) }
            .accessibilityAction(named: "Forward 10 seconds") { controls.input(); model.seek(by: 10) }
            .accessibilityAction(named: "Close player") { model.close() }
            #if os(tvOS)
            .onMoveCommand(perform: move)
            .onPlayPauseCommand { controls.input(); model.togglePlayPause() }
            .onExitCommand(perform: exit)
            #else
            .onKeyPress(keys: [.space, .leftArrow, .rightArrow, .escape, .downArrow, .upArrow, .return]) { press in handle(press) }
            .onKeyPress(characters: CharacterSet(charactersIn: "safidSAFID")) { press in handle(press) }
            #endif
    }

    // MARK: Input

    private func surfaceTapped() {
        if Date().timeIntervalSince(lastCommit) < 0.5 { return }
        if sync != nil { return closeSync(apply: false) }
        if panel != nil { return closePanel() }
        if let time = scrub.time { return commitScrub(time) }
        #if os(iOS)
        // Touch: the first tap shows the controls; tapping again hides them.
        if controls.isShown { controls.hide() } else { controls.input() }
        #else
        controls.input()
        model.togglePlayPause()
        #endif
    }

    /// From the option buttons back to the video (the surface takes focus again in the same update).
    private func leaveOptions() {
        controls.backHandled()
        inOptions = false
        focus = .surface
        controls.input()
    }

    /// The timing or delay popup opens over the picture, the controls put away under it; the popup
    /// holds them "shown" (`Hold.popup`), so nothing hides it or takes focus from it while the
    /// video plays.
    private func openSync(_ kind: SyncKind) {
        controls.hold(.popup, true)
        syncDraft = kind.value(model)
        sync = kind
        #if os(tvOS)
        // On +, once the popup is there (the next update). The Mac keeps focus on the video, whose
        // arrow keys then step the value.
        Task { focus = .syncLater }
        #endif
    }

    /// One step back: to the panel's Timing page, on the button it was opened from (Back there
    /// then closes the panel). Done applies the value chosen first; the subtitles show below the
    /// panel, so the change can be seen.
    private func closeSync(apply: Bool) {
        guard let kind = sync else { return }
        if apply, syncDraft != kind.value(model) { kind.set(syncDraft, on: model) }
        controls.backHandled()
        inOptions = false
        panelReturn = kind
        sync = nil
        panel = .timing
        controls.hold(.popup, false)
        controls.input()
        #if os(tvOS)
        // The panel's own focus takes over (the surface isn't focusable under it).
        focus = nil
        #else
        // The video keeps focus for the keys (Esc closes the panel).
        focus = .surface
        #endif
    }

    private func closePanel() {
        controls.backHandled()
        panel = nil
        focus = .surface
        controls.input()
    }

    private func commitScrub(_ time: TimeInterval) {
        if Date().timeIntervalSince(lastCommit) < 0.5 { return }
        lastCommit = Date()
        glide?.cancel()
        model.seek(to: time)
        Task { scrub.move(to: nil) }
        if !model.isPlaying { model.togglePlayPause() }
        controls.input()
    }

    #if os(tvOS)
    private func move(_ direction: MoveCommandDirection) {
        let wasShown = chromeShown
        controls.input()
        // The panel and popup have their own focus; the video never seeks behind them.
        guard panel == nil, sync == nil else { return }
        switch direction {
        case .left, .right:
            // Nothing here: a swipe arrives as one of these too, and must not jump 10 s. Clicks come
            // through `remoteArrow`, swipes through `remotePan` (RemoteSwipeInput tells them apart).
            break
        case .down:
            // Let go of focus so the panel's tabs take it (the surface stops being focusable).
            focus = nil
            panel = .info
        case .up:
            // The first press shows the controls; with them showing, it moves to Subtitles.
            if wasShown && !isMini {
                inOptions = true
                focus = .subtitles
            }
        @unknown default:
            break
        }
    }

    /// Back: the panel or a scrub, then the controls, then the player; a snap double Back leaves
    /// from anywhere (`PlayerControls.back`). An error has nothing to put away.
    private func exit() {
        if model.isFailed { return model.close() }
        let leaves = controls.back {
            if sync != nil { closeSync(apply: false); return true }
            if panel != nil { closePanel(); return true }
            if scrub.isActive { glide?.cancel(); scrub.move(to: nil); return true }
            return false
        }
        if leaves { model.close() }
    }
    /// Remote input acts on the video only while it has focus (not the panel, buttons or a prompt).
    /// The remote's clicks and swipes are the video's: nothing else of ours has focus (not the
    /// panel, a button, a menu opened from one, a prompt or an error). Focus may be nowhere for a
    /// moment as the controls hide; the remote still acts on the video then.
    private var surfaceHasFocus: Bool {
        panel == nil && sync == nil && !model.isFailed && (focus == .surface || (focus == nil && !inOptions))
    }

    /// A left or right click: 10 s.
    private func remoteArrow(_ direction: Int) {
        guard surfaceHasFocus else { return }
        glide?.cancel()
        controls.input()
        let step: TimeInterval = direction < 0 ? -10 : 10
        if model.isPlaying && !scrub.isActive {
            model.seek(by: step)
        } else {
            // Paused: move the scrub head with the thumbnail; click jumps there.
            moveScrub(by: step)
        }
    }

    /// Swipes scrub any time; while playing the video keeps going until the click.
    private func canScrubBySwipe() -> Bool {
        surfaceHasFocus && model.duration > 0
    }

    /// A click in the middle: while scrubbing, jumps there; with the controls hidden, only shows
    /// them; with them showing, plays or pauses. (Play/pause on the remote
    /// always plays or pauses.) The only path for the click: a recognizer on the window sees it
    /// whatever has focus, where SwiftUI's tap on the video needed the video to hold focus.
    ///
    /// It also tells when a menu is open (focus doesn't, reliably): a click on Subtitles, Audio,
    /// Quality or Sleep Timer opens one; the next click (a choice) or Back closes it.
    private func remoteSelect() {
        if controls.isHeld(.menu) { return controls.hold(.menu, false) }
        if focus?.opensMenu == true { return controls.hold(.menu, true) }
        guard surfaceHasFocus else { return }
        if let time = scrub.time { return commitScrub(time) }
        if controls.click() { model.togglePlayPause() }
    }

    private func remotePan(_ event: RemoteSwipeInput.Pan) {
        switch event {
        case .began:
            // Only a finger that moves scrubs (`moveScrub` starts at the position): a thumb resting
            // on the remote would otherwise freeze the times at that moment while the film plays on.
            glide?.cancel()
            controls.input()
        case let .changed(dx, velocity):
            moveScrub(by: scrubSeconds(points: dx, speed: abs(velocity)))
        case let .ended(velocity):
            startGlide(velocity: velocity)
        case .cancelled:
            break
        }
    }

    /// While playing, a swipe previews a point without going there: left alone (no click, no Back)
    /// for `scrubAbandonDelay`, the timeline and times go back to the playing position, as in the
    /// TV app. Paused, the head waits for the click.
    private func dropAbandonedScrub() async {
        while scrub.isActive, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, scrub.isActive, model.isPlaying,
                  ContinuousClock.now - scrub.lastMoved >= Self.scrubAbandonDelay else { continue }
            glide?.cancel()
            scrub.move(to: nil)
        }
    }

    static let scrubAbandonDelay: Duration = .seconds(5)

    /// Film time for a finger movement: slow movement is fine control, a fast swipe covers ground.
    /// A full slow swipe across the remote is a few minutes of a film.
    private func scrubSeconds(points: CGFloat, speed: CGFloat) -> TimeInterval {
        let base = max(model.duration, 600) / 20_000
        let gain = min(3, 0.25 + Double(speed) / 1_500)
        return Double(points) * base * gain
    }

    private func moveScrub(by seconds: TimeInterval) {
        scrub.move(to: min(max(0, (scrub.time ?? model.currentTime) + seconds), model.duration))
    }

    /// After a swipe the scrub head keeps going at the finger's last speed and slows like a puck
    /// on ice; it stops at either end, or when a finger touches the remote again.
    private func startGlide(velocity: CGFloat) {
        glide?.cancel()
        var speed = scrubSeconds(points: velocity, speed: abs(velocity)) // film seconds per second
        guard abs(speed) > max(5, model.duration / 2_000) else { return }
        glide = Task {
            var last = Date()
            while !Task.isCancelled, abs(speed) > 1, let time = scrub.time {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { return }
                let now = Date()
                let elapsed = now.timeIntervalSince(last)
                last = now
                // Keeps 8% of its speed each second.
                speed *= pow(0.08, elapsed)
                let next = min(max(0, time + speed * elapsed), model.duration)
                scrub.move(to: next)
                if next == 0 || next == model.duration { return }
            }
        }
    }
    #else
    private func handle(_ press: KeyPress) -> KeyPress.Result {
        controls.input()
        let seekStep: TimeInterval = press.modifiers.contains(.shift) ? 60 : 10
        // The sync popup: the arrows step its value, Return applies it (Done), Esc closes it
        // without a change; space still plays or pauses.
        if let sync {
            switch press.key {
            case .space: model.togglePlayPause()
            case .leftArrow: syncDraft = sync.stepped(syncDraft, -1)
            case .rightArrow: syncDraft = sync.stepped(syncDraft, 1)
            case .return: closeSync(apply: true)
            case .escape: closeSync(apply: false)
            default: return .ignored
            }
            return .handled
        }
        switch press.key {
        case .space: model.togglePlayPause()
        case .leftArrow: model.seek(by: -seekStep)
        case .rightArrow: model.seek(by: seekStep)
        case .downArrow: if panel == nil && !isMini { panel = .info } else { return .ignored }
        case .upArrow: if panel != nil { closePanel() } else { return .ignored }
        case .escape:
            if panel != nil {
                closePanel()
            } else if PlatformActions.hasWindows && PlatformActions.isFullScreen {
                PlatformActions.toggleFullScreen()
            } else {
                model.close()
            }
        default:
            switch press.characters.lowercased() {
            case "s": model.cycleSubtitles()
            case "a": model.cycleAudio()
            case "f": PlatformActions.toggleFullScreen()
            #if DEBUG
            case "i": model.showsStats.toggle()
            #endif
            case "d": saveDiagnostics()
            default: return .ignored
            }
        }
        return .handled
    }
    #endif

    /// Debug builds: saves the window as the screen shows it, the stats and the engine's log
    /// (`PlayerModel.saveDiagnostics`), then shows the folder.
    private func saveDiagnostics() {
        guard PlayerModel.diagnosticsDirectory != nil else { return }
        var files: [String: Data] = [:]
        if let png = PlatformActions.windowSnapshotPNG() { files["window.png"] = png }
        do {
            if let folder = try model.saveDiagnostics(extraFiles: files) { PlatformActions.reveal(folder) }
        } catch {
            PlatformActions.beep()
        }
    }
}

extension PlayerModel {
    var isFailed: Bool { if case .failed = phase { true } else { false } }
}
