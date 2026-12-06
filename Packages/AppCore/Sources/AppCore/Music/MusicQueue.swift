import Foundation
import MediaCore

/// What plays, in order: the songs already played, the current one, and up next. Pure, so its rules
/// are tests: shuffle never reorders the queue — with it on, each next song is
/// taken at random out of Up Next, and with it off Up Next plays top to bottom; repeat one / all
/// decide what follows a song that ends on its own; and a song can be in the queue twice (each
/// entry has its own ID).
public struct MusicQueue: Equatable, Sendable {
    public struct Entry: Identifiable, Equatable, Sendable {
        public let id: Int
        public let item: MediaItem
    }

    public enum RepeatMode: String, Sendable, CaseIterable {
        case off, all, one

        /// Off → all → one → off (the repeat button).
        public var cycled: RepeatMode {
            switch self {
            case .off: .all
            case .all: .one
            case .one: .off
            }
        }
    }

    /// Every entry: played, current, then up next. Songs move only when one is taken out of Up
    /// Next to play (shuffle, Play Now), so the played part reads in the order it was heard.
    public private(set) var entries: [Entry] = []
    public private(set) var currentIndex: Int? {
        didSet { if let currentIndex { heardIDs.insert(entries[currentIndex].id) } }
    }
    public var repeatMode: RepeatMode = .off
    public private(set) var isShuffled = false
    /// How many songs right after the current one were already heard: Previous was pressed, and
    /// Next walks forward through them again before shuffle picks anything new.
    public private(set) var replayCount = 0
    /// Added with Play Next: they play next even when shuffled (the first of them in Up Next).
    private var playNextIDs: Set<Entry.ID> = []
    /// Every entry that has been current. Jumping ahead in the queue leaves the songs it passed before
    /// the current one without being heard: shuffle turned on hands those back to Up Next.
    private var heardIDs: Set<Entry.ID> = []
    /// Decides the shuffled pick, so what the engine readies (`following`) is what then plays.
    /// Moves on with every song change.
    private var seed: UInt64 = 0
    private var lastID = 0

    public init() {}

    /// `items` with the one at `startAt` current and first: nothing starts out played. Unshuffled,
    /// the songs above it go to the end of Up Next. Shuffled: that one (`startAt` nil: a random
    /// one) moves to the front and plays first; the rest keep their order.
    public init(_ items: [MediaItem], startAt: Int? = 0, shuffled: Bool = false) {
        var generator = SystemRandomNumberGenerator()
        self.init(items, startAt: startAt, shuffled: shuffled, using: &generator)
    }

    public init(_ items: [MediaItem], startAt: Int?, shuffled: Bool, using generator: inout some RandomNumberGenerator) {
        seed = generator.next()
        entries = items.map { makeEntry($0) }
        guard !entries.isEmpty else { return }
        let start = startAt.map { min(max(0, $0), entries.count - 1) }
        if shuffled {
            isShuffled = true
            let first = start ?? pick(entries.count)
            entries.insert(entries.remove(at: first), at: 0)
            stir()
            currentIndex = 0
        } else {
            // Nothing above the starting song was heard: it plays first, the songs below it
            // follow, then the ones above it — all in Up Next, none shown as played.
            let first = start ?? 0
            entries = Array(entries[first...] + entries[..<first])
            currentIndex = 0
        }
        heardIDs.insert(entries[currentIndex!].id)
    }

    private mutating func makeEntry(_ item: MediaItem) -> Entry {
        lastID += 1
        return Entry(id: lastID, item: item)
    }

    // MARK: Reading

    public var isEmpty: Bool { entries.isEmpty }
    public var current: Entry? { currentIndex.map { entries[$0] } }
    /// Still to come, in order (with shuffle on, the next one is taken from anywhere in it).
    public var upNext: ArraySlice<Entry> {
        guard let currentIndex else { return entries[...] }
        return entries[(currentIndex + 1)...]
    }
    /// Already played, oldest first.
    public var history: ArraySlice<Entry> {
        guard let currentIndex else { return [] }
        return entries[..<currentIndex]
    }
    /// Heard after the current song (Previous was pressed): Next goes through these again first.
    public var replay: ArraySlice<Entry> {
        guard let currentIndex else { return [] }
        return entries[(currentIndex + 1)..<(currentIndex + 1 + replayCount)]
    }

    public func entry(_ id: Entry.ID) -> Entry? { entries.first { $0.id == id } }

    /// What plays when the current song ends on its own, skipping `excluded` (songs that failed).
    public func following(excluding excluded: Set<Entry.ID> = []) -> Entry? {
        endStep(excluding: excluded).map { entries[$0.index] }
    }

    /// The one rule for what follows a song that ends on its own, shared by `following` (what the
    /// engine readies), `advance` and `moveOn`: itself with repeat one, else the next step.
    private func endStep(excluding excluded: Set<Entry.ID>) -> Step? {
        if repeatMode == .one, let currentIndex, !excluded.contains(entries[currentIndex].id) {
            return Step(index: currentIndex, stays: true)
        }
        return step(wrapping: repeatMode != .off, excluding: excluded)
    }

    /// How the queue moves on: to the song at `index`, taken out of its place first when `moves`
    /// (to just after the songs heard, or to the front when the queue starts over).
    private struct Step {
        var index: Int
        var moves = false
        var wraps = false
        /// Repeat one: the current song again, nothing changes.
        var stays = false
    }

    private func step(wrapping: Bool, excluding excluded: Set<Entry.ID>) -> Step? {
        guard let currentIndex else { return nil }
        let playable = { (index: Int) in !excluded.contains(entries[index].id) }
        let heard = currentIndex + replayCount
        if let index = ((currentIndex + 1)..<(heard + 1)).first(where: playable) { return Step(index: index) }
        let ahead = Array((heard + 1)..<entries.count).filter(playable)
        if !isShuffled {
            if let index = ahead.first { return Step(index: index) }
            guard wrapping else { return nil }
            return (0...currentIndex).first(where: playable).map { Step(index: $0, wraps: true) }
        }
        if let first = ahead.first {
            if playNextIDs.contains(entries[first].id) { return Step(index: first, moves: true) }
            return Step(index: ahead[pick(ahead.count)], moves: true)
        }
        guard wrapping else { return nil }
        // Starting over: any song but this one (unless it's the only one).
        var again = Array(0...currentIndex).filter(playable)
        if again.count > 1 { again.removeAll { $0 == currentIndex } }
        guard !again.isEmpty else { return nil }
        return Step(index: again[pick(again.count)], moves: true, wraps: true)
    }

    private mutating func take(_ step: Step) -> Entry {
        guard let currentIndex, !step.stays else { return entries[step.index] }
        let heard = currentIndex + replayCount
        if !step.moves {
            replayCount = step.wraps ? 0 : max(0, heard - step.index)
            self.currentIndex = step.index
        } else if step.wraps {
            entries.insert(entries.remove(at: step.index), at: 0)
            self.currentIndex = 0
            replayCount = 0
        } else {
            entries.insert(entries.remove(at: step.index), at: heard + 1)
            self.currentIndex = heard + 1
            replayCount = 0
        }
        stir()
        let entry = entries[self.currentIndex!]
        playNextIDs.remove(entry.id)
        return entry
    }

    /// A number below `count` from the seed.
    private func pick(_ count: Int) -> Int {
        var z = seed &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((z ^ (z >> 31)) % UInt64(count))
    }

    /// A new seed for the next pick.
    private mutating func stir() { seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407 }

    // MARK: Moving through

    /// The current song ended on its own: moves to what follows it. Nil: the queue is over (the
    /// last song stays current).
    @discardableResult
    public mutating func advance(excluding excluded: Set<Entry.ID> = []) -> Entry? {
        endStep(excluding: excluded).map { take($0) }
    }

    /// The engine moved on to `id` by itself. When it's what `following` readied (same
    /// `excluded`), the queue moves exactly as `advance` would: a shuffled pick is taken out of
    /// Up Next to just after the songs heard, so the songs it skipped over stay to come. Anything
    /// else is a jump.
    @discardableResult
    public mutating func moveOn(to id: Entry.ID, excluding excluded: Set<Entry.ID> = []) -> Entry? {
        if let step = endStep(excluding: excluded), entries[step.index].id == id { return take(step) }
        return jump(to: id)
    }

    /// Next, pressed: the next song even with repeat one; past the end only with repeat on.
    @discardableResult
    public mutating func skipForward(excluding excluded: Set<Entry.ID> = []) -> Entry? {
        guard let step = step(wrapping: repeatMode != .off, excluding: excluded) else { return nil }
        return take(step)
    }

    /// Previous, pressed (the caller restarts the song instead when it's a few seconds in): the
    /// song before; from the first, the last one with repeat all, else nil.
    @discardableResult
    public mutating func skipBack() -> Entry? {
        guard let currentIndex else { return nil }
        if currentIndex > 0 {
            self.currentIndex = currentIndex - 1
            replayCount += 1
        } else if repeatMode == .all, entries.count > 1 {
            self.currentIndex = entries.count - 1
            replayCount = 0
        } else {
            return nil
        }
        return current
    }

    /// Makes `id` the current song (picked from the queue, or the engine moved on to it).
    @discardableResult
    public mutating func jump(to id: Entry.ID) -> Entry? {
        guard let currentIndex, let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        replayCount = max(0, currentIndex + replayCount - index)
        self.currentIndex = index
        playNextIDs.remove(id)
        return entries[index]
    }

    /// Picked from Up Next: that song plays now and only it leaves Up Next; the songs before it
    /// stay to come. It moves to just after the songs heard and becomes
    /// current. A song already heard is simply jumped to.
    @discardableResult
    public mutating func playNow(_ id: Entry.ID) -> Entry? {
        guard let currentIndex, let index = entries.firstIndex(where: { $0.id == id }),
              index > currentIndex + replayCount else {
            return jump(to: id)
        }
        return take(Step(index: index, moves: true))
    }

    // MARK: Editing

    /// Right after the current song (or at the front of an empty queue, the first becoming
    /// current). They play next, shuffled or not.
    public mutating func playNext(_ items: [MediaItem]) {
        let new = items.map { makeEntry($0) }
        guard !new.isEmpty else { return }
        let at = currentIndex.map { $0 + 1 } ?? 0
        entries.insert(contentsOf: new, at: at)
        playNextIDs.formUnion(new.map(\.id))
        replayCount = 0
        if currentIndex == nil {
            currentIndex = 0
            playNextIDs.remove(new[0].id)
        }
    }

    /// At the end of the queue.
    public mutating func append(_ items: [MediaItem]) {
        let new = items.map { makeEntry($0) }
        guard !new.isEmpty else { return }
        entries += new
        if currentIndex == nil { currentIndex = 0 }
    }

    /// Takes a song out of the queue. The current song can't be removed this way (skip it).
    public mutating func remove(_ id: Entry.ID) {
        guard let currentIndex, let index = entries.firstIndex(where: { $0.id == id }), index != currentIndex else { return }
        entries.remove(at: index)
        playNextIDs.remove(id)
        heardIDs.remove(id)
        if index < currentIndex {
            self.currentIndex = currentIndex - 1
        } else if index <= currentIndex + replayCount {
            replayCount -= 1
        }
    }

    /// Reorders up next: offsets count from the first song after the current one (as a list of
    /// `upNext` shows them).
    public mutating func moveUpNext(fromOffsets source: IndexSet, toOffset destination: Int) {
        let base = currentIndex.map { $0 + 1 } ?? 0
        var upcoming = Array(entries[base...])
        upcoming.move(fromOffsets: source, toOffset: destination)
        entries.replaceSubrange(base..., with: upcoming)
        replayCount = 0
    }

    /// Everything after the current song goes.
    public mutating func clearUpNext() {
        let base = currentIndex.map { $0 + 1 } ?? 0
        for entry in entries[base...] { playNextIDs.remove(entry.id) }
        entries.removeSubrange(base...)
        replayCount = 0
    }

    /// Shuffle on: each next song is taken at random from Up Next. Off: Up Next plays top to
    /// bottom. Nothing heard moves; turning shuffle on only moves songs before the current one
    /// that were never heard (jumped past) to the end of Up Next, so the
    /// shuffle can pick them.
    public mutating func setShuffled(_ on: Bool) {
        var generator = SystemRandomNumberGenerator()
        setShuffled(on, using: &generator)
    }

    public mutating func setShuffled(_ on: Bool, using generator: inout some RandomNumberGenerator) {
        guard on != isShuffled else { return }
        isShuffled = on
        guard on else { return }
        seed = generator.next()
        guard let currentIndex else { return }
        let unheard = entries[..<currentIndex].filter { !heardIDs.contains($0.id) }
        guard !unheard.isEmpty else { return }
        let skipped = Set(unheard.map(\.id))
        entries.removeAll { skipped.contains($0.id) }
        entries += unheard
        self.currentIndex = currentIndex - unheard.count
    }
}
