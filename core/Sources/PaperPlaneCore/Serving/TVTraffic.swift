import Foundation
import os

/// Keeps a web stream's download out of the TV's way. The Mac reads the site and serves the TV
/// over the same Wi-Fi: a download at full speed made the TV wait seconds, sometimes half a
/// minute, for a segment that takes a tenth of a second on a quiet network. So downloads hold
/// still while the TV is fetching, and leave gaps once conversion is comfortably ahead.
public final class TVTraffic: Sendable {
    /// Downloads never hold longer than this at a time, and then go on for at least `rest`, so a TV
    /// that stops part-way through a segment, or never stops asking, can't stop the conversion too.
    private let longestHold: Duration
    /// The same while there's enough converted to go on with (`hasSpare`). With a download under way
    /// a third of what's sent to the TV can get lost, and a segment then never arrives.
    private let longestHoldWithSpare: Duration
    private let rest: Duration
    /// How long downloads go on holding after a fetch: a skip on the TV is several, one after
    /// another.
    private let linger: Duration
    /// After holding for the TV's own fetches, downloads go on for at least this many times as long:
    /// a TV asks every couple of seconds, and a site barely fast enough mustn't fall behind for it.
    private static let goesOnFor = 3

    struct Download: Sendable {
        var hold: @Sendable () -> Void
        var release: @Sendable () -> Void
    }

    private struct State {
        var fetches = 0
        var isHolding = false
        /// Counts the holds and the fetches, so a late timer doesn't end a newer hold.
        var hold = 0
        var fetch = 0
        var heldSince = ContinuousClock.now
        /// No holding before this, unless a fetch is expected.
        var restsUntil = ContinuousClock.now
        /// No holding at all before this, after a hold that ran into its limit.
        var limitedUntil = ContinuousClock.now
        var isRelaxed = false
        var hasSpare = false
        var downloads: [UUID: Download] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public convenience init() {
        self.init(linger: .milliseconds(700), longestHold: .seconds(3), longestHoldWithSpare: .seconds(20), rest: .seconds(3))
    }

    init(linger: Duration, longestHold: Duration, longestHoldWithSpare: Duration? = nil, rest: Duration) {
        self.linger = linger
        self.longestHold = longestHold
        self.longestHoldWithSpare = longestHoldWithSpare ?? longestHold
        self.rest = rest
    }

    /// Whether downloads should leave gaps: there's plenty converted ahead of the player.
    public var isRelaxed: Bool {
        get { state.withLock { $0.isRelaxed } }
        set { state.withLock { $0.isRelaxed = newValue } }
    }

    /// Whether the TV has enough to go on with, for now, if the download waits.
    public var hasSpare: Bool {
        get { state.withLock { $0.hasSpare } }
        set { state.withLock { $0.hasSpare = newValue } }
    }

    /// The TV is about to fetch: a video is starting, or moving to another place. Its first
    /// packets are the ones a busy download loses, and each lost one costs it seconds.
    public func expectFetch() {
        beginHold { state in
            state.restsUntil = min(state.restsUntil, state.limitedUntil)
        }
    }

    /// The TV asked for a file.
    func fetchBegan() {
        beginHold { state in
            state.fetches += 1
            state.fetch += 1
        }
    }

    private func beginHold(noting change: @Sendable (inout State) -> Void) {
        let started = state.withLock { state -> (hold: Int, downloads: [Download])? in
            change(&state)
            guard !state.isHolding, ContinuousClock.now >= state.restsUntil else { return nil }
            state.isHolding = true
            state.heldSince = .now
            state.hold += 1
            return (state.hold, Array(state.downloads.values))
        }
        guard let started else { return }
        started.downloads.forEach { $0.hold() }
        let began = ContinuousClock.now
        Task {
            try? await Task.sleep(for: longestHold)
            while hasSpare, state.withLock({ $0.isHolding && $0.hold == started.hold }),
                  ContinuousClock.now < began + longestHoldWithSpare {
                try? await Task.sleep(for: .milliseconds(100))
            }
            release { state in
                guard state.isHolding, state.hold == started.hold else { return false }
                state.limitedUntil = .now + rest
                state.restsUntil = state.limitedUntil
                return true
            }
        }
    }

    /// The TV has it, or hung up.
    func fetchEnded() {
        let last = state.withLock { state -> Int? in
            state.fetches -= 1
            return state.fetches == 0 && state.isHolding ? state.fetch : nil
        }
        guard let last else { return }
        Task {
            try? await Task.sleep(for: linger)
            release { state in
                guard state.fetches == 0, state.fetch == last else { return false }
                state.restsUntil = .now + (.now - state.heldSince) * Self.goesOnFor
                return true
            }
        }
    }

    private func release(if ready: @Sendable (inout State) -> Bool) {
        let downloads = state.withLock { state -> [Download] in
            guard state.isHolding, ready(&state) else { return [] }
            state.isHolding = false
            return Array(state.downloads.values)
        }
        downloads.forEach { $0.release() }
    }

    /// Holds `download` whenever the TV is fetching, from now until `remove`.
    func add(_ download: Download) -> UUID {
        let id = UUID()
        let holding = state.withLock { state in
            state.downloads[id] = download
            return state.isHolding
        }
        if holding {
            download.hold()
            // The TV may have finished between the two.
            if !state.withLock({ $0.isHolding }) {
                download.release()
            }
        }
        return id
    }

    func remove(_ id: UUID) {
        state.withLock { $0.downloads[id] = nil }
    }
}
