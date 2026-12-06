import Foundation
import Observation

/// Whether a full-screen player's controls show: one set of rules for the movie player and Now
/// Playing, so the two can't drift apart. Screens report what happened (input, playback, Back,
/// something holding the controls up) and draw `isShown`; nothing else decides.
///
/// - Input shows the controls and restarts the idle timer.
/// - The idle timer hides them only while playing, nothing holds them, and they aren't pinned.
///   Paused, they stay up (unless Back put them away).
/// - A click (the remote's center, a tap on a wake surface) with the controls hidden only shows
///   them; with them showing, it acts (`click()`).
/// - Back puts away one thing at a time: the screen's own layer (a panel, Up Next, a row of
///   buttons, a scrub), then the controls, then it leaves; with the controls hidden, one Back
///   leaves. A snap double press (two quick Backs) leaves at once from anywhere. No Back is ever
///   swallowed: ignoring a second press made the player feel stuck.
@MainActor
@Observable
public final class PlayerControls {
    /// What stops the idle timer while it lasts (it restarts once the last one ends). Each is set
    /// on and off by the screen, never by a timer.
    public enum Hold: Hashable, Sendable {
        /// Focus is outside the screen's own controls (Apple TV: a system menu is open over them).
        /// Only keeps them from hiding; it never brings them up: focus also passes through nothing
        /// for a moment as the controls hide, and showing them then started a hide-show loop.
        case focusAway
        /// A system menu is open from one of the controls (Apple TV: Subtitles, Audio, Quality,
        /// Sleep Timer). Told by the remote's presses, not by focus, which tvOS doesn't report
        /// reliably while a menu is up. Only keeps the controls from hiding: if it's ever missed
        /// going off, the worst is controls that wait for the next click or Back.
        case menu
        /// A panel over the picture (Info, Episodes).
        case panel
        /// A scrub in progress.
        case scrubbing
        /// The Up Next list.
        case upNext
        /// A popup over the picture with the controls put away (Apple TV: subtitle timing or audio
        /// delay). Counts as the controls showing, so focus stays in it and nothing hides it.
        case popup

        /// Brings the controls up while it lasts (not just keeps them from hiding).
        public var showsControls: Bool {
            switch self {
            case .panel, .scrubbing, .upNext, .popup: true
            case .focusAway, .menu: false
            }
        }
    }

    /// A second Back sooner than this is a snap double press: it leaves, whatever was showing.
    public static let snapDoubleBack: TimeInterval = 0.25

    /// Up for good: no hiding at all (iPhone's Now Playing, VoiceOver there).
    public var pinned = false
    /// How long the controls stay without input while playing; nil never hides them by themselves.
    public var hideDelay: Duration? {
        didSet { if hideDelay != oldValue { arm() } }
    }

    /// Shown by input and not hidden since.
    private var raisedByInput = true
    /// Back hid them while paused (paused, they otherwise stay), until the next input.
    private var dismissed = false
    private var isPlaying = false
    /// Not observed: holds come and go often (focus passing through nothing, a menu), and only
    /// `heldUp` changes what's drawn.
    @ObservationIgnored private var holds: Set<Hold> = []
    /// A hold that shows the controls is on.
    private var heldUp = false
    /// The screen is going away: nothing shows the controls again (playback stopping as it fades
    /// out would otherwise raise them, as a pause does).
    private var isLeaving = false

    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var lastBack = Date.distantPast
    @ObservationIgnored private let now: () -> Date
    /// The delay the idle timer is running with (nil: not running). For tests.
    @ObservationIgnored private(set) var scheduledDelay: Duration?

    public init(hideDelay: Duration?, now: @escaping () -> Date = Date.init) {
        self.hideDelay = hideDelay
        self.now = now
    }

    /// The controls are showing.
    public var isShown: Bool { !isLeaving && (pinned || raised || heldUp) }

    /// Up by themselves (input, or paused), not counting holds.
    private var raised: Bool { raisedByInput || (!isPlaying && !dismissed) }

    // MARK: Events

    /// Any input: shows the controls and restarts the idle timer. Changes no observed state when
    /// they're already up, so it's cheap on every focus or pointer move.
    public func input() {
        arm()
        if dismissed { dismissed = false }
        if !raisedByInput { raisedByInput = true }
    }

    /// A click: with the controls hidden, only shows them (returns false); with them showing,
    /// returns true and the screen acts on it (plays or pauses). Either way it's input.
    public func click() -> Bool {
        let wasShown = isShown
        input()
        return wasShown
    }

    /// The user put the controls away (a tap on iPhone): hidden until the next input.
    public func hide() {
        cancelTimer()
        if raisedByInput { raisedByInput = false }
        if !dismissed { dismissed = true }
    }

    /// Playback started or stopped. Starting restarts the idle timer; `hideSooner` shortens that
    /// one wait (a title's first start, so the picture comes up clear).
    public func setPlaying(_ playing: Bool, hideSooner: Duration? = nil) {
        if isPlaying != playing { isPlaying = playing }
        if playing { arm(sooner: hideSooner) }
    }

    /// Something starts or stops holding the controls up. The last one ending restarts the
    /// idle timer, so they get a full wait from then.
    public func hold(_ hold: Hold, _ active: Bool) {
        if active {
            holds.insert(hold)
        } else if holds.remove(hold) != nil, holds.isEmpty {
            arm()
        }
        let up = holds.contains(where: \.showsControls)
        if heldUp != up { heldUp = up }
    }

    /// Whether `hold` is on.
    public func isHeld(_ hold: Hold) -> Bool { holds.contains(hold) }

    /// The remote's Back. `putAway` closes the screen's own top layer and says whether there was
    /// one. Returns whether the screen should leave.
    public func back(putAway: () -> Bool) -> Bool {
        let time = now()
        let gap = time.timeIntervalSince(lastBack)
        lastBack = time
        if gap < Self.snapDoubleBack { return true }
        if putAway() { return false }
        if raised && !pinned {
            hide()
            return false
        }
        return true
    }

    /// Back put something away outside `back` (a panel's own Back, leaving a row of buttons): a
    /// Back right after it still counts toward a snap double press.
    public func backHandled() { lastBack = now() }

    /// The screen started leaving: the controls go and stay gone.
    public func leave() {
        cancelTimer()
        if !isLeaving { isLeaving = true }
    }

    /// The screen went away.
    public func stop() { cancelTimer() }

    // MARK: Idle timer

    private func arm(sooner: Duration? = nil) {
        timer?.cancel()
        guard let delay = hideDelay else { return cancelTimer() }
        let wait = sooner.map { min($0, delay) } ?? delay
        scheduledDelay = wait
        timer = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            self?.idleTimeUp()
        }
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
        scheduledDelay = nil
    }

    /// The idle wait ran out. Internal so tests can end it without waiting.
    func idleTimeUp() {
        scheduledDelay = nil
        guard isPlaying, holds.isEmpty, !pinned, hideDelay != nil, raisedByInput else { return }
        raisedByInput = false
    }
}
