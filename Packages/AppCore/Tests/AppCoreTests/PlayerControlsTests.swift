import Foundation
import Testing
@testable import AppCore

/// The shared show/hide rules of the movie player's and Now Playing's controls.
@MainActor
@Suite struct PlayerControlsTests {
    /// A clock the test moves by hand (Back's double-press guard).
    final class Clock { var time = Date(timeIntervalSince1970: 1000) }

    static func playing(_ clock: Clock = Clock()) -> PlayerControls {
        let controls = PlayerControls(hideDelay: .seconds(4), now: { clock.time })
        controls.setPlaying(true)
        return controls
    }

    @Test func idleHidesWhilePlaying() {
        let controls = Self.playing()
        #expect(controls.isShown)
        #expect(controls.scheduledDelay == .seconds(4))
        controls.idleTimeUp()
        #expect(!controls.isShown)
        controls.input()
        #expect(controls.isShown)
    }

    @Test func pausedStaysUp() {
        let controls = Self.playing()
        controls.setPlaying(false)
        controls.idleTimeUp()
        #expect(controls.isShown)
    }

    @Test func pausingShowsHiddenControls() {
        let controls = Self.playing()
        controls.idleTimeUp()
        controls.setPlaying(false)
        #expect(controls.isShown)
    }

    @Test func firstStartHidesSooner() {
        let controls = PlayerControls(hideDelay: .seconds(4))
        controls.setPlaying(true, hideSooner: .seconds(1))
        #expect(controls.scheduledDelay == .seconds(1))
        // Never later than the setting.
        controls.setPlaying(true, hideSooner: .seconds(9))
        #expect(controls.scheduledDelay == .seconds(4))
    }

    @Test func neverHidesWithoutDelay() {
        let controls = PlayerControls(hideDelay: nil)
        controls.setPlaying(true)
        #expect(controls.scheduledDelay == nil)
        controls.idleTimeUp()
        #expect(controls.isShown)
    }

    @Test func pinnedNeverHides() {
        let controls = Self.playing()
        controls.pinned = true
        controls.idleTimeUp()
        #expect(controls.isShown)
        controls.hide()
        #expect(controls.isShown)
    }

    @Test func holdKeepsThemUpAndRestartsTheWaitWhenItEnds() {
        let controls = Self.playing()
        controls.hold(.focusAway, true)   // a menu opened over the buttons
        controls.idleTimeUp()
        #expect(controls.isShown)
        controls.hold(.focusAway, false)
        #expect(controls.scheduledDelay == .seconds(4))
        controls.idleTimeUp()
        #expect(!controls.isShown)
    }

    /// As the controls hide, focus passes through nothing for a moment: that must not bring them
    /// back (it looped: hide, show, focus back on the button, hide...).
    @Test func focusAwayNeverShowsHiddenControls() {
        let controls = Self.playing()
        controls.idleTimeUp()
        controls.hold(.focusAway, true)
        #expect(!controls.isShown)
        controls.hold(.focusAway, false)
        #expect(!controls.isShown)
    }

    @Test func clickShowsHiddenControlsBeforeActing() {
        let controls = Self.playing()
        controls.idleTimeUp()
        #expect(!controls.click())
        #expect(controls.isShown)
        #expect(controls.click())
    }

    /// An open menu: the controls never hide under it, and it never shows hidden controls.
    @Test func menuOnlyKeepsThemFromHiding() {
        let controls = Self.playing()
        controls.hold(.menu, true)
        controls.idleTimeUp()
        #expect(controls.isShown)
        #expect(controls.isHeld(.menu))
        controls.hold(.menu, false)
        controls.idleTimeUp()
        #expect(!controls.isShown)
        controls.hold(.menu, true)
        #expect(!controls.isShown)
    }

    @Test func layersBringHiddenControlsUp() {
        let controls = Self.playing()
        controls.idleTimeUp()
        controls.hold(.upNext, true)
        #expect(controls.isShown)
    }

    @Test func holdsStackUntilTheLastEnds() {
        let controls = Self.playing()
        controls.hold(.panel, true)
        controls.hold(.scrubbing, true)
        controls.hold(.panel, false)
        controls.idleTimeUp()
        #expect(controls.isShown)
    }

    @Test func backPutsAwayTheLayerThenTheControlsThenLeaves() {
        let clock = Clock()
        let controls = Self.playing(clock)
        var panelOpen = true
        let putAway = { if panelOpen { panelOpen = false; return true }; return false }

        #expect(!controls.back(putAway: putAway))
        #expect(!panelOpen && controls.isShown)
        clock.time += 2
        #expect(!controls.back(putAway: putAway))
        #expect(!controls.isShown)
        clock.time += 2
        #expect(controls.back(putAway: putAway))
    }

    /// On purpose: a snap double press leaves at once, whatever was showing.
    @Test func snapDoubleBackLeaves() {
        let clock = Clock()
        let controls = Self.playing(clock)
        #expect(!controls.back { false })   // hides the controls
        clock.time += 0.15
        #expect(controls.back { false })
    }

    /// Controls up: Back hides them, the next Back (at a normal pace) leaves.
    @Test func backHidesThenLeaves() {
        let clock = Clock()
        let controls = Self.playing(clock)
        #expect(!controls.back { false })   // hides the controls
        #expect(!controls.isShown)
        clock.time += 0.4
        #expect(controls.back { false })
    }

    /// Controls hidden (the idle timer, or a Back a moment ago): one Back leaves.
    @Test func backWithControlsHiddenLeaves() {
        let clock = Clock()
        let controls = Self.playing(clock)
        controls.idleTimeUp()
        #expect(controls.back { false })
    }

    /// Subtitles focused: Back to the timeline (the row's own Back), Back hides, Back leaves.
    @Test func backFromTheButtonsStepsDown() {
        let clock = Clock()
        let controls = Self.playing(clock)
        controls.backHandled()   // the row's Back moved focus to the timeline
        clock.time += 0.5
        #expect(!controls.back { false })   // hides the controls
        clock.time += 0.5
        #expect(controls.back { false })
    }

    /// Subtitles focused: two quick Backs leave.
    @Test func snapDoubleBackFromTheButtonsLeaves() {
        let clock = Clock()
        let controls = Self.playing(clock)
        controls.backHandled()
        clock.time += 0.15
        #expect(controls.back { false })
    }

    @Test func backWhilePausedHidesUntilInput() {
        let clock = Clock()
        let controls = Self.playing(clock)
        controls.setPlaying(false)
        #expect(!controls.back { false })
        #expect(!controls.isShown)
        controls.input()
        #expect(controls.isShown)
    }

    /// A hold (focus outside the controls, an error's buttons) must never trap Back.
    @Test func holdDoesNotKeepBackFromLeaving() {
        let clock = Clock()
        let controls = Self.playing(clock)
        controls.idleTimeUp()
        controls.hold(.focusAway, true)
        #expect(controls.back { false })
    }

    /// Closing stops playback; that must not raise the controls over the fade-out.
    @Test func leavingKeepsThemHidden() {
        let controls = Self.playing()
        controls.idleTimeUp()
        controls.leave()
        controls.setPlaying(false)
        controls.input()
        controls.pinned = true
        #expect(!controls.isShown)
    }

    @Test func pinnedBackLeaves() {
        let controls = Self.playing()
        controls.pinned = true
        #expect(controls.back { false })
    }
}
