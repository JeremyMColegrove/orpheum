#if os(tvOS)
import AVFoundation
#endif
import Foundation
import MediaCore
import Observation
import os

// The engine's events: state, time, prompts and progress reports.
extension PlaybackSession {
    func observe(_ player: any PlayerAdapter) {
        eventTask?.cancel()
        // A new player's events have nothing to do with a seek on the old one; a seek made while
        // the file opened is this player's, though.
        seeks.playerChanged()
        // Opened to take over from a playing stream: its events have been read (and dropped)
        // since it was created; they count from here.
        if let held = openingEvents, held.player === player {
            openingEvents = nil
            held.events.isLive = true
            eventTask = held.events.task
            return
        }
        dropHeldEvents()
        let events = player.events
        eventTask = Task { [weak self] in
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                await self.handle(event)
            }
        }
    }

    /// Starts reading the events of `player`, opening to take over from the playing stream (a
    /// quality switch), and drops them until `observe` makes it the session's player. Replayed
    /// then, its backlog (`.loading`, the pauses and seeks of getting in step, each `.state`
    /// waiting on a progress report) would hold the spinner up over a stream that is playing,
    /// as `StandbyEvents` explains for the seamless switch.
    func holdEvents(of player: any PlayerAdapter) {
        dropHeldEvents()
        openingEvents = (player, heldEvents(of: player))
    }

    /// Reads `player`'s events, dropping them until `isLive` is set.
    func heldEvents(of player: any PlayerAdapter) -> StandbyEvents {
        let events = StandbyEvents()
        let stream = player.events
        events.task = Task { [weak self, events] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                if events.isLive { await self.handle(event) } else { events.dropped += 1 }
            }
        }
        return events
    }

    /// Stops reading a player that won't take over after all.
    func dropHeldEvents() {
        openingEvents?.events.task?.cancel()
        openingEvents = nil
    }

    func stopObserving() {
        eventTask?.cancel()
        eventTask = nil
    }

    /// Reacts to one engine event. Internal so tests can drive it step by step.
    func handle(_ event: PlayerEvent) async {
        guard let player else { return }
        switch event {
        case let .time(time) where seeks.isStale(time, now: now()): return
        case let .seeked(time) where seeks.isStale(time, now: now()): return   // an earlier seek's landing
        case .seeked:
            seeks.landed()
        default: break
        }
        if case let .state(newState) = event { switcher.playerStateChanged(newState) }
        switch event {
        case let .state(newState): state = newState
        case let .time(time): currentTime = time
        case let .seeked(time): currentTime = time
        case let .duration(value): duration = value
        case let .subtitle(text): subtitle = text
        case .tracksChanged: break
        }
        switch event {
        case .state(.playing):
            await report(.playing, position: player.currentTime)
        case .state(.paused):
            await report(.paused, position: player.currentTime)
        case .state(.buffering):
            await report(.buffering, position: player.currentTime)
        case .state(.ended):
            await report(.stopped, position: player.duration ?? player.currentTime)
            await perform(prompts.ended())
        case let .time(time):
            switcher.timeChanged(time)
            await updatePrompts(at: time)
            if player.state == .playing, progress.isDue {
                await report(.playing, position: time)
            }
        case let .seeked(time):
            await updatePrompts(at: time, seeked: true)
            let state: PlaybackProgress.State = player.state == .playing ? .playing : .paused
            await report(state, position: time)
        default:
            break
        }
    }

    private func updatePrompts(at time: TimeInterval, seeked: Bool = false) async {
        await perform(prompts.update(at: time, duration: player?.duration ?? detail?.item.duration, seeked: seeked))
    }

    /// Carries out what the prompts ask for, in order.
    private func perform(_ actions: [MarkerPrompts.Action]) async {
        for action in actions {
            switch action {
            case let .autoplay(next): onAutoplayNext?(next)
            case let .seek(target): await seek(to: target)
            }
        }
    }

    func report(_ state: PlaybackProgress.State, position: TimeInterval, duration: TimeInterval? = nil) async {
        // Extras aren't library items (Plex's online trailers have no metadata to update).
        guard let item = detail?.item, item.extraKind == nil else { return }
        await progress.report(state, item: item, position: position, duration: duration ?? player?.duration ?? item.duration ?? 0,
                              playSessionID: playbackSessionID)
    }
}
