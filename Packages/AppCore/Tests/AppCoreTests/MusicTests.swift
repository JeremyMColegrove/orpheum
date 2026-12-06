import Foundation
import MediaCore
import Testing
@testable import AppCore

/// A fixed sequence, so shuffles are repeatable.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}

func song(_ number: Int, album: String = "a1", disc: Int = 1, server: String = "s1") -> MediaItem {
    var item = MediaItem(id: ItemID(serverID: server, key: "t\(album)-\(disc)-\(number)"), type: .track, title: "Song \(number)")
    item.index = number
    item.parentIndex = disc
    item.parentID = ItemID(serverID: server, key: album)
    item.parentTitle = "Album \(album)"
    item.grandparentTitle = "The Artist"
    item.duration = 200
    var version = MediaVersion(id: "m-\(item.id.key)")
    version.parts = [MediaPart(id: "p-\(item.id.key)", key: "/library/parts/\(item.id.key)/file.flac")]
    item.media = [version]
    return item
}

@Suite struct MusicQueueTests {
    let songs = (1...5).map { song($0) }

    func titles(_ entries: some Sequence<MusicQueue.Entry>) -> [String] { entries.map(\.item.title) }

    @Test func startsWhereAsked() {
        let queue = MusicQueue(songs, startAt: 2)
        #expect(queue.current?.item.title == "Song 3")
        #expect(queue.history.isEmpty, "the songs above it were never heard")
        #expect(titles(queue.upNext) == ["Song 4", "Song 5", "Song 1", "Song 2"], "they play after the rest")
    }

    @Test func playingFromUpNextTakesOnlyThatSong() throws {
        var queue = MusicQueue(songs, startAt: 0)
        let fourth = try #require(queue.upNext.first { $0.item.title == "Song 4" })
        #expect(queue.playNow(fourth.id)?.id == fourth.id)
        #expect(queue.current?.item.title == "Song 4")
        #expect(titles(queue.history) == ["Song 1"])
        #expect(titles(queue.upNext) == ["Song 2", "Song 3", "Song 5"], "the songs before it are still to come")
    }

    @Test func whatFollowsDependsOnRepeat() {
        var queue = MusicQueue(songs, startAt: 0)
        for _ in 0..<4 { queue.skipForward() }
        #expect(queue.following() == nil, "off: the queue ends")
        #expect(queue.advance() == nil)
        #expect(queue.current?.item.title == "Song 5", "the last song stays current")
        queue.repeatMode = .all
        #expect(queue.following()?.item.title == "Song 1")
        queue.repeatMode = .one
        #expect(queue.following()?.id == queue.current?.id)
        #expect(queue.advance()?.id == queue.current?.id)
    }

    @Test func nextPressedIgnoresRepeatOne() {
        var queue = MusicQueue(songs, startAt: 1)
        queue.repeatMode = .one
        #expect(queue.skipForward()?.item.title == "Song 3")
        var last = MusicQueue(songs, startAt: 0)
        for _ in 0..<4 { last.skipForward() }
        #expect(last.skipForward() == nil, "past the end only with repeat on")
        last.repeatMode = .all
        #expect(last.skipForward()?.item.title == "Song 1")
    }

    @Test func previousFromTheFirst() {
        var queue = MusicQueue(songs, startAt: 0)
        #expect(queue.skipBack() == nil)
        queue.repeatMode = .all
        #expect(queue.skipBack()?.item.title == "Song 5")
        #expect(queue.skipBack()?.item.title == "Song 4")
    }

    @Test func failedSongsAreSkipped() {
        let queue = MusicQueue(songs, startAt: 0)
        let failed: Set = [queue.entries[1].id, queue.entries[2].id]
        #expect(queue.following(excluding: failed)?.item.title == "Song 4")
    }

    @Test func shuffleLeavesTheQueueInOrder() {
        var generator = SeededGenerator(state: 7)
        var queue = MusicQueue(songs, startAt: 0)
        queue.skipForward()
        queue.setShuffled(true, using: &generator)
        #expect(queue.isShuffled)
        #expect(titles(queue.entries) == songs.map(\.title), "turning shuffle on moves nothing heard")
        #expect(queue.current?.item.title == "Song 2")
        #expect(titles(queue.history) == ["Song 1"])
    }

    @Test func startingMidPlaylistThenShuffleOn() throws {
        var generator = SeededGenerator(state: 7)
        var queue = MusicQueue(songs, startAt: 0)
        queue.skipForward()
        queue.skipForward()
        queue.skipBack()
        #expect(titles(queue.history) == ["Song 1"])
        var fresh = MusicQueue(songs, startAt: 2)
        fresh.setShuffled(true, using: &generator)
        #expect(fresh.current?.item.title == "Song 3")
        #expect(fresh.history.isEmpty, "started below them: never heard")
        #expect(titles(fresh.entries) == ["Song 3", "Song 4", "Song 5", "Song 1", "Song 2"], "shuffle on moves nothing")
        #expect(titles(fresh.upNext) == ["Song 4", "Song 5", "Song 1", "Song 2"])
        var heard = [try #require(fresh.current?.item.title)]
        while let next = fresh.advance() { heard.append(next.item.title) }
        #expect(Set(heard) == Set(songs.map(\.title)), "shuffle plays every song once")
        // Heard after Previous: stays played when shuffle goes on.
        queue.setShuffled(true, using: &generator)
        #expect(titles(queue.history) == ["Song 1"])
        #expect(queue.current?.item.title == "Song 2")
        #expect(titles(queue.upNext) == ["Song 3", "Song 4", "Song 5"])
    }

    @Test func shuffledNextIsTakenFromUpNext() throws {
        var generator = SeededGenerator(state: 7)
        var queue = MusicQueue((1...20).map { song($0) }, startAt: 0)
        queue.setShuffled(true, using: &generator)
        var heard = [try #require(queue.current?.item.title)]
        while let following = queue.following() {
            let before = titles(queue.upNext)
            let advanced = queue.advance()
            let next = try #require(advanced)
            #expect(next.id == following.id, "what the engine readied is what plays")
            heard.append(next.item.title)
            #expect(titles(queue.upNext) == before.filter { $0 != next.item.title }, "the rest keep their order")
            #expect(titles(queue.history) == Array(heard.dropLast()), "played songs read in the order heard")
        }
        #expect(Set(heard) == Set((1...20).map { "Song \($0)" }))
        #expect(heard != (1...20).map { "Song \($0)" }, "the picks are random")
    }

    @Test func shuffleOffPlaysUpNextTopToBottom() {
        var generator = SeededGenerator(state: 7)
        var queue = MusicQueue(songs, startAt: 0)
        queue.setShuffled(true, using: &generator)
        queue.skipForward()
        let rest = titles(queue.upNext)
        queue.setShuffled(false)
        #expect(titles(queue.upNext) == rest)
        #expect(queue.skipForward()?.item.title == rest.first)
    }

    @Test func nextAfterPreviousRetracesWhatWasHeard() throws {
        var generator = SeededGenerator(state: 5)
        var queue = MusicQueue(songs, startAt: 0, shuffled: true, using: &generator)
        queue.skipForward()
        queue.skipForward()
        let heard = titles(queue.history) + [queue.current!.item.title]
        queue.skipBack()
        queue.skipBack()
        #expect(titles(queue.replay) == Array(heard.dropFirst()))
        #expect(queue.skipForward()?.item.title == heard[1])
        #expect(queue.skipForward()?.item.title == heard[2])
        #expect(queue.replay.isEmpty)
    }

    @Test func shuffledStartPutsTheChosenSongFirst() {
        var generator = SeededGenerator(state: 3)
        let queue = MusicQueue(songs, startAt: 3, shuffled: true, using: &generator)
        #expect(queue.current?.item.title == "Song 4")
        #expect(queue.currentIndex == 0)
        #expect(titles(queue.upNext) == ["Song 1", "Song 2", "Song 3", "Song 5"], "the rest in order")
        let random = MusicQueue(songs, startAt: nil, shuffled: true, using: &generator)
        #expect(random.currentIndex == 0)
        #expect(random.entries.count == 5)
    }

    @Test func playNextGoesRightAfterTheCurrentSong() {
        var generator = SeededGenerator(state: 1)
        var queue = MusicQueue(songs, startAt: 1)
        queue.setShuffled(true, using: &generator)
        queue.playNext([song(9)])
        #expect(queue.upNext.first?.item.title == "Song 9")
        #expect(queue.following()?.item.title == "Song 9", "Play Next plays next even shuffled")
        queue.setShuffled(false)
        #expect(titles(queue.entries) == ["Song 2", "Song 9", "Song 3", "Song 4", "Song 5", "Song 1"], "Song 1, above the start, plays last")
    }

    @Test func theEngineMovingOnShuffledSkipsNoSongs() throws {
        var generator = SeededGenerator(state: 7)
        var queue = MusicQueue((1...20).map { song($0) }, startAt: 0)
        queue.setShuffled(true, using: &generator)
        var heard = [try #require(queue.current?.item.title)]
        while let following = queue.following() {
            let before = titles(queue.upNext)
            // What `.trackStarted` does: the engine already plays what `following` readied.
            let next = queue.moveOn(to: following.id)
            let moved = try #require(next)
            #expect(moved.id == following.id)
            heard.append(moved.item.title)
            #expect(titles(queue.upNext) == before.filter { $0 != moved.item.title }, "nothing skipped over is lost")
            #expect(titles(queue.history) == Array(heard.dropLast()))
        }
        #expect(Set(heard) == Set((1...20).map { "Song \($0)" }))
    }

    @Test func theEngineWrappingShuffledStartsOverAtTheFront() throws {
        var generator = SeededGenerator(state: 2)
        var queue = MusicQueue(songs, startAt: 0)
        for _ in 0..<4 { queue.skipForward() }
        queue.setShuffled(true, using: &generator)
        queue.repeatMode = .all
        let following = try #require(queue.following())
        queue.moveOn(to: following.id)
        #expect(queue.currentIndex == 0)
        #expect(queue.upNext.count == 4)
        #expect(queue.replay.isEmpty)
    }

    @Test func shuffledRepeatAllStartsOver() {
        var generator = SeededGenerator(state: 2)
        var queue = MusicQueue(songs, startAt: 0)
        for _ in 0..<4 { queue.skipForward() }
        queue.setShuffled(true, using: &generator)
        queue.repeatMode = .all
        let next = queue.advance()
        #expect(next != nil && next?.item.title != "Song 5")
        #expect(queue.currentIndex == 0)
        #expect(queue.upNext.count == 4)
    }

    @Test func editingUpNext() {
        var queue = MusicQueue(songs, startAt: 0)
        queue.skipForward()
        queue.append([song(6)])
        #expect(titles(queue.upNext) == ["Song 3", "Song 4", "Song 5", "Song 6"])
        queue.moveUpNext(fromOffsets: [3], toOffset: 0)
        #expect(titles(queue.upNext) == ["Song 6", "Song 3", "Song 4", "Song 5"])
        let first = queue.entries[0].id
        queue.remove(first)
        #expect(queue.current?.item.title == "Song 2", "removing a played song keeps the current one")
        queue.remove(queue.current!.id)
        #expect(queue.current?.item.title == "Song 2", "the current song can't be removed")
        queue.clearUpNext()
        #expect(queue.upNext.isEmpty)
        #expect(queue.entries.count == 1)
    }

    @Test func theSameSongTwiceIsTwoEntries() {
        var queue = MusicQueue([songs[0]], startAt: 0)
        queue.append([songs[0]])
        #expect(queue.entries.count == 2)
        #expect(queue.entries[0].id != queue.entries[1].id)
    }

    @Test func emptyQueue() {
        var queue = MusicQueue([], startAt: 0)
        #expect(queue.current == nil)
        #expect(queue.skipForward() == nil)
        queue.playNext([songs[0]])
        #expect(queue.current?.item.title == "Song 1", "the first song added becomes current")
    }
}

@MainActor
@Suite struct MusicPlayerTests {
    func library(_ server: FakeLibraryServer, music: MusicBox) async throws -> LibraryModel {
        let provider = FakeAccountProvider()
        provider.serverList.withLock { $0 = .success([.fake("s1")]) }
        provider.backends.withLock { $0["s1"] = server }
        let library = LibraryModel(session: AccountSession(account: .sample, token: "t"), provider: provider,
                                   store: try LibraryStore.inMemory(), settings: AppSettings(store: InMemorySettingsStore()),
                                   playback: .fake(PlayerBox(), music: music))
        await library.start()
        return library
    }

    func output(_ box: MusicBox) async throws -> FakeMusicOutput {
        #expect(await eventually { !box.all.isEmpty && box.all[0].current != nil })
        return try #require(box.all.first)
    }

    @Test func playsAnAlbumGaplessAndReportsEachSong() async throws {
        let server = FakeLibraryServer(id: "s1")
        let box = MusicBox()
        let library = try await library(server, music: box)
        let album = (1...3).map { song($0) }
        library.music.play(album)
        let engine = try await output(box)
        #expect(engine.loads.count == 1)
        #expect(engine.current?.url.absoluteString == "https://s1.test/library/parts/ta1-1-1/file.flac")
        #expect(await eventually { engine.next != nil })
        #expect(engine.next?.url.path.contains("ta1-1-2") == true, "the second song is lined up")

        engine.finishTrack()
        #expect(await eventually { library.music.current?.title == "Song 2" })
        #expect(engine.loads.count == 1, "no reload: the engine went on by itself")
        #expect(await eventually { engine.next?.url.path.contains("ta1-1-3") == true })
        // The first song was reported played to its end.
        #expect(await eventually {
            server.state.withLock { $0.progress.contains { $0.item == album[0].id && $0.state == .stopped && $0.position == 200 } }
        })

        engine.finishTrack()
        #expect(await eventually { library.music.current?.title == "Song 3" })
        #expect(await eventually { engine.next == nil }, "nothing after the last song")
        engine.finishTrack()
        #expect(await eventually { library.music.state == .ended })
        #expect(library.music.isActive, "the last song stays in the mini player")
    }

    @Test func repeatOneLinesUpTheSameSongAgain() async throws {
        let box = MusicBox()
        let library = try await library(FakeLibraryServer(id: "s1"), music: box)
        library.music.setRepeat(.one)
        library.music.play([song(1), song(2)])
        let engine = try await output(box)
        #expect(await eventually { engine.next != nil })
        #expect(engine.next?.url == engine.current?.url)
        #expect(engine.next?.id != engine.current?.id, "a new play of it, so it counts again")
        engine.finishTrack()
        #expect(await eventually { library.music.currentTime == 0 && library.music.current?.title == "Song 1" })
    }

    @Test func previousRestartsOrGoesBack() async throws {
        let box = MusicBox()
        let library = try await library(FakeLibraryServer(id: "s1"), music: box)
        library.music.play((1...3).map { song($0) }, startingAt: 0)
        let engine = try await output(box)
        library.music.next()
        #expect(await eventually { engine.loads.count == 2 })
        engine.currentTime = 30
        #expect(await eventually { library.music.currentTime == 30 })
        library.music.previous()
        #expect(engine.seeks == [0], "a few seconds in: back to its start")
        library.music.previous()
        #expect(await eventually { engine.loads.count == 3 })
        #expect(library.music.current?.title == "Song 1")
    }

    @Test func nextAndJumpLoadThatSong() async throws {
        let box = MusicBox()
        let library = try await library(FakeLibraryServer(id: "s1"), music: box)
        library.music.play((1...4).map { song($0) })
        let engine = try await output(box)
        library.music.next()
        #expect(await eventually { engine.loads.count == 2 && library.music.current?.title == "Song 2" })
        let last = try #require(library.music.queue.entries.last)
        library.music.jump(to: last.id)
        #expect(await eventually { engine.loads.count == 3 })
        #expect(library.music.current?.title == "Song 4")
        #expect(!library.music.canSkipForward)
    }

    @Test func aSongThatFailsIsSkipped() async throws {
        let box = MusicBox()
        let library = try await library(FakeLibraryServer(id: "s1"), music: box)
        library.music.play((1...3).map { song($0) })
        let engine = try await output(box)
        #expect(await eventually { engine.next != nil })
        let failing = try #require(engine.next)
        engine.fail(failing.id)
        #expect(await eventually { engine.next?.url.path.contains("ta1-1-3") == true }, "song 3 lined up instead")
    }

    @Test func aVideoPausesMusic() async throws {
        let box = MusicBox()
        let server = FakeLibraryServer(id: "s1", movies: ["Alien"])
        let library = try await library(server, music: box)
        library.music.play([song(1)])
        let engine = try await output(box)
        #expect(await eventually { library.music.isPlaying && library.music.state == .playing })
        library.play(PlayRequest(item: ItemID(serverID: "s1", key: "1")))
        #expect(engine.state == .paused)
        #expect(!library.music.isPlaying)
        // The video's player holds its library unowned: let it open and close before the library goes.
        let player = try #require(library.nowPlaying)
        #expect(await eventually { player.phase == .ready })
        player.close()
        #expect(await eventually { library.nowPlaying == nil })
    }

    /// Watch ↔ Listen: the music fades out and stops, the mode is remembered, and the switch takes
    /// at least the time asked for (the logo covering it).
    @Test func switchingModeStopsMusicAndIsRemembered() async throws {
        let box = MusicBox()
        let library = try await library(FakeLibraryServer(id: "s1"), music: box)
        await library.switchMode(to: .listen)
        #expect(library.mode == .listen)
        #expect(library.settings.mode == .listen)
        library.music.play([song(1)])
        let engine = try await output(box)
        #expect(await eventually { library.music.isPlaying && library.music.state == .playing })
        let clock = ContinuousClock()
        let started = clock.now
        await library.switchMode(minimumDuration: .milliseconds(300))
        #expect(clock.now - started >= .milliseconds(300))
        #expect(library.mode == .watch)
        #expect(!library.isSwitchingMode)
        #expect(!library.music.isActive, "the queue is gone")
        #expect(engine.volume == 1, "the fade is undone for next time")
        // Switching to the mode already in use does nothing.
        await library.switchMode(to: .watch)
        #expect(library.mode == .watch)
    }

    @Test func artistSongsGoAlbumByAlbumOldestFirst() async throws {
        let server = FakeLibraryServer(id: "s1")
        var artist = MediaItem(id: ItemID(serverID: "s1", key: "artist"), type: .artist, title: "The Artist")
        artist.childCount = 2
        var newer = MediaItem(id: ItemID(serverID: "s1", key: "a2"), type: .album, title: "Later")
        newer.year = 2010
        var older = MediaItem(id: ItemID(serverID: "s1", key: "a1"), type: .album, title: "Debut")
        older.year = 1999
        server.state.withLock { state in
            state.children[artist.id] = [newer, older]
            state.children[older.id] = [song(2, album: "a1", disc: 2), song(1, album: "a1", disc: 2), song(5, album: "a1", disc: 1)]
            state.children[newer.id] = [song(1, album: "a2")]
        }
        let library = try await library(server, music: MusicBox())
        let songs = try await library.music.tracks(of: artist)
        #expect(songs.map(\.id.key) == ["ta1-1-5", "ta1-2-1", "ta1-2-2", "ta2-1-1"])
    }
}
